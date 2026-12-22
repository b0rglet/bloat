//! Mutations stay on the SDK's persistent send queue. App row IDs are resolved
//! against the selected SDK timeline, including local-echo acknowledgement races.
use std::{collections::HashMap, sync::Arc};

use matrix_sdk::{
    Room,
    room::edit::EditedContent,
    ruma::events::{
        AnyMessageLikeEventContent,
        room::message::{MessageType, Relation, RoomMessageEventContentWithoutRelation},
    },
    send_queue::LocalEchoContent,
};
use matrix_sdk_ui::timeline::{EventTimelineItem, Timeline};

use super::{session::ChatSession, types::*};

fn storage(message: &str) -> CoreError {
    CoreError::new(CoreErrorKind::Storage, message, true)
}
pub(super) fn editable_body(kind: &MessageType) -> bool {
    match kind {
        MessageType::Text(_) | MessageType::Emote(_) => true,
        MessageType::Image(m) => m.caption().is_some(),
        MessageType::File(m) => m.caption().is_some(),
        MessageType::Audio(m) => m.caption().is_some(),
        MessageType::Video(m) => m.caption().is_some(),
        _ => false,
    }
}

impl ChatSession {
    /// The live composer handles local echoes directly. Fall back to the
    /// homeserver's sender filter when its latest window lacks an editable row.
    pub async fn latest_edit_page(
        &self,
        room_id: String,
        thread_root: Option<String>,
        from: Option<String>,
    ) -> Result<LatestEditPage, CoreError> {
        let room = self.room(&room_id)?;
        let mut options = matrix_sdk::room::MessagesOptions::backward().from(from.as_deref());
        options.limit = 100u32.into();
        options.filter.senders = Some(vec![room.own_user_id().to_owned()]);
        options.filter.types = Some(vec!["m.room.message".into(), "m.room.encrypted".into()]);
        let page = room
            .messages(options)
            .await
            .map_err(|error| super::rooms::action_error("find your last message", &error))?;
        let event_id = page
            .chunk
            .iter()
            .filter_map(super::media::original_message)
            .find(|event| {
                let root = match &event.content.relates_to {
                    Some(Relation::Thread(thread)) => Some(thread.event_id.as_str()),
                    _ => None,
                };
                event.sender == room.own_user_id()
                    && root == thread_root.as_deref()
                    && editable_body(&event.content.msgtype)
            })
            .map(|event| event.event_id.to_string());
        let next = page
            .end
            .filter(|token| Some(token) != from.as_ref() && event_id.is_none());
        Ok(LatestEditPage { event_id, next })
    }

    pub(super) async fn message_target(
        &self,
        room_id: &str,
        row_id: &str,
    ) -> Result<(Arc<Timeline>, EventTimelineItem), CoreError> {
        self.ensure_open()?;
        self.room(room_id)?;
        let timeline = self
            .active_timeline
            .lock()
            .await
            .as_ref()
            .filter(|active| active.timeline.room().room_id().as_str() == room_id)
            .map(|active| active.timeline.clone())
            .ok_or_else(|| {
                CoreError::invalid("Open this conversation before changing its messages.")
            })?;
        let item = timeline
            .items()
            .await
            .iter()
            .find(|item| item.unique_id().0 == row_id)
            .and_then(|item| item.as_event())
            .cloned()
            .ok_or_else(|| {
                CoreError::invalid("This message is no longer in the loaded conversation.")
            })?;
        Ok((timeline, item))
    }

