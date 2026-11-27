// Modified for Bloat from matrix-sdk 0.19.1. See BLOAT-PATCH.md.
// Copyright 2026 The Matrix.org Foundation C.I.C.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

use std::collections::{BTreeMap, HashMap};

use matrix_sdk_base::{
    serde_helpers::{extract_redaction_target, extract_relation, extract_thread_root},
    sync::Timeline,
};
use ruma::{
    OwnedEventId, OwnedUserId,
    EventId, UserId,
    events::{
        AnySyncEphemeralRoomEvent,
        receipt::{Receipt, ReceiptEventContent, ReceiptThread, ReceiptType},
        relation::RelationType,
    },
    room_version_rules::RedactionRules,
};

use super::{
    super::{Result, states::StateLockReadGuard},
    read_receipts::MaybeReceiptEventContent,
    room::RoomEventCacheState,
    thread::ThreadEventCacheState,
};

pub fn aggregate_timeline_and_read_receipts_for_room(
    timeline: &Timeline,
    ephemeral: &[AnySyncEphemeralRoomEvent],
) -> (Timeline, MaybeReceiptEventContent) {
    let mut receipts = MaybeReceiptEventContent::none();
    for (event, ty, user, receipt) in receipt_entries(ephemeral) {
        if matches!(receipt.thread, ReceiptThread::Main | ReceiptThread::Unthreaded) {
            append_receipt(&mut receipts, event, ty, user, receipt.clone());
        }
    }
    (timeline.clone(), receipts)
}

pub async fn aggregate_timeline_and_read_receipts_for_threads<'sync, 'state>(
    timeline: &'sync Timeline,
    ephemeral: &'sync [AnySyncEphemeralRoomEvent],
    existing_threads: StateLockReadGuard<'state, HashMap<OwnedEventId, ThreadEventCacheState>>,
    maybe_room: Option<StateLockReadGuard<'state, RoomEventCacheState>>,
    redaction_rules: &'sync RedactionRules,
) -> Result<HashMap<OwnedEventId, (Timeline, MaybeReceiptEventContent)>> {
    let mut new_events_by_thread = HashMap::new();

    let default_entry = || {
        (
            Timeline {
                limited: timeline.limited,
                prev_batch: timeline.prev_batch.clone(),
                events: Vec::new(),
            },
            MaybeReceiptEventContent::none(),
        )
    };

    // Look for in-thread events, i.e. events that are part of threads.
    for (nth, event) in timeline.events.iter().enumerate() {
        match extract_relation(event.raw()) {
            // Ohh, this event relates to another event!
            Some((relation_type, related_event_id)) => match relation_type {
                // `related_event` represents a thread root.
                RelationType::Thread => {
                    new_events_by_thread
                        .entry(related_event_id)
                        .or_insert_with(default_entry)
                        .0
                        .events
                        .push(event.clone());
                }

                // `event` represents an annotation (e.g. reactions), a replacement (an edit), a
                // reference or something custom. Let's see if the `related_event_id` is an
                // in-thread event.
                RelationType::Annotation
                | RelationType::Replacement
                | RelationType::Reference
                | _ => {
                    // First, look for the related event in `timeline` backwards.
                    let thread_root = match timeline.events[..nth]
                        .iter()
                        .rev()
                        .find(|event| event.event_id() == Some(&related_event_id))
                    {
                        // The related event has been found in the `timeline`! Extract its thread
                        // root.
                        Some(related_event) => extract_thread_root(related_event.raw()),

                        // Not in `timeline`, okay, look for the related event in the `room` as it
                        // knows about all the events, and then extract its thread root.
                        None => match &maybe_room {
                            Some(room) => room.find_event(&related_event_id).await?.and_then(
                                |(_location, related_event)| {
                                    extract_thread_root(related_event.raw())
                                },
                            ),
                            None => None,
                        },
                    };
                    if let Some(thread_root) = thread_root.or_else(|| existing_threads.contains_key(&related_event_id).then(|| related_event_id.clone())) {
                        new_events_by_thread
                            .entry(thread_root)
                            .or_insert_with(default_entry)
                            .0
                            .events
                            .push(event.clone());
                    }
                }
            },

            // No explicit relation, okay, but it can still be related to a thread!
            None => {
                // We previously found events that are part of a thread, but we didn't see the
                // thread root yet. And guess what? This might be this event!
                if let Some(event_id) = event.event_id()
                    && existing_threads.contains_key(event_id)
                {
                    new_events_by_thread
                        .entry(event_id.to_owned())
                        .or_insert_with(default_entry)
                        .0
                        .events
                        .push(event.clone());
                }
                // Otherwise, this event might be a redaction that applies to a thread.
                else if let Some(redaction_target) =
                    extract_redaction_target(event.raw(), redaction_rules)
                    && match &maybe_room {
                        Some(room) => room.find_event(&redaction_target).await?.is_some(),
                        None => false,
                    }
                {
                    // The redacted event exists (in the room, because it
                    // contains _all_ the events) **but** the event has been
                    // redacted (in the room). It's no more possible to extract
                    // its thread root (because this information has been
                    // removed).
                    //
                    // But we need to know if the event is part of a thread to
                    // apply the redaction in the thread too. No other choice
                    // than doing a full search…

                    let mut associated_thread_root = None;

                    for thread in existing_threads.values() {
                        if thread.find_event(&redaction_target).await?.is_some() {
                            associated_thread_root = Some(thread.thread_id.clone());
                            break;
                        }
                    }

                    // We've found the thread owning the event being redacted!
                    if let Some(thread_root) = associated_thread_root {
                        new_events_by_thread
                            .entry(thread_root)
                            .or_insert_with(default_entry)
                            .0
                            .events
                            .push(event.clone());
                    }
                }
            }
        }
    }

    for (event, ty, user, receipt) in receipt_entries(ephemeral) {
        if let ReceiptThread::Thread(root) = &receipt.thread {
            let entry = new_events_by_thread.entry(root.clone()).or_insert_with(default_entry);
            append_receipt(&mut entry.1, event, ty, user, receipt.clone());
        }
    }

    Ok(new_events_by_thread)
}

