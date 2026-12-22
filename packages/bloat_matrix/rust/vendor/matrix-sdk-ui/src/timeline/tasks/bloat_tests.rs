// Bloat regression coverage for this crate.
// SPDX-License-Identifier: Apache-2.0

// Copyright 2025 The Matrix.org Foundation C.I.C.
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

use std::time::Duration;

use matrix_sdk::{
    Client, Room, deserialized_responses::TimelineEvent, test_utils::mocks::MatrixMockServer,
};
use matrix_sdk_base::sync::{JoinedRoomUpdate, RoomUpdates, Timeline};
use matrix_sdk_test::{async_test, event_factory::EventFactory};
use ruma::{EventId, OwnedEventId, room_id, user_id};

use super::*;
use crate::timeline::controller::TimelineSettings;

async fn append(client: &Client, room: &Room, event: TimelineEvent) {
    let mut updates = RoomUpdates::default();
    updates.joined.insert(
        room.room_id().to_owned(),
        JoinedRoomUpdate {
            timeline: Timeline {
                events: vec![event],
                ..Default::default()
            },
            ..Default::default()
        },
    );
    // The SDK's real sync-to-cache insertion, persistence and publication
    // path, not a separate broadcast-channel or vector-diff model.
    client
        .event_cache()
        .handle_room_updates(updates)
        .await
        .unwrap();
}

async fn wait_for_event(controller: &TimelineController, id: &EventId) {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if controller
                .items()
                .await
                .iter()
                .any(|item| item.as_event().and_then(|event| event.event_id()) == Some(id))
            {
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("cache update task did not reach the expected event");
}

#[async_test]
async fn test_bloat_room_overflow_replaces_snapshot_and_subscription() {
    let server = MatrixMockServer::new().await;
    let client = server.client_builder().build().await;
    let room = server
        .sync_joined_room(&client, room_id!("!lag:bloat.test"))
        .await;
    client.event_cache().subscribe().unwrap();
    let (cache, _owner) = room.event_cache().await.unwrap();
    let (_, subscriber) = cache.subscribe().await.unwrap();
    let (_, mut witness) = cache.subscribe().await.unwrap();
    let controller = TimelineController::new(
        room.clone(),
        &TimelineFocus::Live {
            hide_threaded_events: false,
        },
        client.event_cache(),
        None,
        None,
        false,
        TimelineSettings::default(),
    )
    .await
    .unwrap();
    let factory = EventFactory::new()
        .room(room.room_id())
        .sender(user_id!("@peer:bloat.test"));
    let mut expected = Vec::<OwnedEventId>::new();
    for i in 0..40 {
        let id = EventId::parse(format!("$lag-{i}")).unwrap();
        append(
            &client,
            &room,
            factory
                .text_msg(format!("message {i}"))
                .event_id(&id)
                .into_event(),
        )
        .await;
        expected.push(id);
    }
    // Prove the production SDK channel actually overflowed before starting
    // its real update consumer. The witness leaves that consumer untouched.
    assert!(matches!(
        witness.try_recv(),
        Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_))
    ));
    let task = tokio::spawn(room_event_cache_updates_task(
        cache,
        controller.clone(),
        subscriber,
        TimelineFocus::Live {
            hide_threaded_events: false,
        },
    ));
    wait_for_event(&controller, expected.last().unwrap()).await;
    // This event is published only after the reset snapshot was installed.
    // Reaching it proves every stale queued diff was handled or discarded.
    let fence = EventId::parse("$after-reset").unwrap();
    append(
        &client,
        &room,
        factory
            .text_msg("after reset")
            .event_id(&fence)
            .into_event(),
    )
    .await;
    wait_for_event(&controller, &fence).await;
    task.abort();
    let _ = task.await;
    expected.push(fence);
    let actual = controller
        .items()
        .await
        .iter()
        .filter_map(|item| {
            item.as_event()
                .and_then(|event| event.event_id())
                .map(ToOwned::to_owned)
        })
        .collect::<Vec<_>>();
    assert_eq!(
        actual, expected,
        "lag recovery replayed diffs already included in its snapshot"
    );
}