    pub async fn reply_message(
        &self,
        room_id: String,
        row_id: String,
        body: String,
    ) -> Result<(), CoreError> {
        let content = super::room_directory::composed_content(&self.room(&room_id)?, body, true)
            .await?
            .into();
        let _guard = self.lock_room(&room_id).await?;
        let (timeline, event_id) = if let Ok(timeline) =
            self.selected_thread(&room_id, &row_id).await
        {
            // A long thread's root can be outside its projected window.
            // Accept only this selected thread's exact stable root ID;
            // the SDK fetches/validates the reply and enforces threading.
            let root = matrix_sdk::ruma::EventId::parse(row_id)
                .map_err(|_| CoreError::invalid("Invalid thread root identifier."))?;
            (timeline, root)
        } else {
            let (timeline, item) = self.message_target(&room_id, &row_id).await?;
            if !item.can_be_replied_to()
                || (item.content().as_message().is_none() && !item.content().is_sticker())
            {
                return Err(CoreError::invalid("This message cannot be replied to."));
            }
            let event_id = item
                .event_id()
                .ok_or_else(|| {
                    CoreError::invalid("Wait for this message to finish sending before replying.")
                })?
                .to_owned();
            (timeline, event_id)
        };
        timeline
            .send_reply(content, event_id)
            .await
            .map_err(|_| storage("Could not queue the reply. Your draft has been kept."))?;
        Ok(())
    }

    pub async fn edit_message(
        &self,
        room_id: String,
        row_id: String,
        body: String,
    ) -> Result<(), CoreError> {
        let room = self.room(&room_id)?;
        let content = if body.trim().is_empty() {
            None
        } else {
            Some(RoomMessageEventContentWithoutRelation::from(
                super::room_directory::composed_content(&room, body, false).await?,
            ))
        };
        let _guard = self.lock_room(&room_id).await?;
        let (timeline, item) = self.message_target(&room_id, &row_id).await?;
        let message = item
            .content()
            .as_message()
            .filter(|message| item.is_editable() && editable_body(message.msgtype()))
            .ok_or_else(|| CoreError::invalid("This message is no longer editable."))?;
        let edited = match message.msgtype() {
            MessageType::Text(_) | MessageType::Emote(_) => {
                let mut content =
                    content.ok_or_else(|| CoreError::invalid("Enter some text for the edit."))?;
                if matches!(message.msgtype(), MessageType::Emote(_)) {
                    let mentions = content.mentions.take();
                    content =
                        RoomMessageEventContentWithoutRelation::emote_plain(content.msgtype.body());
                    content.mentions = mentions;
                }
                EditedContent::RoomMessage(content)
            }
            _ => {
                let (caption, formatted_caption, mentions) = match content {
                    Some(content) => {
                        let MessageType::Text(text) = content.msgtype else {
                            return Err(CoreError::invalid("Invalid caption."));
                        };
                        (Some(text.body), text.formatted, content.mentions)
                    }
                    None => (None, None, None),
                };
                EditedContent::MediaCaption {
                    caption,
                    formatted_caption,
                    mentions,
                }
            }
        };
        timeline
            .edit(&item.identifier(), edited)
            .await
            .map_err(|_| storage("Could not queue the edit. Your changes have been kept."))
    }

    pub async fn toggle_reaction(
        &self,
        room_id: String,
        row_id: String,
        key: String,
    ) -> Result<(), CoreError> {
        if key.trim().is_empty() || key.len() > 128 || key.chars().any(char::is_control) {
            return Err(CoreError::invalid(
                "Choose a reaction smaller than 128 bytes.",
            ));
        }
        let _guard = self.lock_room(&room_id).await?;
        let (timeline, item) = self.message_target(&room_id, &row_id).await?;
        let Some(event_id) = item
            .event_id()
            .filter(|_| item.content().as_message().is_some() || item.content().is_sticker())
        else {
            return Err(CoreError::invalid("This message cannot be reacted to yet."));
        };
        let added = timeline
            .toggle_reaction(&item.identifier(), &key)
            .await
            .map_err(|_| storage("Could not update this reaction. Try again."))?;
        if added {
            // Enqueue completes before the SDK timeline sees its local echo.
            // Keep the room guard through that handoff. A second toggle in
            // the gap would queue a duplicate and stall subsequent sends.
            use futures_util::StreamExt;
            let (_, updates) = timeline.subscribe().await;
            futures_util::pin_mut!(updates);
            let echo = async {
                while let Some(row) = timeline.item_by_event_id(event_id).await {
                    if row.content().reactions().is_some_and(|reactions| {
                        reactions.get(&key).is_some_and(|senders| {
                            senders.contains_key(timeline.room().own_user_id())
                        })
                    }) || updates.next().await.is_none()
                    {
                        break;
                    }
                }
            };
            // Never wait for a network acknowledgement or hold a closing
            // timeline indefinitely. The SDK already owns the queued send.
            tokio::select! {
                _ = self.stop.cancelled() => {}
                _ = tokio::time::timeout(std::time::Duration::from_secs(1), echo) => {}
            }
        }
        Ok(())
    }

