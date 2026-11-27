//! SDK-owned receipt ordering. The application supplies positions it viewed;
//! the SDK decides whether each receipt would advance its existing frontier.
use super::{errors::read_state_error, session::ChatSession, types::*};
use matrix_sdk::ruma::api::client::receipt::create_receipt::v3::ReceiptType;
use matrix_sdk::{
    Room, RoomState,
    room::Receipts,
    ruma::{EventId, events::marked_unread::MarkedUnreadEventContent},
};
use matrix_sdk_ui::timeline::{RoomExt, TimelineFocus, TimelineReadReceiptTracking};

/// A real room event anchors fully-read progress before the first seen receipt.
/// Otherwise Matrix's absent-marker fallback would make a first seen receipt
/// implicitly clear every earlier gap on other devices.
pub(super) async fn initial_anchor(room: &Room) -> Result<Option<String>, CoreError> {
    if let Some(id) = room.fully_read_event_id() {
        return Ok(Some(id.to_string()));
    }
    // Without an explicit marker, use the immutable room creation event.
    // Sync may move the implicit seen position between two attempts to persist
    // the first marker; using that position could silently close an unread gap.
    use matrix_sdk::{
        deserialized_responses::RawSyncOrStrippedState,
        ruma::events::room::create::RoomCreateEventContent,
    };
    match room
        .get_state_event_static::<RoomCreateEventContent>()
        .await
    {
        Ok(Some(RawSyncOrStrippedState::Sync(raw))) => {
            raw.get_field::<String>("event_id").map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "The room's read anchor could not be read.",
                    false,
                )
            })
        }
        Ok(_) => Ok(None),
        Err(error) => Err(read_state_error(&error)),
    }
}

/// Project hidden SDK state events/read markers onto the displayed messages.
/// A known marker before the first displayed message permits contiguous reads;
/// a marker before an omitted portion of the 500-message window does not.
pub(super) fn read_context<'a>(
    items: impl Iterator<Item = &'a matrix_sdk_ui::timeline::TimelineItem>,
    messages: &[TimelineMessage],
    anchor: Option<String>,
) -> (Option<String>, bool) {
    use matrix_sdk_ui::timeline::{TimelineItemContent, VirtualTimelineItem};
    let items = items.collect::<Vec<_>>();
    let cursor = anchor
        .as_ref()
        .and_then(|id| {
            items.iter().position(|item| {
                item.as_event()
                    .and_then(|event| event.event_id())
                    .is_some_and(|event| event.as_str() == id)
            })
        })
        .or_else(|| {
            items
                .iter()
                .position(|item| matches!(item.as_virtual(), Some(VirtualTimelineItem::ReadMarker)))
        });
    let Some(cursor) = cursor else {
        let at_start = anchor.is_none()
            && items
                .iter()
                .any(|item| matches!(item.as_virtual(), Some(VirtualTimelineItem::TimelineStart)));
        return (anchor, at_start);
    };
    let displayed = messages
        .iter()
        .filter_map(|m| m.event_id.as_deref())
        .collect::<std::collections::HashSet<_>>();
    let positions = items
        .iter()
        .enumerate()
        .filter_map(|(index, item)| {
            let event = item.as_event()?;
            matches!(event.content(), TimelineItemContent::MsgLike(_))
                .then(|| event.event_id())
                .flatten()
                .map(|id| (index, id.as_str()))
        })
        .collect::<Vec<_>>();
    if let Some((_, id)) = positions.iter().rev().find(|(index, _)| *index <= cursor)
        && displayed.contains(id)
    {
        return (Some((*id).to_owned()), false);
    }
    let next = positions
        .iter()
        .find(|(index, _)| *index > cursor)
        .map(|(_, id)| *id);
    let first = messages.iter().find_map(|m| m.event_id.as_deref());
    (anchor, first.is_some() && next == first)
}

pub(super) fn read_timeline_error(error: matrix_sdk_ui::timeline::Error) -> CoreError {
    match error {
        matrix_sdk_ui::timeline::Error::Sdk(error) => read_state_error(&error),
        _ => CoreError::new(
            CoreErrorKind::Storage,
            "The room's local read history could not be loaded. It will be retried.",
            true,
        ),
    }
}

impl ChatSession {
    async fn publish_read_change(&self, room: &Room) -> RoomChange {
        // A read response can arrive after a concurrent leave. It must never
        // publish that departed room as a newly joined conversation.
        self.changed((room.state() == RoomState::Joined).then_some(room))
            .await
    }

    pub async fn advance_read_state(
        &self,
        room_id: String,
        seen_event_id: String,
        fully_read_event_id: Option<String>,
        share_public: bool,
    ) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        let seen = EventId::parse(seen_event_id).map_err(|_| {
            CoreError::new(CoreErrorKind::InvalidInput, "Invalid read position.", false)
        })?;
        let fully = fully_read_event_id
            .map(EventId::parse)
            .transpose()
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::InvalidInput,
                    "Invalid fully-read position.",
                    false,
                )
            })?;
        // Receipt requests are serialized independently of the send/membership
        // locks, so an offline read update cannot hold up the durable send queue.
        let _guard = self.read_updates.lock().await;
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let fully = if fully.is_none() && room.fully_read_event_id().is_none() {
            let anchor = initial_anchor(&room).await?.ok_or_else(|| {
                CoreError::new(
                    CoreErrorKind::RoomUnavailable,
                    "Read progress is waiting for the room's history to load.",
                    true,
                )
            })?;
            Some(EventId::parse(anchor).map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "The room's read anchor is invalid.",
                    false,
                )
            })?)
        } else {
            fully
        };
        // This live timeline excludes threaded events even if another view has
        // opened a thread or focused a link to one. Its SDK ordering checks
        // therefore use the main receipt scope.
        let cached = self.recent_timelines.lock().await.get(&room_id, None);
        let timeline = match cached {
            Some(timeline) => timeline,
            None => std::sync::Arc::new(
                room.timeline_builder()
                    .with_focus(TimelineFocus::Live {
                        hide_threaded_events: true,
                    })
                    .track_read_marker_and_receipts(TimelineReadReceiptTracking::AllEvents)
                    .build()
                    .await
                    .map_err(read_timeline_error)?,
            ),
        };
        if fully.is_some() {
            // Persist the contiguous boundary first. A later network failure
            // must not let Matrix's absent-marker fallback advance it to seen.
            timeline
                .send_multiple_receipts(Receipts::new().fully_read_marker(fully))
                .await
                .map_err(|error| read_state_error(&error))?;
        }
        timeline
            .send_single_receipt(ReceiptType::ReadPrivate, seen.clone())
            .await
            .map_err(|error| read_state_error(&error))?;
        if share_public {
            timeline
                .send_single_receipt(ReceiptType::Read, seen)
                .await
                .map_err(|error| read_state_error(&error))?;
        }
        Ok(self.publish_read_change(&room).await)
    }

    pub async fn set_room_unread(
        &self,
        room_id: String,
        unread: bool,
    ) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        let _guard = self.read_updates.lock().await;
        let room = self.room(&room_id)?;
        room.set_account_data(MarkedUnreadEventContent::new(unread))
            .await
            .map_err(|error| read_state_error(&error))?;
        Ok(self.publish_read_change(&room).await)
    }
}
