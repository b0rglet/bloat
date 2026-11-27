//! Room interactions backed by SDK state, ephemeral events and the durable send queue.
pub use super::types::RoomPolicy;
use super::{
    session::ChatSession,
    types::{CoreError, CoreErrorKind},
};
use crate::ffi::StreamSink;
use matrix_sdk::{
    Room,
    ruma::{
        EventId, Int,
        api::client::state::get_state_event_for_key,
        events::{
            Mentions, StateEventType,
            room::{
                message::{MessageType, RoomMessageEventContent},
                pinned_events::RoomPinnedEventsEventContent,
                power_levels::RoomPowerLevelsEventContent,
            },
        },
        room::RoomType,
    },
};
use serde_json::{Value, json};

const LEVEL_FIELDS: &[&str] = &[
    "events_default",
    "state_default",
    "invite",
    "kick",
    "ban",
    "redact",
    "notifications.room",
    "events.m.room.pinned_events",
    "events.m.space.child",
    "events.m.room.name",
    "events.m.room.topic",
    "events.m.room.power_levels",
];
fn level_value(key: &str, content: &RoomPowerLevelsEventContent) -> Int {
    match key {
        "events_default" => content.events_default,
        "state_default" => content.state_default,
        "invite" => content.invite,
        "kick" => content.kick,
        "ban" => content.ban,
        "redact" => content.redact,
        "notifications.room" => content.notifications.room,
        _ => content
            .events
            .get(&key.trim_start_matches("events.").into())
            .copied()
            .unwrap_or(content.state_default),
    }
}

async fn require_state(room: &Room, kind: StateEventType) -> Result<(), CoreError> {
    let levels = room
        .power_levels()
        .await
        .map_err(|_| CoreError::invalid("Room permissions are not available yet."))?;
    if !levels.user_can_send_state(room.own_user_id(), kind) {
        return Err(CoreError::invalid(
            "You do not have permission to change this room setting.",
        ));
    }
    Ok(())
}
async fn server_levels(room: &Room) -> Result<(Value, RoomPowerLevelsEventContent), CoreError> {
    let response = room
        .client()
        .send(get_state_event_for_key::v3::Request::new(
            room.room_id().to_owned(),
            StateEventType::RoomPowerLevels,
            String::new(),
        ))
        .await
        .map_err(|e| super::rooms::action_error("load current room permissions", &e.into()))?;
    let raw = response.into_content();
    let invalid = || CoreError::invalid("The homeserver returned invalid room permissions.");
    Ok((
        serde_json::from_str(raw.json().get()).map_err(|_| invalid())?,
        raw.deserialize_as_unchecked().map_err(|_| invalid())?,
    ))
}

async fn server_policy_state(
    room: &Room,
    kind: StateEventType,
    field: &str,
    default: &str,
) -> Result<Value, CoreError> {
    match room
        .client()
        .send(get_state_event_for_key::v3::Request::new(
            room.room_id().to_owned(),
            kind,
            String::new(),
        ))
        .await
    {
        Ok(reply) => serde_json::from_str(reply.into_content().json().get())
            .map_err(|_| CoreError::invalid("The homeserver returned invalid room settings.")),
        Err(e)
            if e.as_client_api_error()
                .is_some_and(|v| v.status_code.as_u16() == 404) =>
        {
            Ok(json!({(field):default}))
        }
        Err(e) => Err(super::rooms::action_error(
            "refresh room settings",
            &e.into(),
        )),
    }
}

fn membership_room(rule: &Value) -> Option<&str> {
    (rule["type"] == "m.room_membership")
        .then(|| rule["room_id"].as_str())
        .flatten()
}

fn update_join_rule(
    raw: &mut Value,
    key: &str,
    expected: &str,
    value: &str,
) -> Result<(), CoreError> {
    let actual = raw["join_rule"].as_str();
    if actual != Some(expected) {
        return Err(CoreError::invalid(
            "The room access rule changed. Refresh and try again.",
        ));
    }
    let restricted = matches!(expected, "restricted" | "knock_restricted");
    if key == "join" {
        if restricted
            || !matches!(expected, "invite" | "public" | "knock")
            || !matches!(value, "invite" | "public" | "knock")
        {
            return Err(CoreError::invalid("Choose a supported room access rule."));
        }
        raw["join_rule"] = json!(value);
        return Ok(());
    }
    matrix_sdk::ruma::RoomId::parse(value)
        .map_err(|_| CoreError::invalid("Enter a valid Matrix room ID."))?;
    if key == "restrict_to_room" && matches!(expected, "invite" | "public" | "knock") {
        raw["join_rule"] = json!("restricted");
    } else if !restricted || !matches!(key, "add_allowed_room" | "remove_allowed_room") {
        return Err(CoreError::invalid(
            "This room access rule cannot be edited here.",
        ));
    }
    let rules = raw
        .as_object_mut()
        .and_then(|obj| {
            obj.entry("allow")
                .or_insert_with(|| json!([]))
                .as_array_mut()
        })
        .ok_or_else(|| CoreError::invalid("The room's access list could not be read."))?;
    if key == "remove_allowed_room" {
        rules.retain(|rule| membership_room(rule) != Some(value));
    } else if !rules
        .iter()
        .any(|rule| membership_room(rule) == Some(value))
    {
        rules.push(json!({"type":"m.room_membership", "room_id":value}));
    }
    Ok(())
}

