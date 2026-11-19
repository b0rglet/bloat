// SDK-owned effective-message projection shared by local search and export.
use matrix_sdk_base::{
    check_validity_of_replacement_events,
    deserialized_responses::{
        DecryptedRoomEvent, TimelineEvent, UnsignedDecryptionResult, UnsignedEventLocation,
    },
};
use ruma::{
    MilliSecondsSinceUnixEpoch, RoomId,
    events::room::message::{MessageType, RoomMessageEventContentWithoutRelation},
};
use serde_json::Value;
fn message(event: &TimelineEvent) -> Option<Value> {
    let json: Value = serde_json::from_str(event.raw().json().get()).ok()?;
    (json.get("type")?.as_str()? == "m.room.message"
        && json
            .get("unsigned")
            .and_then(|v| v.get("redacted_because"))
            .is_none())
    .then_some(json)
}
// Outer None is malformed content; inner None is a valid non-text message.
// Keep that distinction so an image edit removes old searchable text while a
// malformed edit is ignored just as it is by the SDK timeline.
fn content_text(content: &Value) -> Option<Option<String>> {
    let parsed: RoomMessageEventContentWithoutRelation =
        serde_json::from_value(content.clone()).ok()?;
    Some(match parsed.msgtype {
        MessageType::Text(value) => Some(value.body),
        MessageType::Notice(value) => Some(value.body),
        MessageType::Emote(value) => Some(value.body),
        _ => None,
    })
}
fn bundled_edit(original: &TimelineEvent, json: &Value, room_id: &RoomId) -> Option<TimelineEvent> {
    let value = json.get("unsigned")?.get("m.relations")?.get("m.replace")?;
    if value
        .get("room_id")
        .is_some_and(|value| value.as_str() != Some(room_id.as_str()))
    {
        return None;
    }
    let raw = ruma::serde::Raw::new(value).ok()?;
    match original
        .kind
        .unsigned_encryption_map()
        .and_then(|map| map.get(&UnsignedEventLocation::RelationsReplace))
    {
        Some(UnsignedDecryptionResult::Decrypted(info)) => Some(TimelineEvent::from_decrypted(
            DecryptedRoomEvent {
                event: raw.cast_unchecked(),
                encryption_info: info.clone(),
                unsigned_encryption_info: None,
            },
            None,
        )),
        Some(UnsignedDecryptionResult::UnableToDecrypt(_)) => None,
        None => Some(TimelineEvent::from_plaintext(raw.cast_unchecked())),
    }
}
fn is_redacted(event: &TimelineEvent) -> bool {
    let Ok(json) = serde_json::from_str::<Value>(event.raw().json().get()) else {
        return false;
    };
    json.get("unsigned")
        .and_then(|v| v.get("redacted_because"))
        .is_some()
        || json
            .get("content")
            .and_then(Value::as_object)
            .is_some_and(|content| content.is_empty())
}
fn replacement_target(json: &Value) -> Option<&str> {
    let relation = json.get("content")?.get("m.relates_to")?;
    (relation.get("rel_type")?.as_str()? == "m.replace")
        .then(|| relation.get("event_id")?.as_str())
        .flatten()
}
/// Resolve replacements with Matrix's timestamp/event-ID order, independent of
/// arrival order. Kept as a slice convenience for callers with cached relations.
pub fn current_body_and_source(
    original: &TimelineEvent,
    edits: &[TimelineEvent],
    room_id: &RoomId,
) -> Option<(String, TimelineEvent)> {
    let bundled_id = bundled_edit_id(original);
    let direct_bundle = edits
        .iter()
        .find(|edit| edit.event_id() == bundled_id.as_deref());
    let mut state = MessageProjection::new(original, room_id, direct_bundle)?;
    for edit in edits {
        state.apply(edit);
    }
    state.finish()
}

pub(super) fn bundled_edit_id(original: &TimelineEvent) -> Option<ruma::OwnedEventId> {
    let json = message(original)?;
    let id = json
        .get("unsigned")?
        .get("m.relations")?
        .get("m.replace")?
        .get("event_id")?
        .as_str()?;
    ruma::EventId::parse(id).ok()
}

// Relation rows can be arbitrarily numerous. Keep just the best valid edit,
// instead of materializing every edit to a message in one Vec.
pub(super) struct MessageProjection {
    original: TimelineEvent,
    room_id: ruma::OwnedRoomId,
    text: Option<String>,
    source: TimelineEvent,
    selected: Option<(MilliSecondsSinceUnixEpoch, ruma::OwnedEventId)>,
}
impl MessageProjection {
    pub(super) fn into_source(self) -> TimelineEvent {
        self.source
    }
    pub(super) fn new(
        original: &TimelineEvent,
        room_id: &RoomId,
        direct_bundle: Option<&TimelineEvent>,
    ) -> Option<Self> {
        let json = message(original)?;
        original.event_id()?;
        original.sender()?;
        original.timestamp()?;
        if json
            .get("room_id")
            .is_some_and(|value| value.as_str() != Some(room_id.as_str()))
        {
            return None;
        }
        if replacement_target(&json).is_some() {
            return None;
        }
        let text = content_text(json.get("content")?)?;
        let mut state = Self {
            original: original.clone(),
            room_id: room_id.to_owned(),
            text,
            source: original.clone(),
            selected: None,
        };
        let bundled = bundled_edit(original, &json, room_id).filter(|bundle| {
            !direct_bundle
                .is_some_and(|direct| direct.event_id() == bundle.event_id() && is_redacted(direct))
        });
        if let Some(bundled) = bundled {
            state.apply(&bundled);
        }
        Some(state)
    }
    pub(super) fn apply(&mut self, edit: &TimelineEvent) {
        let Some(json) = message(edit) else { return };
        if json
            .get("room_id")
            .is_some_and(|value| value.as_str() != Some(self.room_id.as_str()))
        {
            return;
        }
        if check_validity_of_replacement_events(
            self.original.raw(),
            self.original.encryption_info().map(|value| value.as_ref()),
            edit.raw(),
            edit.encryption_info().map(|value| value.as_ref()),
        )
        .is_err()
        {
            return;
        }
        let Some(updated) = json
            .get("content")
            .and_then(|value| value.get("m.new_content"))
            .and_then(content_text)
        else {
            return;
        };
        // Raw protocol timestamps, not presentation timestamps capped by receipt
        // time or a thread root. Invalid newer edits do not reserve an order.
        let Some(timestamp) = json.get("origin_server_ts").and_then(|value| {
            serde_json::from_value::<MilliSecondsSinceUnixEpoch>(value.clone()).ok()
        }) else {
            return;
        };
        let Some(event_id) = edit.event_id() else {
            return;
        };
        let order = (timestamp, event_id.to_owned());
        if self
            .selected
            .as_ref()
            .is_some_and(|previous| &order < previous)
        {
            return;
        }
        self.text = updated;
        self.source = edit.clone();
        self.selected = Some(order);
    }
    pub(super) fn finish(self) -> Option<(String, TimelineEvent)> {
        self.text.map(|text| (text, self.source))
    }
}
