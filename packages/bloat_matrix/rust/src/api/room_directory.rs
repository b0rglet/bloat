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

/// Only prose can notify someone. Quoted text, code and link targets are inert.
pub(super) fn message_mentions(body: &str) -> Result<Mentions, CoreError> {
    use pulldown_cmark::{Event, Parser, Tag, TagEnd};
    let mut mentions = Mentions::new();
    let mut ignored = 0usize;
    for (event, range) in Parser::new(body).into_offset_iter() {
        match event {
            Event::Start(
                Tag::CodeBlock(_) | Tag::BlockQuote(_) | Tag::Link { .. } | Tag::Image { .. },
            ) => ignored += 1,
            Event::End(
                TagEnd::CodeBlock | TagEnd::BlockQuote(_) | TagEnd::Link | TagEnd::Image,
            ) => ignored -= 1,
            Event::Text(_) if ignored == 0 => {
                for token in body[range].split_whitespace() {
                    let token = token.trim_end_matches(['.', ',', ';', '!', '?', ')', ']', '}']);
                    if token == "@room" {
                        mentions.room = true;
                    } else if token.starts_with('@')
                        && let Ok(user) = UserId::parse(token)
                    {
                        mentions.user_ids.insert(user);
                    }
                }
            }
            _ => {}
        }
    }
    if mentions.user_ids.len() > 100 {
        return Err(CoreError::invalid(
            "Mention at most 100 people in one message.",
        ));
    }
    Ok(mentions)
}

fn message_content(body: String) -> Result<RoomMessageEventContent, CoreError> {
    if body.trim().is_empty() || body.len() > 32_000 {
        return Err(CoreError::invalid(
            "Messages must contain text and be smaller than 32 KB.",
        ));
    }
    let mentions = message_mentions(&body)?;
    Ok(RoomMessageEventContent::text_markdown(body).add_mentions(mentions))
}

fn command_content(body: String, commands: bool) -> Result<RoomMessageEventContent, CoreError> {
    if !commands {
        return message_content(body);
    }
    let action = if let Some(action) = body.strip_prefix("/me ") {
        action.to_owned()
    } else if body == "/slap" || body.starts_with("/slap ") {
        let target = body["/slap".len()..].trim();
        if target.is_empty() || target.contains(['\r', '\n']) {
            return Err(CoreError::invalid(
                "Use /slap followed by a name on one line.",
            ));
        }
        format!("slaps {target} around a bit with a large trout")
    } else if body == "/time" || body.starts_with("/time ") {
        return super::time_command::time_content(&body["/time".len()..]);
    } else if body.starts_with("//") {
        return message_content(body[1..].to_owned());
    } else {
        return message_content(body);
    };
    let content = message_content(action)?;
    let mut emote = RoomMessageEventContent::emote_markdown(content.msgtype.body());
    emote.mentions = content.mentions;
    Ok(emote)
}

pub(super) async fn composed_content(
    room: &matrix_sdk::Room,
    body: String,
    commands: bool,
) -> Result<RoomMessageEventContent, CoreError> {
    let mut content = command_content(body, commands)?;
    if let Some(mentions) = &mut content.mentions
        && mentions.room
    {
        let powers = room
            .power_levels()
            .await
            .map_err(|_| CoreError::invalid("Could not check room mention permissions."))?;
        if !powers.user_can_trigger_room_notification(room.own_user_id()) {
            return Err(CoreError::invalid(
                "You do not have permission to notify everyone in this room.",
            ));
        }
    }
    Ok(content)
}

#[cfg(test)]
#[test]
fn trout_command_produces_an_emote_and_respects_literal_text() {
    use matrix_sdk::ruma::events::room::message::MessageType;
    let action = command_content("/slap River Song".into(), true).unwrap();
    assert!(matches!(action.msgtype, MessageType::Emote(_)));
    assert_eq!(
        action.msgtype.body(),
        "slaps River Song around a bit with a large trout"
    );
    for (input, commands) in [
        ("//slap River".to_owned(), true),
        ("/slap River".to_owned(), false),
    ] {
        let literal = command_content(input, commands).unwrap();
        assert!(matches!(literal.msgtype, MessageType::Text(_)));
        assert_eq!(literal.msgtype.body(), "/slap River");
    }
    assert!(command_content("/slap ".into(), true).is_err());
}

impl ChatSession {
    pub async fn room_directory(
        &self,
        room_id: String,
        query: String,
    ) -> Result<RoomDirectory, CoreError> {
        self.room_directory_page(room_id, query, None).await
    }