#[async_test]
async fn test_bloat_thread_overflow_replaces_snapshot_and_subscription() {
    let server = MatrixMockServer::new().await;
    let client = server
        .client_builder()
        .on_builder(|builder| {
            builder.with_threading_support(matrix_sdk_base::ThreadingSupport::Enabled {
                with_subscriptions: true,
            })
        })
        .build()
        .await;
    let room = server
        .sync_joined_room(&client, room_id!("!thread-lag:bloat.test"))
        .await;
    client.event_cache().subscribe().unwrap();
    let factory = EventFactory::new()
        .room(room.room_id())
        .sender(user_id!("@peer:bloat.test"));
    let root = EventId::parse("$thread-root").unwrap();
    append(
        &client,
        &room,
        factory.text_msg("root").event_id(&root).into_event(),
    )
    .await;
    let (cache, _owner) = client
        .event_cache()
        .thread(room.room_id(), &root)
        .await
        .unwrap();
    let (initial, subscriber) = cache.subscribe().await.unwrap();
    let (_, mut witness) = cache.subscribe().await.unwrap();
    let controller = TimelineController::new(
        room.clone(),
        &TimelineFocus::Thread {
            root_event_id: root.clone(),
        },
        client.event_cache(),
        None,
        None,
        false,
        TimelineSettings::default(),
    )
    .await
    .unwrap();
    let mut expected = initial
        .iter()
        .filter_map(TimelineEvent::event_id)
        .map(ToOwned::to_owned)
        .collect::<Vec<_>>();
    for i in 0..40 {
        let id = EventId::parse(format!("$thread-lag-{i}")).unwrap();
        append(
            &client,
            &room,
            factory
                .text_msg(format!("reply {i}"))
                .event_id(&id)
                .in_thread(&root, &root)
                .into_event(),
        )
        .await;
        expected.push(id);
    }
    assert!(matches!(
        witness.try_recv(),
        Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_))
    ));
    let task = tokio::spawn(thread_updates_task(subscriber, cache, controller.clone()));
    wait_for_event(&controller, expected.last().unwrap()).await;
    let fence = EventId::parse("$thread-after-reset").unwrap();
    append(
        &client,
        &room,
        factory
            .text_msg("after reset")
            .event_id(&fence)
            .in_thread(&root, &root)
            .into_event(),
    )
    .await;
    wait_for_event(&controller, &fence).await;
    task.abort();
    let _ = task.await;
    expected.push(fence);
    let actual = controller
        .items()
        .await
        .iter()
        .filter_map(|item| {
            item.as_event()
                .and_then(|event| event.event_id())
                .map(ToOwned::to_owned)
        })
        .collect::<Vec<_>>();
    assert_eq!(
        actual, expected,
        "thread reset replayed diffs included in its snapshot"
    );
}

#[async_test]
async fn test_bloat_focused_history_includes_later_cached_reactions() {
    use crate::timeline::{RoomExt, TimelineEventFocusThreadMode};
    use matrix_sdk::test_utils::mocks::RoomContextResponseTemplate;

    let server = MatrixMockServer::new().await;
    let client = server.client_builder().build().await;
    let room = server
        .sync_joined_room(&client, room_id!("!likes:bloat.test"))
        .await;
    client.event_cache().subscribe().unwrap();
    let (_cache, _owner) = room.event_cache().await.unwrap();
    let peer = user_id!("@peer:bloat.test");
    let own = client.user_id().unwrap();
    let f = EventFactory::new().room(room.room_id()).sender(peer);
    let id = EventId::parse("$older-message").unwrap();
    let target = f.text_msg("Older message").event_id(&id).into_event();
    let early = f.reaction(&id, "👍").into_event();
    let late = f.reaction(&id, "👍").sender(own).into_event();
    for event in [
        target.clone(),
        early.clone(),
        f.text_msg("Outside the context").into_event(),
        late,
        f.reaction(&id, "👍").sender(own).into_event(),
        f.reaction(&id, "❤️").sender(own).into_event(),
    ] {
        append(&client, &room, event).await;
    }
    server
        .mock_room_event_context()
        .match_event_id()
        .ok(RoomContextResponseTemplate::new(target).events_after(vec![early]))
        .mock_once()
        .mount()
        .await;
    let timeline = room
        .timeline_builder()
        .with_focus(TimelineFocus::Event {
            target: id.clone(),
            num_context_events: 2,
            thread_mode: TimelineEventFocusThreadMode::Automatic { hide_threaded_events: true },
        })
        .build()
        .await
        .unwrap();
    let items = timeline.items().await;
    let mut events = items.iter().filter_map(|item| item.as_event());
    let row = events.next().unwrap();
    assert_eq!(row.event_id(), Some(id.as_ref()));
    assert!(events.next().is_none(), "live rows leaked into the context");
    let likes = &row.content().reactions().unwrap()["👍"];
    assert_eq!(likes.len(), 2);
    assert!(likes.contains_key(own) && likes.contains_key(peer));

    // A single removal clears both copies of our like. The peer's like
    // and our other emoji stay selected for their respective senders.
    for event in [ruma::event_id!("$remove-one"), ruma::event_id!("$remove-two")] {
        server.mock_room_redact().ok(event).mock_once().mount().await;
    }
    assert!(!timeline.toggle_reaction(&row.identifier(), "👍").await.unwrap());
    let row = timeline.item_by_event_id(&id).await.unwrap();
    let likes = &row.content().reactions().unwrap()["👍"];
    assert_eq!(likes.len(), 1);
    assert!(likes.contains_key(peer));
    assert!(row.content().reactions().unwrap()["❤️"].contains_key(own));
}