    pub async fn redact_message(&self, room_id: String, row_id: String) -> Result<(), CoreError> {
        let _guard = self.lock_room(&room_id).await?;
        let (timeline, item) = self.message_target(&room_id, &row_id).await?;
        if item.event_id().is_none() || !super::presentation::removable_content(item.content()) {
            return Err(CoreError::invalid(
                "Only sent messages can be removed here.",
            ));
        }
        if !item.is_own() {
            let room = self.room(&room_id)?;
            let levels = room.power_levels().await.map_err(|error| {
                super::rooms::action_error("check removal permissions", &error.into())
            })?;
            if !levels.user_can_redact_event_of_other(room.own_user_id()) {
                return Err(CoreError::invalid(
                    "You do not have permission to remove this message.",
                ));
            }
        }
        timeline
            .redact(&item.identifier(), None)
            .await
            .map_err(|_| storage("Could not queue the removal. Try again."))
    }

    pub async fn fetch_reply_details(
        &self,
        room_id: String,
        row_id: String,
    ) -> Result<(), CoreError> {
        let (timeline, item) = self.message_target(&room_id, &row_id).await?;
        let event_id = item
            .event_id()
            .ok_or_else(|| CoreError::invalid("Wait for this reply to finish sending."))?;
        timeline
            .fetch_details_for_event(event_id)
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Network,
                    "Could not load the quoted message. Try again when connected.",
                    true,
                )
            })?;
        let items = timeline.items().await;
        if items
            .iter()
            .filter_map(|item| item.as_event())
            .find(|item| item.event_id() == Some(event_id))
            .and_then(|item| item.content().in_reply_to())
            .is_some_and(|reply| {
                matches!(
                    reply.event,
                    matrix_sdk_ui::timeline::TimelineDetails::Error(_)
                )
            })
        {
            return Err(CoreError::new(
                CoreErrorKind::Network,
                "Could not load the quoted message. Try again when connected.",
                true,
            ));
        }
        Ok(())
    }

    pub async fn cancel_message(
        &self,
        room_id: String,
        transaction_id: String,
    ) -> Result<(), CoreError> {
        let _guard = self.lock_room(&room_id).await?;
        let queue = self.room(&room_id)?.send_queue();
        let (echoes, _) = queue
            .subscribe()
            .await
            .map_err(|_| storage("Could not read the send queue."))?;
        let echo = echoes
            .into_iter()
            .find(|echo| echo.transaction_id.as_str() == transaction_id)
            .ok_or_else(|| CoreError::invalid("This request has already left the send queue."))?;
        let cancelled = match echo.content {
            LocalEchoContent::Event { send_handle, .. } => send_handle.abort().await,
            LocalEchoContent::React { send_handle, .. } => send_handle.abort().await,
            LocalEchoContent::Redaction { send_handle, .. } => send_handle.abort().await,
        }
        .map_err(|_| storage("Could not cancel the queued request. Try again."))?;
        if !cancelled {
            return Err(CoreError::invalid(
                "This request has already finished sending.",
            ));
        }
        // The SDK disables a room queue after a failed send. Removing that
        // request must also let later messages and changes make progress.
        self.resume_room_queue(&queue).await
    }

    /// A wedged SDK request blocks later sends even when its original timeline
    /// is closed. Read the durable room queue when the user asks to recover it.
    pub async fn failed_room_send(
        &self,
        room_id: String,
    ) -> Result<Option<PendingChange>, CoreError> {
        self.ensure_open()?;
        let (echoes, _) = self
            .room(&room_id)?
            .send_queue()
            .subscribe()
            .await
            .map_err(|_| storage("Could not read failed sends for this room."))?;
        Ok(echoes.into_iter().find_map(|echo| {
            let (kind, can_retry) = match echo.content {
                LocalEchoContent::Event {
                    serialized_event,
                    send_error: Some(_),
                    ..
                } => {
                    let kind = if serialized_event.raw().1 == super::thread_names::TYPE {
                        "thread name"
                    } else {
                        match serialized_event.deserialize() {
                            Ok(AnyMessageLikeEventContent::RoomMessage(content))
                                if matches!(content.relates_to, Some(Relation::Replacement(_))) =>
                            {
                                "edit"
                            }
                            Ok(AnyMessageLikeEventContent::Reaction(_)) => "reaction",
                            Ok(AnyMessageLikeEventContent::UnstablePollResponse(_)) => "vote",
                            Ok(AnyMessageLikeEventContent::UnstablePollEnd(_)) => "poll closure",
                            _ => "message",
                        }
                    };
                    (kind, true)
                }
                LocalEchoContent::Redaction {
                    send_error: Some(_),
                    ..
                } => ("removal", false),
                _ => return None,
            };
            Some(PendingChange {
                transaction_id: echo.transaction_id.to_string(),
                kind: kind.to_owned(),
                failed: true,
                can_retry,
            })
        }))
    }
}

