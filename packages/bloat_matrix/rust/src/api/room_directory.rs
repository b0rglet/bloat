//! Bounded projections of SDK membership and permissions. No second room store.
use matrix_sdk::{
    RoomMemberships,
    ruma::{
        UserId,
        api::client::room::create_room::{self, v3::RoomPreset},
        events::{Mentions, StateEventType, room::message::RoomMessageEventContent},
        serde::Raw,
    },
};

use super::{session::ChatSession, types::*};

/// Complete IDs are deliberate user mentions; ordinary names, email addresses,
/// quoted IDs, and @room do not trigger a room-wide notification. Drafts remain
/// ordinary text and retain their meaning across edit/reply/thread restoration.
pub(super) fn message_content(body: String) -> Result<RoomMessageEventContent, CoreError> {
    if body.trim().is_empty() || body.len() > 32_000 {
        return Err(CoreError::invalid(
            "Messages must contain text and be smaller than 32 KB.",
        ));
    }
    let users = body.split_whitespace().filter_map(|token| {
        // Require a complete token, rather than guessing at display names or
        // parsing fragments of URLs/markdown/code/email addresses.
        if token.starts_with('@') {
            UserId::parse(token.trim_end_matches(['.', ',', ';', '!', '?', ')', ']', '}'])).ok()
        } else {
            None
        }
    });
    let mentions = Mentions::with_user_ids(users);
    if mentions.user_ids.len() > 100 {
        return Err(CoreError::invalid(
            "Mention at most 100 people in one message.",
        ));
    }
    Ok(RoomMessageEventContent::text_plain(body).add_mentions(mentions))
}