#[async_test]
async fn test_bloat_room_lag_preserves_permalink() {
    let server = MatrixMockServer::new().await;
    let client = server.client_builder().build().await;
    let room = server
        .sync_joined_room(&client, room_id!("!audit-lag:bloat.test"))
        .await;
    client.event_cache().subscribe().unwrap();
    let (cache, _owner) = room.event_cache().await.unwrap();
    let f = EventFactory::new()
        .room(room.room_id())
        .sender(user_id!("@peer:bloat.test"));
    let anchor = EventId::parse("$permalink-anchor").unwrap();
    let target = f
        .text_msg("Selected permalink")
        .event_id(&anchor)
        .into_event();
    append(&client, &room, target.clone()).await;
    server
        .mock_room_event_context()
        .match_event_id()
        .ok(matrix_sdk::test_utils::mocks::RoomContextResponseTemplate::new(target.clone()))
        .mock_once()
        .mount()
        .await;
    let focus = TimelineFocus::Event {
        target: anchor.clone(),
        num_context_events: 0,
        thread_mode: crate::timeline::TimelineEventFocusThreadMode::Automatic {
            hide_threaded_events: false,
        },
    };
    let controller = TimelineController::new(
        room.clone(),
        &focus,
        client.event_cache(),
        None,
        None,
        false,
        TimelineSettings::default(),
    )
    .await
    .unwrap();
    controller
        .replace_with_initial_remote_events(vec![target], RemoteEventOrigin::Cache)
        .await;
    wait_for_event(&controller, &anchor).await;
    let (_, subscriber) = cache.subscribe().await.unwrap();
    let (_, mut witness) = cache.subscribe().await.unwrap();
    for i in 0..40 {
        let id = EventId::parse(format!("$unrelated-{i}")).unwrap();
        append(
            &client,
            &room,
            f.text_msg(format!("Other room message {i}"))
                .event_id(&id)
                .into_event(),
        )
        .await;
    }
    append(&client, &room, f.reaction(&anchor, "verified").into_event()).await;
    assert!(matches!(
        witness.try_recv(),
        Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_))
    ));
    let task = tokio::spawn(room_event_cache_updates_task(
        cache,
        controller.clone(),
        subscriber,
        focus,
    ));
    // Both consumers must process the lagged snapshot and project the reaction.
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if controller
                .items()
                .await
                .iter()
                .filter_map(|i| i.as_event())
                .any(|e| {
                    e.event_id() == Some(&anchor)
                        && e.content().reactions().is_some_and(|r| !r.is_empty())
                })
            {
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("The focused consumer did not project the new reaction");
    let unread_count = controller
        .items()
        .await
        .iter()
        .filter_map(|i| i.as_event())
        .filter(|e| {
            e.event_id()
                .is_some_and(|id| id.as_str().starts_with("$unrelated-"))
        })
        .count();
    task.abort();
    let _ = task.await;
    assert_eq!(unread_count, 0);
}

