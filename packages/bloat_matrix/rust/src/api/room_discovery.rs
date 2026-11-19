//! Bounded public-directory and Space projections. Browsing never joins rooms.
use std::collections::HashMap;

use matrix_sdk::{
    RoomState,
    ruma::{
        OwnedServerName, RoomId, ServerName,
        api::client::{directory::get_public_rooms_filtered, space::get_hierarchy},
        room::{RoomSummary, RoomType},
    },
};

use super::{session::ChatSession, types::CoreError};
use crate::wire::Wire;

pub struct DiscoveredRoom {
    pub id: String,
    pub name: String,
    pub alias: String,
    pub topic: String,
    pub members: u32,
    pub joined: bool,
    pub is_space: bool,
    pub join_rule: String,
    pub join_target: String,
}

pub struct RoomDiscoveryPage {
    pub rooms: Vec<DiscoveredRoom>,
    pub next_batch: Option<String>,
}

impl Wire for DiscoveredRoom {
    fn write(&self, out: &mut Vec<u8>) {
        self.id.write(out);
        self.name.write(out);
        self.alias.write(out);
        self.topic.write(out);
        self.members.write(out);
        self.joined.write(out);
        self.is_space.write(out);
        self.join_rule.write(out);
        self.join_target.write(out);
    }
}

impl Wire for RoomDiscoveryPage {
    fn write(&self, out: &mut Vec<u8>) {
        self.rooms.write(out);
        self.next_batch.write(out);
    }
}

fn cursor(value: Option<String>) -> Result<Option<String>, CoreError> {
    match value {
        Some(value) if value.is_empty() || value.len() > 4096 => {
            Err(CoreError::invalid("Invalid room-directory cursor."))
        }
        value => Ok(value),
    }
}

fn next_cursor(
    value: Option<String>,
    previous: &Option<String>,
) -> Result<Option<String>, CoreError> {
    let value = cursor(value)?;
    if value.is_some() && &value == previous {
        return Err(CoreError::invalid(
            "The homeserver repeated a room-directory page. Refresh the directory to try again.",
        ));
    }
    Ok(value)
}

fn short(value: String, limit: usize) -> String {
    value.chars().take(limit).collect()
}

impl ChatSession {
    fn discovered_room(&self, room: RoomSummary, mut via: Vec<OwnedServerName>) -> DiscoveredRoom {
        let joined = self
            .client
            .get_room(&room.room_id)
            .is_some_and(|room| room.state() == RoomState::Joined);
        let alias = room
            .canonical_alias
            .as_ref()
            .map(ToString::to_string)
            .unwrap_or_default();
        // The directory row identifies one immutable room. Aliases can move
        // between browsing and joining, so use them only as routing hints.
        if let Some(alias) = &room.canonical_alias {
            let server = alias.server_name().to_owned();
            if via.len() < 10 && !via.contains(&server) {
                via.push(server);
            }
        }
        let join_target = room.room_id.matrix_to_uri_via(via).to_string();
        DiscoveredRoom {
            name: short(room.name.unwrap_or_else(|| room.room_id.to_string()), 512),
            topic: short(room.topic.unwrap_or_default(), 2000),
            members: u64::from(room.num_joined_members).min(u32::MAX as u64) as u32,
            joined,
            is_space: room.room_type == Some(RoomType::Space),
            join_rule: room.join_rule.as_str().to_owned(),
            join_target,
            alias,
            id: room.room_id.to_string(),
        }
    }