impl ChatSession {
    pub async fn room_policy(&self, id: String) -> Result<RoomPolicy, CoreError> {
        self.ensure_open()?;
        let room = self.room(&id)?;
        let (_, content) = server_levels(&room).await?;
        let rules = room.clone_info().room_version_rules_or_default();
        let levels = matrix_sdk::ruma::events::room::power_levels::RoomPowerLevels::new(
            content.clone().into(),
            &rules.authorization,
            room.creators().unwrap_or_default(),
        );
        let own = room.own_user_id();
        let can = |kind| levels.user_can_send_state(own, kind);
        let join = server_policy_state(&room, StateEventType::RoomJoinRules, "join_rule", "invite")
            .await?;
        Ok(RoomPolicy {
            join: join["join_rule"]
                .as_str()
                .ok_or_else(|| CoreError::invalid("The room access rule could not be read."))?
                .to_owned(),
            allowed_rooms: join["allow"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(membership_room)
                .map(str::to_owned)
                .collect(),
            history: room.history_visibility_or_default().as_str().into(),
            edit_join: can(StateEventType::RoomJoinRules),
            edit_history: can(StateEventType::RoomHistoryVisibility),
            edit_levels: can(StateEventType::RoomPowerLevels),
            notify_room: levels.user_can_trigger_room_notification(own),
            manage_children: room.room_type() == Some(RoomType::Space)
                && can(StateEventType::SpaceChild),
            pin: can(StateEventType::RoomPinnedEvents),
            levels: LEVEL_FIELDS
                .iter()
                .map(|k| level_value(k, &content).to_string())
                .collect(),
        })
    }

    pub async fn change_room_policy(
        &self,
        id: String,
        key: String,
        expected: String,
        value: String,
    ) -> Result<(), CoreError> {
        let _guard = self.lock_room(&id).await?;
        let room = self.room(&id)?;
        if matches!(
            key.as_str(),
            "join" | "restrict_to_room" | "add_allowed_room" | "remove_allowed_room" | "history"
        ) {
            let (kind, field, default) = if key == "history" {
                (
                    StateEventType::RoomHistoryVisibility,
                    "history_visibility",
                    "shared",
                )
            } else {
                (StateEventType::RoomJoinRules, "join_rule", "invite")
            };
            require_state(&room, kind.clone()).await?;
            let mut raw = server_policy_state(&room, kind.clone(), field, default).await?;
            if key == "history" {
                if !matches!(
                    value.as_str(),
                    "joined" | "invited" | "shared" | "world_readable"
                ) {
                    return Err(CoreError::invalid("Unknown room history setting."));
                }
                if raw[field].as_str() != Some(&expected) {
                    return Err(CoreError::invalid(
                        "This setting changed. Refresh the room settings and try again.",
                    ));
                }
                raw[field] = json!(value);
            } else {
                update_join_rule(&mut raw, &key, &expected, &value)?;
            }
            room.send_state_event_raw(kind.to_string().as_str(), "", raw)
                .await
        } else {
            let key = match key.as_str() {
                "send" => "events_default",
                "state" => "state_default",
                "invite" => "invite",
                "kick" => "kick",
                "ban" => "ban",
                "redact" => "redact",
                "announce" => "notifications.room",
                "pin" => "events.m.room.pinned_events",
                "children" => "events.m.space.child",
                "name" => "events.m.room.name",
                "topic" => "events.m.room.topic",
                "permissions" => "events.m.room.power_levels",
                _ => return Err(CoreError::invalid("Unknown room permission.")),
            };
            let value = value
                .parse::<i32>()
                .ok()
                .filter(|v| (0..=100).contains(v))
                .ok_or_else(|| CoreError::invalid("Enter a power level from 0 to 100."))?;
            require_state(&room, StateEventType::RoomPowerLevels).await?;
            let (mut raw, content) = server_levels(&room).await?;
            if level_value(key, &content).to_string() != expected {
                return Err(CoreError::invalid(
                    "This permission changed. Refresh and try again.",
                ));
            }
            if let Some((section, field)) = key.split_once('.') {
                let entry = raw
                    .as_object_mut()
                    .and_then(|o| {
                        o.entry(section)
                            .or_insert_with(|| json!({}))
                            .as_object_mut()
                    })
                    .ok_or_else(|| CoreError::invalid("Invalid room permissions."))?;
                entry.insert(field.to_owned(), json!(value));
            } else {
                raw[key] = json!(value);
            }
            room.send_state_event_raw("m.room.power_levels", "", raw)
                .await
        }
        .map_err(|e| super::rooms::action_error("change room policy", &e))?;
        self.room_changes.notify_one();
        Ok(())
    }

    pub async fn set_space_child(
        &self,
        id: String,
        child: String,
        add: bool,
    ) -> Result<(), CoreError> {
        let _guard = self.lock_room(&id).await?;
        let space = self.room(&id)?;
        if space.room_type() != Some(RoomType::Space) || child == id {
            return Err(CoreError::invalid(
                "Choose a different room to add to this Space.",
            ));
        }
        let child = matrix_sdk::ruma::RoomId::parse(child)
            .map_err(|_| CoreError::invalid("Invalid child room ID."))?;
        require_state(&space, StateEventType::SpaceChild).await?;
        let content = if add {
            let room = self.room(child.as_str())?;
            let mut via = room
                .route()
                .await
                .map_err(|e| super::rooms::action_error("find room routing servers", &e))?;
            if via.is_empty() {
                via.push(room.own_user_id().server_name().to_owned());
            }
            json!({"via":via})
        } else {
            json!({})
        };
        space
            .send_state_event_raw("m.space.child", child.as_str(), content)
            .await
            .map_err(|e| super::rooms::action_error("update Space rooms", &e))?;
        self.room_changes.notify_one();
        Ok(())
    }

    pub async fn pinned_messages(&self, id: String) -> Result<Vec<String>, CoreError> {
        self.ensure_open()?;
        let room = self.room(&id)?;
        let ids = room
            .load_pinned_events()
            .await
            .map_err(|e| super::rooms::action_error("load pinned messages", &e))?
            .unwrap_or_default();
        if ids.len() > 4096 {
            return Err(CoreError::invalid(
                "This room has too many pins to display.",
            ));
        }
        Ok(ids.into_iter().map(|id| id.to_string()).collect())
    }

    pub async fn pin_preview(
        &self,
        id: String,
        event: String,
    ) -> Result<Option<String>, CoreError> {
        self.ensure_open()?;
        let room = self.room(&id)?;
        let event_id =
            EventId::parse(event).map_err(|_| CoreError::invalid("Invalid message ID."))?;
        let event = room
            .load_or_fetch_event(&event_id, None)
            .await
            .map_err(|e| super::rooms::action_error("load message preview", &e))?;
        let ignored = self.client.subscribe_to_ignore_user_list_changes().get();
        if event
            .sender()
            .is_some_and(|sender| ignored.iter().any(|s| s == sender.as_str()))
        {
            return Ok(None);
        }
        Ok(super::threads::thread_preview(&room, event).await.map(|p| {
            let sender: String = p.sender_name.chars().take(128).collect();
            format!("{sender} · {}", p.body)
        }))
    }

    pub async fn set_message_pin(
        &self,
        id: String,
        event: String,
        pin: bool,
    ) -> Result<(), CoreError> {
        let _guard = self.lock_room(&id).await?;
        let room = self.room(&id)?;
        require_state(&room, StateEventType::RoomPinnedEvents).await?;
        let event = EventId::parse(event).map_err(|_| CoreError::invalid("Invalid message ID."))?;
        let mut ids = room
            .load_pinned_events()
            .await
            .map_err(|e| super::rooms::action_error("refresh pinned messages", &e))?
            .unwrap_or_default();
        if ids.contains(&event) == pin {
            return Ok(());
        }
        if pin {
            if ids.len() >= 4096 {
                return Err(CoreError::invalid(
                    "This room has too many pinned messages.",
                ));
            }
            room.load_or_fetch_event(&event, None)
                .await
                .map_err(|_| CoreError::invalid("This message is unavailable in this room."))?;
            ids.push(event);
        } else {
            ids.retain(|e| e != &event);
        }
        room.send_state_event(RoomPinnedEventsEventContent::new(ids))
            .await
            .map_err(|e| super::rooms::action_error("update pinned messages", &e))?;
        Ok(())
    }

    pub async fn forward_message(
        &self,
        source: String,
        row: String,
        destination: String,
    ) -> Result<(), CoreError> {
        let _guard = self.lock_room(&destination).await?;
        let room = self.room(&destination)?;
        let (_, item) = self.message_target(&source, &row).await?;
        if let Some(sticker) = item
            .content()
            .as_sticker()
            .filter(|_| item.event_id().is_some())
        {
            // Forward the sticker's media reference without its relations.
            let value = sticker.content();
            let content = matrix_sdk::ruma::events::sticker::StickerEventContent::with_source(
                value.body.clone(),
                value.info.clone(),
                value.source.clone(),
            );
            room.send_queue().send(content.into()).await.map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not queue the forwarded sticker.",
                    true,
                )
            })?;
            return Ok(());
        }
        let msg = item
            .content()
            .as_message()
            .filter(|_| item.event_id().is_some())
            .ok_or_else(|| CoreError::invalid("This message cannot be forwarded."))?;
        let kind = msg.msgtype();
        if !matches!(
            kind,
            MessageType::Text(_)
                | MessageType::Notice(_)
                | MessageType::Emote(_)
                | MessageType::Image(_)
                | MessageType::Video(_)
                | MessageType::Audio(_)
                | MessageType::File(_)
        ) {
            return Err(CoreError::invalid("This message type cannot be forwarded."));
        }
        let content = RoomMessageEventContent::new(kind.clone()).add_mentions(Mentions::new());
        room.send_queue().send(content.into()).await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not queue the forwarded message.",
                true,
            )
        })?;
        Ok(())
    }

    pub async fn typing_notice(&self, id: String, typing: bool) -> Result<(), CoreError> {
        self.ensure_open()?;
        self.room(&id)?
            .typing_notice(typing)
            .await
            .map_err(|e| super::rooms::action_error("send typing status", &e))
    }
    pub async fn watch_typing(
        &self,
        id: String,
        sink: StreamSink<Vec<String>>,
    ) -> Result<(), CoreError> {
        let room = self.room(&id)?;
        let (_guard, mut updates) = room.subscribe_to_typing_notifications();
        loop {
            let ids = tokio::select! {
                _=self.stop.cancelled()=>break,
                result=updates.recv()=> match result {
                    Ok(ids)=>ids, Err(tokio::sync::broadcast::error::RecvError::Lagged(_))=>vec![],
                    Err(tokio::sync::broadcast::error::RecvError::Closed)=>break,
                }
            };
            let ignored = self.client.subscribe_to_ignore_user_list_changes().get();
            let ids = ids
                .into_iter()
                .filter(|id| !ignored.iter().any(|s| s == id.as_str()))
                .take(16)
                .map(|id| id.to_string())
                .collect();
            if sink.add(ids).await.is_err() {
                break;
            }
        }
        Ok(())
    }
    pub async fn url_preview(&self, raw: String) -> Result<Vec<String>, CoreError> {
        self.ensure_open()?;
        let url = url::Url::parse(&raw).map_err(|_| CoreError::invalid("Invalid web link."))?;
        if raw.len() > 4096
            || !matches!(url.scheme(), "http" | "https")
            || !url.has_host()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return Err(CoreError::invalid(
                "Only HTTP and HTTPS links without credentials can be previewed.",
            ));
        }
        let result = self
            .client
            .media()
            .get_media_preview(url.as_str(), None)
            .await
            .map_err(|e| super::rooms::action_error("load a link preview", &e))?;
        let data = result
            .filter(|v| v.get().len() <= 128 * 1024)
            .and_then(|v| serde_json::from_str::<Value>(v.get()).ok())
            .unwrap_or_default();
        Ok(["og:title", "og:description"]
            .iter()
            .map(|key| {
                data[*key]
                    .as_str()
                    .unwrap_or_default()
                    .chars()
                    .take(512)
                    .collect()
            })
            .collect())
    }
}