    pub async fn room_directory_page(
        &self,
        room_id: String,
        query: String,
        from: Option<String>,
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
            .members(RoomMemberships::ACTIVE | RoomMemberships::BAN)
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
        let next_cursor = member_page(&mut matching, from)?;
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
            next_cursor,
        })
    }

    pub async fn create_private_room(
        &self,
        name: String,
        topic: String,
    ) -> Result<RoomChange, CoreError> {
        self.create_conversation(name, topic, false, false, true, String::new())
            .await
    }

    pub async fn create_conversation(
        &self,
        name: String,
        topic: String,
        public: bool,
        space: bool,
        encrypted: bool,
        alias: String,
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
        if !alias.is_empty() {
            if alias.len() > 200
                || alias.contains([':', '#'])
                || alias.chars().any(char::is_whitespace)
            {
                return Err(CoreError::invalid(
                    "Enter a local room address without a # or server name.",
                ));
            }
            request.room_alias_name = Some(alias);
        }
        request.preset = Some(if public {
            RoomPreset::PublicChat
        } else {
            RoomPreset::PrivateChat
        });
        if public {
            request.visibility = matrix_sdk::ruma::api::client::room::Visibility::Public;
        }
        if space {
            let mut creation = create_room::v3::CreationContent::new();
            creation.room_type = Some(matrix_sdk::ruma::room::RoomType::Space);
            request.creation_content = Some(Raw::new(&creation).expect("valid Space creation"));
        }
        if !space {
            request.power_level_content_override = Some(call_power_levels().cast_unchecked());
        }
        if encrypted && !space {
            request.initial_state = vec![Raw::from_json_string(serde_json::json!({
            "type":"m.room.encryption", "state_key":"", "content":{"algorithm":"m.megolm.v1.aes-sha2"}
        }).to_string()).expect("static encryption state")];
        }
        let room = self.client.create_room(request).await.map_err(|error| {
            super::rooms::action_error(
                "create the room; check your room list before retrying",
                &error,
            )
        })?;
        self.room_changes.notify_one();
        if encrypted
            && !space
            && !room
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

fn member_page(
    members: &mut Vec<RoomPerson>,
    from: Option<String>,
) -> Result<Option<String>, CoreError> {
    if let Some(from) = from {
        let after: (String, String) = serde_json::from_str(&from)
            .map_err(|_| CoreError::invalid("Invalid member page. Refresh the member list."))?;
        members.retain(|member| (member.name.to_lowercase(), member.id.clone()) > after);
    }
    let has_more = members.len() > 200;
    members.truncate(200);
    Ok(if has_more {
        members.last().map(|member| {
            serde_json::to_string(&(member.name.to_lowercase(), &member.id)).expect("string cursor")
        })
    } else {
        None
    })
}

/// Lets every member join the room's calls, as Element's room creation does.
/// Servers replace the default `events` map with an override's rather than
/// merging it, so the defaults are restated.
pub(super) fn call_power_levels() -> Raw<serde_json::Value> {
    Raw::new(&serde_json::json!({
        "events": {
            "m.room.name": 50,
            "m.room.power_levels": 100,
            "m.room.history_visibility": 100,
            "m.room.canonical_alias": 50,
            "m.room.avatar": 50,
            "m.room.tombstone": 100,
            "m.room.server_acl": 100,
            "m.room.encryption": 100,
            super::calls::membership::MEMBER_EVENT_TYPE: 0,
        },
    }))
    .expect("static power levels")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn member_pages_reach_all_matches_and_do_not_shift_when_earlier_members_join() {
        let member = |i: usize| RoomPerson {
            id: format!("@member{i:04}:test"),
            name: format!("Member {i:04}"),
            membership: "join".into(),
        };
        let mut all = (1..=1001).map(member).collect::<Vec<_>>();
        let mut cursor = None;
        let mut ids = Vec::new();
        loop {
            let mut page = all.clone();
            cursor = member_page(&mut page, cursor).unwrap();
            assert!(page.len() <= 200);
            ids.extend(page.into_iter().map(|member| member.id));
            if cursor.is_none() {
                break;
            }
            if ids.len() == 200 {
                all.insert(0, member(0));
            }
        }
        assert_eq!(ids, (1..=1001).map(|i| member(i).id).collect::<Vec<_>>());
    }
    #[test]
    fn markdown_has_a_plain_fallback_and_sdk_formatted_content() {
        use matrix_sdk::ruma::events::room::message::MessageType;
        let content =
            message_content("**bold** and `code`\n\n```\nlet x = 1;\n```".into()).unwrap();
        let MessageType::Text(text) = content.msgtype else {
            panic!("expected text");
        };
        assert!(text.body.contains("**bold**"));
        let html = text.formatted.expect("Markdown formatting");
        assert!(html.body.contains("<strong>bold</strong>"));
        assert!(html.body.contains("<pre><code>let x = 1;"));
    }
    #[test]
    fn mentions_are_explicit_bounded_and_skip_code_and_quotes() {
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
        assert!(content.mentions.as_ref().unwrap().room);
        assert!(content.mentions.unwrap().user_ids.is_empty());
        assert!(
            !message_mentions("> @room\n\n`@room` [@room](https://example.org)")
                .unwrap()
                .room
        );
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