    pub async fn public_room_directory(
        &self,
        query: String,
        server: Option<String>,
        from: Option<String>,
    ) -> Result<RoomDiscoveryPage, CoreError> {
        self.ensure_open()?;
        if query.len() > 512 {
            return Err(CoreError::invalid("Use a shorter room search."));
        }
        let from = cursor(from)?;
        let server = server
            .filter(|value| !value.trim().is_empty())
            .map(|value| {
                ServerName::parse(value.trim()).map_err(|_| {
                    CoreError::invalid("Enter a server name, such as matrix.org, without https://.")
                })
            })
            .transpose()?;
        let mut request = get_public_rooms_filtered::v3::Request::new();
        request.limit = Some(50u32.into());
        request.since = from.clone();
        request.server = server.clone();
        request.filter.generic_search_term =
            (!query.trim().is_empty()).then(|| query.trim().to_owned());
        let response = self
            .client
            .public_rooms_filtered(request)
            .await
            .map_err(|error| super::rooms::action_error("browse public rooms", &error.into()))?;
        if response.chunk.len() > 200 {
            return Err(CoreError::invalid(
                "The homeserver returned too many rooms in one page.",
            ));
        }
        let next_batch = next_cursor(response.next_batch, &from)?;
        let rooms = response
            .chunk
            .into_iter()
            .map(|room| {
                let via = server.clone().into_iter().collect();
                self.discovered_room(room.into(), via)
            })
            .collect();
        Ok(RoomDiscoveryPage { rooms, next_batch })
    }

    pub async fn space_directory(
        &self,
        space_id: String,
        from: Option<String>,
    ) -> Result<RoomDiscoveryPage, CoreError> {
        self.ensure_open()?;
        let space_id =
            RoomId::parse(space_id).map_err(|_| CoreError::invalid("Invalid Space ID."))?;
        let from = cursor(from)?;
        let mut request = get_hierarchy::v1::Request::new(space_id.clone());
        request.from = from.clone();
        request.limit = Some(50u32.into());
        // One level per view keeps large trees navigable. Opening a child Space
        // starts its own paged directory, rather than flattening all descendants.
        request.max_depth = Some(1u32.into());
        let response = self
            .client
            .send(request)
            .await
            .map_err(|error| super::rooms::action_error("browse this Space", &error.into()))?;
        if response.rooms.len() > 200 {
            return Err(CoreError::invalid(
                "The homeserver returned too many Space rooms in one page.",
            ));
        }
        let mut routing = HashMap::new();
        for room in &response.rooms {
            for raw in room.children_state.iter().take(10000) {
                if let Ok(child) = raw.deserialize() {
                    routing.insert(
                        child.state_key.to_string(),
                        child.content.via.into_iter().take(10).collect::<Vec<_>>(),
                    );
                }
            }
        }
        // Later hierarchy pages need not repeat the parent record containing
        // m.space.child routing servers. Fetch that one record when necessary,
        // so joining a room discovered on page two retains the same routing as
        // joining one on page one (including room IDs without a server name).
        if from.is_some()
            && response.rooms.iter().any(|entry| {
                entry.summary.room_id != space_id
                    && !routing.contains_key(entry.summary.room_id.as_str())
            })
        {
            let mut parent = get_hierarchy::v1::Request::new(space_id.clone());
            parent.max_depth = Some(0u32.into());
            parent.limit = Some(1u32.into());
            let parent = self.client.send(parent).await.map_err(|error| {
                super::rooms::action_error("load Space room links", &error.into())
            })?;
            for room in parent.rooms.into_iter().take(1) {
                if room.summary.room_id != space_id {
                    continue;
                }
                for raw in room.children_state.into_iter().take(10000) {
                    if let Ok(child) = raw.deserialize() {
                        routing
                            .entry(child.state_key.to_string())
                            .or_insert_with(|| child.content.via.into_iter().take(10).collect());
                    }
                }
            }
        }
        let rooms = response
            .rooms
            .into_iter()
            .filter(|entry| entry.summary.room_id != space_id)
            .map(|entry| {
                let via = routing
                    .remove(entry.summary.room_id.as_str())
                    .unwrap_or_default();
                self.discovered_room(entry.summary, via)
            })
            .collect();
        let next_batch = next_cursor(response.next_batch, &from)?;
        Ok(RoomDiscoveryPage { rooms, next_batch })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn server_cursors_cannot_loop_or_exceed_the_wire_budget() {
        assert!(next_cursor(Some("same".into()), &Some("same".into())).is_err());
        assert!(cursor(Some(String::new())).is_err());
        assert!(cursor(Some("x".repeat(4097))).is_err());
        assert_eq!(next_cursor(None, &Some("page".into())).unwrap(), None);
        assert_eq!(
            next_cursor(Some("next".into()), &Some("page".into())).unwrap(),
            Some("next".into())
        );
    }
}
