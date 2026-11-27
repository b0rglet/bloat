// Bloat: local event context retains real cached and network boundaries.
// SPDX-License-Identifier: Apache-2.0

use super::*;
use matrix_sdk_sqlite::local_context::{ContextBoundary, LocalContextPage};

pub(super) struct LocalBoundaries {
    before: ContextBoundary,
    after: ContextBoundary,
}

// These gaps describe UI availability only. paginate_local intercepts them;
// only real SDK server tokens from ContextBoundary::Gap reach the network.
fn gap(boundary: &ContextBoundary) -> Option<String> {
    (!matches!(boundary, ContextBoundary::End)).then(|| "bloat-local-context".to_owned())
}

impl EventFocusedCacheState {
    pub(super) async fn start_from_local(
        &mut self,
        room: &Room,
    ) -> Result<Option<StartFromResult>> {
        let client = room.client();
        let Some(store) = client.inner.local_search_store.as_ref() else {
            return Ok(None);
        };
        let Some(mut context) = store
            .local_event_context(
                room.room_id(),
                &self.focused_event_id,
                self.initial_num_context_events,
                matches!(self.thread_mode, EventFocusThreadMode::ForceThread),
            )
            .await
            .map_err(|error| EventCacheError::Storage(error.into()))?
        else {
            return Ok(None);
        };
        let thread_root = extract_thread_root(context.target.raw()).or_else(|| {
            matches!(self.thread_mode, EventFocusThreadMode::ForceThread)
                .then(|| self.focused_event_id.clone())
        });
        self.pagination_mode = if let Some(root) = thread_root {
            if context
                .events
                .iter()
                .any(|event| event.event_id() == Some(&root))
            {
                context.before = ContextBoundary::End;
            }
            EventFocusedPaginationMode::Thread { thread_root: root }
        } else {
            EventFocusedPaginationMode::Room {
                hide_thread_events: true,
            }
        };
        let result = StartFromResult {
            has_prev: !matches!(context.before, ContextBoundary::End),
            has_next: !matches!(context.after, ContextBoundary::End),
            events: context.events.clone(),
        };
        let events = self.filter_local_events(room, context.events);
        self.add_initial_events_with_gaps(events, gap(&context.before), gap(&context.after));
        self.local_context = Some(LocalBoundaries {
            before: context.before,
            after: context.after,
        });
        self.propagate_changes();
        Ok(Some(result))
    }

    fn filter_local_events(&self, room: &Room, events: Vec<Event>) -> Vec<Event> {
        let ignored = room.client().subscribe_to_ignore_user_list_changes().get();
        events
            .into_iter()
            .filter(|event| {
                !event
                    .sender()
                    .is_some_and(|sender| ignored.iter().any(|ignored| ignored == sender.as_str()))
            })
            .filter(|event| match &self.pagination_mode {
                EventFocusedPaginationMode::Room { hide_thread_events } => {
                    !hide_thread_events || extract_thread_root(event.raw()).is_none()
                }
                EventFocusedPaginationMode::Thread { thread_root } => {
                    event.event_id() == Some(thread_root)
                        || extract_thread_root(event.raw()).as_ref() == Some(thread_root)
                }
            })
            .collect()
    }

    pub(super) async fn paginate_local(
        &mut self,
        limit: u16,
        forward: bool,
    ) -> Result<PaginationResult> {
        let room = self.room.get().ok_or(EventCacheError::ClientDropped)?;
        let local = self
            .local_context
            .as_ref()
            .expect("local pagination is selected");
        let boundary = if forward { &local.after } else { &local.before }.clone();
        let mut page = fetch_local_page(&room, boundary, limit, forward, &self.pagination_mode).await?;
        let events = self.filter_local_events(&room, page.events);
        if !forward
            && let EventFocusedPaginationMode::Thread { thread_root } = &self.pagination_mode
            && events
                .iter()
                .any(|event| event.event_id() == Some(thread_root))
        {
            page.next = ContextBoundary::End;
        }
        let new_gap = gap(&page.next).map(|token| Gap { token });
        let local = self
            .local_context
            .as_mut()
            .expect("local pagination is selected");
        let hit_end_of_timeline = matches!(page.next, ContextBoundary::End);
        if forward {
            local.after = page.next;
            let old_gap = self.last_chunk_as_gap().map(|(id, _)| id);
            self.chunk
                .push_forwards_pagination_events(old_gap, new_gap, &events);
        } else {
            local.before = page.next;
            let old_gap = self.first_chunk_as_gap().map(|(id, _)| id);
            self.chunk
                .push_backwards_pagination_events(old_gap, new_gap, &events);
        }
        self.propagate_changes();
        self.notify_subscribers(EventsOrigin::Pagination);
        Ok(PaginationResult {
            events,
            hit_end_of_timeline,
        })
    }
}