impl ChatSession {
    pub async fn room_directory(
        &self,
        room_id: String,
        query: String,
    ) -> Result<RoomDirectory, CoreError> {
        self.ensure_open()?;
        if query.len() > 512 {
            return Err(CoreError::invalid("The member search is too long."));
        }
        let room = self.room(&room_id)?;
        let permissions = room.power_levels().await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Room permissions are not available yet. Wait for sync and try again.",
                true,
            )
        })?;
        let own = room.own_user_id();
        let members = room
            .members(RoomMemberships::ACTIVE)
            .await
            .map_err(|error| super::rooms::action_error("load room members", &error))?;
        let query = query.trim().to_lowercase();
        let mut matching: Vec<_> = members
            .iter()
            .filter(|m| {
                query.is_empty()
                    || m.user_id().as_str().to_lowercase().contains(&query)
                    || m.display_name()
                        .unwrap_or_default()
                        .to_lowercase()
                        .contains(&query)
            })
            .map(|m| RoomPerson {
                id: m.user_id().to_string(),
                name: m.display_name().unwrap_or(m.user_id().as_str()).to_owned(),
                membership: m.membership().to_string(),
            })
            .collect();
        matching.sort_by_cached_key(|m| (m.name.to_lowercase(), m.id.clone()));
        let matched = matching.len().min(u32::MAX as usize) as u32;
        matching.truncate(200);
        Ok(RoomDirectory {
            name: room
                .display_name()
                .await
                .map(|n| n.to_string())
                .unwrap_or(room_id),
            topic: room.topic().unwrap_or_default(),
            encrypted: room.encryption_state().is_encrypted(),
            can_invite: permissions.user_can_invite(own),
            can_set_name: permissions.user_can_send_state(own, StateEventType::RoomName),
            can_set_topic: permissions.user_can_send_state(own, StateEventType::RoomTopic),
            total: members.len().min(u32::MAX as usize) as u32,
            matched,
            members: matching,
        })
    }

    pub async fn create_private_room(
        &self,
        name: String,
        topic: String,
    ) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        let name = name.trim();
        if name.is_empty() || name.len() > 255 || topic.len() > 4096 {
            return Err(CoreError::invalid(
                "Use a room name of 1–255 bytes and a topic smaller than 4 KB.",
            ));
        }
        let mut request = create_room::v3::Request::new();
        request.name = Some(name.to_owned());
        request.topic = Some(topic);
        request.preset = Some(RoomPreset::PrivateChat);
        request.initial_state = vec![Raw::from_json_string(serde_json::json!({
            "type":"m.room.encryption", "state_key":"", "content":{"algorithm":"m.megolm.v1.aes-sha2"}
        }).to_string()).expect("static encryption state")];
        let room = self.client.create_room(request).await.map_err(|error| {
            super::rooms::action_error(
                "create the room; check your room list before retrying",
                &error,
            )
        })?;
        self.room_changes.notify_one();
        if !room
            .latest_encryption_state()
            .await
            .map_err(|error| {
                super::rooms::action_error(
                    "check the new room's encryption; check your room list before retrying",
                    &error,
                )
            })?
            .is_encrypted()
        {
            return Err(CoreError::invalid(
                "The room was created but its encryption could not be confirmed. Check your room list before creating another.",
            ));
        }
        // Creation already includes encryption; never offer a plaintext fallback.
        Ok(self.changed(Some(&room)).await)
    }

    pub async fn invite_room_member(&self, room_id: String, user: String) -> Result<(), CoreError> {
        let user = super::rooms::user_target(&user)?;
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        if user == room.own_user_id() {
            return Err(CoreError::invalid("You are already in this room."));
        }
        let permissions = room
            .power_levels()
            .await
            .map_err(|_| CoreError::invalid("Refresh room permissions before inviting."))?;
        if !permissions.user_can_invite(room.own_user_id()) {
            return Err(CoreError::invalid(
                "You do not have permission to invite people to this room.",
            ));
        }
        room.invite_user_by_id(&user)
            .await
            .map_err(|error| super::rooms::action_error("invite this person", &error))?;
        self.room_changes.notify_one();
        Ok(())
    }

    pub async fn set_room_metadata(
        &self,
        room_id: String,
        value: String,
        topic: bool,
    ) -> Result<(), CoreError> {
        if (!topic && (value.trim().is_empty() || value.len() > 255))
            || (topic && value.len() > 4096)
        {
            return Err(CoreError::invalid(
                "Use a room name of 1–255 bytes and a topic smaller than 4 KB.",
            ));
        }
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        let permissions = room
            .power_levels()
            .await
            .map_err(|_| CoreError::invalid("Refresh room permissions before editing."))?;
        let kind = if topic {
            StateEventType::RoomTopic
        } else {
            StateEventType::RoomName
        };
        if !permissions.user_can_send_state(room.own_user_id(), kind) {
            return Err(CoreError::invalid(
                "You do not have permission to change this room setting.",
            ));
        }
        if topic {
            room.set_room_topic(&value).await
        } else {
            room.set_name(value.trim().to_owned()).await
        }
        .map_err(|error| super::rooms::action_error("update this room setting", &error))?;
        self.room_changes.notify_one();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mentions_are_explicit_bounded_and_never_room_wide() {
        let content = message_content(
            "Hi @alice:example.org @alice:example.org and @bob:example.org:8448".to_owned(),
        )
        .unwrap();
        let mentions = content.mentions.unwrap();
        assert_eq!(mentions.user_ids.len(), 2);
        assert!(!mentions.room);
        assert_eq!(
            message_content("Thanks @alice:example.org,".to_owned())
                .unwrap()
                .mentions
                .unwrap()
                .user_ids
                .len(),
            1
        );
        let content = message_content("@room @alice email@example.org `@bob:example.org` https://matrix.to/#/@bob:example.org".to_owned()).unwrap();
        assert!(content.mentions.unwrap().user_ids.is_empty());
        assert!(message_content(" ".to_owned()).is_err());
        assert!(
            message_content(
                (0..101)
                    .map(|n| format!("@user{n}:example.org"))
                    .collect::<Vec<_>>()
                    .join(" ")
            )
            .is_err()
        );
    }
}