#[async_test]
async fn test_bloat_cache_resubscription_retries_transient_errors() {
    use std::cell::Cell;
    let attempts = Cell::new(0);
    let value = retry_subscription(|| {
        let attempt = attempts.get() + 1;
        attempts.set(attempt);
        std::future::ready(if attempt == 3 {
            Ok("fresh snapshot")
        } else {
            Err("temporarily closed")
        })
    })
    .await;
    assert_eq!(attempts.get(), 3);
    assert_eq!(value, "fresh snapshot");
}

async fn root_poll_closed(controller: &TimelineController, root: &EventId) -> Option<bool> {
    controller.items().await.iter().find_map(|item| {
        let event = item.as_event()?;
        if event.event_id() != Some(root) {
            return None;
        }
        Some(event.content().as_poll()?.results().end_time.is_some())
    })
}

// F016: a poll that is a thread root must close in an open thread timeline.
// That timeline receives live events only through the thread cache, and the
// poll end relates to the root, which has no thread relation of its own.
#[async_test]
async fn test_bloat_thread_root_poll_end_reaches_thread_timeline() {
    use matrix_sdk_base::linked_chunk::{ChunkIdentifier, LinkedChunkId, Position, Update};

    let server = MatrixMockServer::new().await;
    let client = server
        .client_builder()
        .on_builder(|builder| {
            builder.with_threading_support(matrix_sdk_base::ThreadingSupport::Enabled {
                with_subscriptions: true,
            })
        })
        .build()
        .await;
    let room = server
        .sync_joined_room(&client, room_id!("!thread-poll:bloat.test"))
        .await;
    client.event_cache().subscribe().unwrap();
    let factory = EventFactory::new()
        .room(room.room_id())
        .sender(user_id!("@creator:bloat.test"));
    let root = EventId::parse("$poll-root").unwrap();
    let poll = factory
        .poll_start("Up or down?", "Up or down?", vec!["Up", "Down"])
        .event_id(&root)
        .into_event();
    let reply = factory
        .text_msg("reply")
        .event_id(&EventId::parse("$poll-reply").unwrap())
        .in_thread(&root, &root)
        .into_event();
    // The thread was loaded to its start, so the root belongs to the thread
    // timeline as well as to the room.
    client
        .event_cache_store()
        .lock()
        .await
        .unwrap()
        .as_clean()
        .unwrap()
        .handle_linked_chunk_updates(
            LinkedChunkId::Thread(room.room_id(), &root),
            vec![
                Update::NewItemsChunk {
                    previous: None,
                    new: ChunkIdentifier::new(0),
                    next: None,
                },
                Update::PushItems {
                    at: Position::new(ChunkIdentifier::new(0), 0),
                    items: vec![poll.clone(), reply],
                },
            ],
        )
        .await
        .unwrap();
    append(&client, &room, poll).await;
    let (cache, _owner) = client
        .event_cache()
        .thread(room.room_id(), &root)
        .await
        .unwrap();
    let controller = TimelineController::new(
        room.clone(),
        &TimelineFocus::Thread {
            root_event_id: root.clone(),
        },
        client.event_cache(),
        None,
        None,
        false,
        TimelineSettings::default(),
    )
    .await
    .unwrap();
    let (_, subscriber) = controller.init_with_thread_root(&cache).await.unwrap();
    assert_eq!(root_poll_closed(&controller, &root).await, Some(false));
    let task = tokio::spawn(thread_updates_task(subscriber, cache, controller.clone()));
    append(
        &client,
        &room,
        factory
            .poll_end("closed", &root)
            .event_id(&EventId::parse("$poll-end").unwrap())
            .into_event(),
    )
    .await;
    let closed = tokio::time::timeout(Duration::from_secs(5), async {
        while root_poll_closed(&controller, &root).await != Some(true) {
            tokio::task::yield_now().await;
        }
    })
    .await;
    task.abort();
    let _ = task.await;
    assert!(
        closed.is_ok(),
        "the poll end never reached the open thread timeline"
    );
}
