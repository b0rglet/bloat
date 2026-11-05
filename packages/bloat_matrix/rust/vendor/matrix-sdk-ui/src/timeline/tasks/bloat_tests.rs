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