/// Expose handles for hidden message changes and poll queue entries, so a failed
/// mutation can be cancelled instead of permanently blocking the room's queue.
pub(super) async fn attach_pending_changes(
    room: &Room,
    messages: &mut [TimelineMessage],
) -> Result<(), CoreError> {
    let indices: HashMap<_, _> = messages
        .iter()
        .enumerate()
        .filter_map(|(i, row)| row.event_id.clone().map(|id| (id, i)))
        .collect();
    let (echoes, _) = room.send_queue().subscribe().await.map_err(|_| {
        storage("Could not read pending message changes. Reopen this conversation to retry.")
    })?;
    for echo in echoes {
        let (target, kind, failed, can_retry) = match echo.content {
            LocalEchoContent::Event {
                serialized_event,
                send_error,
                ..
            } => match serialized_event.deserialize() {
                Ok(AnyMessageLikeEventContent::RoomMessage(content)) => {
                    let Some(Relation::Replacement(replacement)) = content.relates_to else {
                        continue;
                    };
                    (replacement.event_id, "edit", send_error.is_some(), true)
                }
                Ok(AnyMessageLikeEventContent::Reaction(content)) => (
                    content.relates_to.event_id,
                    "reaction",
                    send_error.is_some(),
                    true,
                ),
                Ok(AnyMessageLikeEventContent::UnstablePollResponse(content)) => (
                    content.relates_to.event_id,
                    "vote",
                    send_error.is_some(),
                    true,
                ),
                Ok(AnyMessageLikeEventContent::UnstablePollEnd(content)) => (
                    content.relates_to.event_id,
                    "poll closure",
                    send_error.is_some(),
                    true,
                ),
                _ => continue,
            },
            LocalEchoContent::Redaction {
                redacts,
                send_error,
                ..
            } => (redacts, "removal", send_error.is_some(), false),
            LocalEchoContent::React { .. } => continue,
        };
        if let Some(index) = indices.get(target.as_str()) {
            let row = &mut messages[*index];
            let failed = failed
                || match kind {
                    "edit" => row.edit_status == Some(MessageStatus::Failed),
                    "removal" => row.redaction_status == Some(MessageStatus::Failed),
                    "reaction" => row
                        .reactions
                        .iter()
                        .any(|reaction| reaction.failed && reaction.selected),
                    _ => false,
                };
            row.pending_changes.push(PendingChange {
                transaction_id: echo.transaction_id.to_string(),
                kind: kind.to_owned(),
                failed,
                can_retry,
            });
        }
    }
    Ok(())
}