// Display already fetched events even when the optional offline copy cannot
// be written. Network and pagination errors still leave the gap retryable.
pub(super) async fn retain_network_events(room: &Room, events: &[Event]) {
    if let Some(store) = room.client().inner.local_search_store.as_ref()
        && store.retain_focused_events(room.room_id(), events).await.is_err()
    {
        tracing::warn!("Could not retain fetched event context");
    }
}

async fn fetch_local_page(
    room: &Room,
    mut boundary: ContextBoundary,
    limit: u16,
    forward: bool,
    mode: &EventFocusedPaginationMode,
) -> Result<LocalContextPage> {
    loop {
        match boundary {
            ContextBoundary::End => {
                return Ok(LocalContextPage {
                    events: Vec::new(),
                    next: ContextBoundary::End,
                });
            }
            ContextBoundary::Cached { timeline, anchor } => {
                let client = room.client();
                let Some(store) = client.inner.local_search_store.as_ref() else {
                    boundary = ContextBoundary::Unknown { anchor };
                    continue;
                };
                let page = store
                    .local_context_page(timeline, anchor, forward, limit.max(1))
                    .await
                    .map_err(|error| EventCacheError::Storage(error.into()))?;
                if page.events.is_empty() && matches!(page.next, ContextBoundary::Unknown { .. }) {
                    boundary = page.next;
                    continue;
                }
                return Ok(page);
            }
            ContextBoundary::Unknown { anchor } => {
                // Missing topology and the local live tail are unknown, not
                // exhausted. /context establishes a valid directional token.
                let paginator = Paginator::new(room.clone());
                paginator.start_from(&anchor, UInt::from(0u8)).await?;
                let tokens = paginator.tokens();
                let token = if forward {
                    tokens.next
                } else {
                    tokens.previous
                }
                .into_token();
                boundary = token.map_or(ContextBoundary::End, |token| ContextBoundary::Gap {
                    timeline: match mode {
                        EventFocusedPaginationMode::Room { .. } => OwnedLinkedChunkId::Room(room.room_id().to_owned()),
                        EventFocusedPaginationMode::Thread { thread_root } => OwnedLinkedChunkId::Thread(room.room_id().to_owned(), thread_root.clone()),
                    },
                    token,
                });
            }
            ContextBoundary::Gap { timeline, token } => {
                let (mut events, next) = match (&timeline, forward) {
                    (OwnedLinkedChunkId::Thread(_, root), true) => {
                        EventFocusedCacheState::fetch_thread_forwards(
                            room,
                            limit.max(1),
                            &token,
                            root.clone(),
                        )
                        .await?
                    }
                    (OwnedLinkedChunkId::Thread(_, root), false) => {
                        EventFocusedCacheState::fetch_thread_backwards(
                            room,
                            limit.max(1),
                            &token,
                            root.clone(),
                        )
                        .await?
                    }
                    (_, true) => {
                        EventFocusedCacheState::fetch_room_forwards(room, limit.max(1), &token)
                            .await?
                    }
                    (_, false) => {
                        EventFocusedCacheState::fetch_room_backwards(room, limit.max(1), &token)
                            .await?
                    }
                };
                retain_network_events(room, &events).await;
                if !forward {
                    events.reverse();
                }
                return Ok(LocalContextPage {
                    events,
                    next: next.map_or(ContextBoundary::End, |token| ContextBoundary::Gap {
                        timeline,
                        token,
                    }),
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        RoomState,
        client::WeakClient,
        test_utils::{set_client_session, test_client_builder_with_server},
    };
    use matrix_sdk_base::{
        event_cache::store::EventCacheStore as _,
        linked_chunk::{ChunkIdentifier, LinkedChunkId, Position, Update},
    };
    use matrix_sdk_test::{SyncResponseBuilder, event_factory::EventFactory};
    use ruma::{event_id, room_id, user_id};

    #[tokio::test]
    async fn cached_context_opens_and_pages_without_network_and_keeps_unknown_tail_retryable() {
        let (builder, server) = test_client_builder_with_server().await;
        let directory = tempfile::tempdir().unwrap();
        let client = builder
            .sqlite_store(directory.path(), Some("synthetic-offline-context-key"))
            .build()
            .await
            .unwrap();
        set_client_session(&client).await;
        let room_id = room_id!("!history:test");
        client
            .base_client()
            .get_or_create_room(room_id, RoomState::Joined);
        let store = client.inner.local_search_store.as_ref().unwrap();
        let factory = EventFactory::new()
            .room(room_id)
            .sender(user_id!("@peer:test"));
        let events = (0..250)
            .map(|i| {
                factory
                    .text_msg(format!("Message {i}"))
                    .event_id(&OwnedEventId::try_from(format!("$event-{i:04}")).unwrap())
                    .into_event()
            })
            .collect();
        store
            .handle_linked_chunk_updates(
                LinkedChunkId::Room(room_id),
                vec![
                    Update::NewItemsChunk {
                        previous: None,
                        new: ChunkIdentifier::new(0),
                        next: None,
                    },
                    Update::PushItems {
                        at: Position::new(ChunkIdentifier::new(0), 0),
                        items: events,
                    },
                ],
            )
            .await
            .unwrap();
        let mut state = EventFocusedCacheState {
            room: WeakRoom::new(WeakClient::from_client(&client), room_id.to_owned()),
            focused_event_id: event_id!("$event-0100").to_owned(),
            pagination_mode: EventFocusedPaginationMode::Room {
                hide_thread_events: true,
            },
            chunk: EventLinkedChunk::new(),
            initial_num_context_events: 0,
            thread_mode: EventFocusThreadMode::Automatic,
            update_sender: Sender::new(32),
            linked_chunk_update_sender: Sender::new(32),
            local_context: None,
        };
        let start = state
            .start_from(5, EventFocusThreadMode::Automatic)
            .await
            .unwrap();
        assert_eq!(start.events.len(), 11);
        assert!(start.has_prev && start.has_next);
        assert_eq!(state.paginate_backwards(50).await.unwrap().events.len(), 50);
        let oldest = state.paginate_backwards(50).await.unwrap();
        assert_eq!(oldest.events.len(), 45);
        assert!(oldest.hit_end_of_timeline);
        for expected in [50, 50, 44] {
            let page = state.paginate_forwards(50).await.unwrap();
            assert_eq!(page.events.len(), expected);
            assert!(!page.hit_end_of_timeline);
        }
        assert!(
            !server
                .received_requests()
                .await
                .unwrap()
                .iter()
                .any(|request| request.url.path().contains("/context/"))
        );
        assert_eq!(state.chunk.events().count(), 250);
        // The cache cannot prove that no newer server events exist. Offline
        // failure retains its messages and its forward continuation.
        assert!(state.paginate_forwards(50).await.is_err());
        assert_eq!(state.chunk.events().count(), 250);
        assert!(state.last_chunk_as_gap().is_some());
        let response = SyncResponseBuilder::new()
            .add_global_account_data(
                EventFactory::new().ignored_user_list([user_id!("@peer:test").to_owned()]),
            )
            .build_sync_response();
        client
            .base_client()
            .receive_sync_response(response)
            .await
            .unwrap();
        state
            .start_from(5, EventFocusThreadMode::Automatic)
            .await
            .unwrap();
        assert_eq!(
            state.chunk.events().count(),
            0,
            "retained events obey the current ignore list"
        );
    }
    #[tokio::test]
    async fn network_context_remains_available_when_local_store_is_closed() {
        use wiremock::{
            Mock, ResponseTemplate,
            matchers::{method, path_regex},
        };
        let (builder, server) = test_client_builder_with_server().await;
        let directory = tempfile::tempdir().unwrap();
        let client = builder
            .sqlite_store(directory.path(), Some("context-fallback"))
            .build()
            .await
            .unwrap();
        set_client_session(&client).await;
        let room_id = room_id!("!context:test");
        client
            .base_client()
            .get_or_create_room(room_id, RoomState::Joined);
        let target = event_id!("$selected");
        let factory = EventFactory::new()
            .room(room_id)
            .sender(user_id!("@peer:test"));
        let event = factory.text_msg("Selected").event_id(target).into_event();
        let neighbor = factory
            .text_msg("Neighbor")
            .event_id(event_id!("$neighbor"))
            .into_event();
        Mock::given(method("GET")).and(path_regex("/context/")).respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({
                "event": event.raw(), "events_after": [neighbor.raw()], "events_before": [], "state": [], "end": "continue",
            }))
        ).expect(1).mount(&server).await;
        let next = factory.text_msg("Next page").event_id(event_id!("$next")).into_event();
        Mock::given(method("GET")).and(path_regex("/messages$")).respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({
                "start": "continue", "chunk": [next.raw()],
            }))
        ).expect(1).mount(&server).await;
        client
            .inner
            .local_search_store
            .as_ref()
            .unwrap()
            .close()
            .await
            .unwrap();
        let mut state = EventFocusedCacheState {
            room: WeakRoom::new(WeakClient::from_client(&client), room_id.to_owned()),
            focused_event_id: target.to_owned(),
            pagination_mode: EventFocusedPaginationMode::Room {
                hide_thread_events: true,
            },
            chunk: EventLinkedChunk::new(),
            initial_num_context_events: 5,
            thread_mode: EventFocusThreadMode::Automatic,
            update_sender: Sender::new(32),
            linked_chunk_update_sender: Sender::new(32),
            local_context: None,
        };
        let start = state
            .start_from(5, EventFocusThreadMode::Automatic)
            .await
            .unwrap();
        assert_eq!(
            start
                .events
                .iter()
                .filter_map(|e| e.event_id())
                .collect::<Vec<_>>(),
            [target, event_id!("$neighbor")]
        );
        let page = state.paginate_forwards(5).await.unwrap();
        assert_eq!(page.events.len(), 1);
        assert_eq!(page.events[0].event_id(), Some(event_id!("$next")));
        assert!(page.hit_end_of_timeline);
    }
}