pub fn aggregate_timeline_for_pinned_events(
    timeline: &Timeline,
    pinned_event_ids: &[OwnedEventId],
    redaction_rules: &RedactionRules,
) -> Timeline {
    let mut new_timeline = Timeline {
        limited: timeline.limited,
        prev_batch: timeline.prev_batch.clone(),
        events: Vec::new(),
    };

    // No events are pinned? The `Timeline` must be empty.
    if pinned_event_ids.is_empty() {
        return new_timeline;
    }

    // Look for events that relate to pinned events. We already know the
    // pinned-events, we don't need to look for them. We are only interested by
    // related events.
    for event in &timeline.events {
        match extract_relation(event.raw()) {
            // Ohh, this event relates to another event!
            Some((relation_type, related_event_id)) => match relation_type {
                // `event` relates to a thread: not what we want.
                RelationType::Thread => {}

                // `event` represents an annotation (e.g. reactions), a replacement (an edit), a
                // reference or something custom. Let's see if the `related_event_id` is a
                // pinned-event.
                RelationType::Annotation
                | RelationType::Replacement
                | RelationType::Reference
                | _ => {
                    if pinned_event_ids.contains(&related_event_id) {
                        new_timeline.events.push(event.clone());
                    }
                }
            },

            // No explicit relation, but it can be a redaction of a pinned-event!
            None => {
                if let Some(redaction_target) =
                    extract_redaction_target(event.raw(), redaction_rules)
                    && pinned_event_ids.contains(&redaction_target)
                {
                    new_timeline.events.push(event.clone());
                }
            }
        }
    }

    new_timeline
}

// Modified by Bloat: each receipt in a sync event has its own user and
// scope. A single event can carry both room and thread receipts.
fn receipt_entries(events: &[AnySyncEphemeralRoomEvent])
    -> impl Iterator<Item = (&OwnedEventId, &ReceiptType, &OwnedUserId, &Receipt)> {
    events.iter().filter_map(|event| match event {
        AnySyncEphemeralRoomEvent::Receipt(receipt) => Some(&receipt.content),
        _ => None,
    }).flat_map(|content| content.iter()).flat_map(|(event, types)| {
        types.iter().flat_map(move |(ty, users)| users.iter().map(move |(user, receipt)| (event, ty, user, receipt)))
    })
}

fn append_receipt(receipts: &mut MaybeReceiptEventContent, event: &EventId, ty: &ReceiptType, user: &UserId, receipt: Receipt) {
    receipts.get_or_insert_with(|| ReceiptEventContent(BTreeMap::new())).0
        .entry(event.to_owned()).or_default().entry(ty.clone()).or_default().insert(user.to_owned(), receipt);
}

#[cfg(feature = "sqlite")]
pub(super) async fn project_unthreaded_receipts(
    room: &crate::Room,
    ephemeral: &[AnySyncEphemeralRoomEvent],
    threads: &mut HashMap<OwnedEventId, (Timeline, MaybeReceiptEventContent)>,
) -> Result<()> {
    use matrix_sdk_base::event_cache::store::EventCacheStoreError;
    let client = room.client();
    let Some(store) = client.local_thread_store() else { return Ok(()) };
    // Only the signed-in user's room-wide receipts affect local unread counts.
    for (anchor, ty, user, receipt) in receipt_entries(ephemeral).filter(|(_, ty, user, receipt)| {
        user.as_str() == room.own_user_id().as_str() && matches!(ty, ReceiptType::Read | ReceiptType::ReadPrivate)
            && receipt.thread == ReceiptThread::Unthreaded
    }) {
        let mut roots = threads.keys().cloned().collect::<std::collections::HashSet<_>>();
        roots.extend(store.unread_threads(room.room_id()).await.map_err(EventCacheStoreError::from)?.into_iter().map(|(root, _)| root));
        let positions = store.thread_positions_at_room_receipt(room.room_id(), anchor, roots.into_iter().collect()).await.map_err(EventCacheStoreError::from)?;
        for (root, end) in positions {
            let mut projected = receipt.clone();
            projected.thread = ReceiptThread::Thread(root.clone());
            let entry = threads.entry(root).or_insert_with(|| (Timeline::default(), MaybeReceiptEventContent::none()));
            append_receipt(&mut entry.1, &end, ty, user, projected);
        }
    }
    Ok(())
}