#[cfg(test)]
mod restricted_policy_tests {
    use super::*;
    #[test]
    fn edits_merge_with_current_rules_and_preserve_extensions() {
        let custom = json!({"type": "org.example.membership", "id": "example"});
        let mut state = json!({"join_rule":"knock_restricted","org.example.setting":true,"allow":[custom.clone()]});
        assert!(update_join_rule(&mut state, "join", "knock_restricted", "public").is_err());
        assert!(
            update_join_rule(
                &mut state,
                "add_allowed_room",
                "restricted",
                "!space:localhost"
            )
            .is_err()
        );
        for _ in 0..2 {
            update_join_rule(
                &mut state,
                "add_allowed_room",
                "knock_restricted",
                "!space:localhost",
            )
            .unwrap();
        }
        assert_eq!(state["allow"].as_array().unwrap().len(), 2);
        update_join_rule(
            &mut state,
            "remove_allowed_room",
            "knock_restricted",
            "!space:localhost",
        )
        .unwrap();
        assert_eq!(
            state,
            json!({"join_rule":"knock_restricted","org.example.setting":true,"allow":[custom]})
        );
        let mut invite = json!({"join_rule":"invite"});
        update_join_rule(
            &mut invite,
            "restrict_to_room",
            "invite",
            "!space:localhost",
        )
        .unwrap();
        assert_eq!(
            invite,
            json!({"join_rule":"restricted","allow":[{"type":"m.room_membership","room_id":"!space:localhost"}]})
        );
    }
}
