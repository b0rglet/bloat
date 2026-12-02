//! A small set of SDK-owned timelines keeps warm rooms ready without rebuilding
//! their decrypted items or discarding history already paginated by the reader.
use std::{collections::VecDeque, future::Future};

use tokio::{sync::watch, task::JoinHandle};
use tokio_util::sync::CancellationToken;

use super::types::{CoreError, CoreErrorKind};

const LIVE_CAPACITY: usize = 3;
/// The most live room timelines a session may keep ready.
pub(super) const MAX_LIVE_CAPACITY: usize = 64;
const CONTEXT_CAPACITY: usize = 1;

struct Entry<T> {
    room: String,
    event: Option<String>,
    timeline: CachedTimeline<T>,
}

enum CachedTimeline<T> {
    Ready(T),
    Loading {
        result: watch::Receiver<Option<Result<T, CoreError>>>,
        _worker: BuildWorker,
    },
}

struct BuildWorker(JoinHandle<()>);

impl Drop for BuildWorker {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(super) enum TimelineLoad<T> {
    Ready(T),
    Loading(watch::Receiver<Option<Result<T, CoreError>>>),
}

impl<T: Clone> TimelineLoad<T> {
    pub(super) async fn resolve(self) -> Result<T, CoreError> {
        let mut result = match self {
            Self::Ready(value) => return Ok(value),
            Self::Loading(result) => result,
        };
        loop {
            let value = result.borrow_and_update().clone();
            if let Some(value) = value {
                return value;
            }
            if result.changed().await.is_err() {
                return Err(CoreError::new(
                    CoreErrorKind::RoomUnavailable,
                    "The conversation load was cancelled. Open the room again.",
                    true,
                ));
            }
        }
    }
}

pub(super) struct TimelineCache<T> {
    entries: VecDeque<Entry<T>>,
    live_capacity: usize,
}

impl<T> Default for TimelineCache<T> {
    fn default() -> Self {
        Self {
            entries: VecDeque::new(),
            live_capacity: LIVE_CAPACITY,
        }
    }
}

impl<T: Clone> TimelineCache<T> {
    #[cfg(test)]
    pub(super) fn is_loading_live(&self, room: &str) -> bool {
        self.entries.iter().any(|entry| {
            entry.room == room
                && entry.event.is_none()
                && matches!(&entry.timeline, CachedTimeline::Loading { result, .. } if result.borrow().is_none())
        })
    }

    #[cfg(test)]
    pub(super) fn live_capacity(&self) -> usize {
        self.live_capacity
    }

    #[cfg(test)]
    pub(super) fn with_live_capacity(live_capacity: usize) -> Self {
        assert!(live_capacity > 0);
        Self {
            live_capacity,
            ..Self::default()
        }
    }

    /// Keeps up to `live_capacity` live room timelines, releasing the least
    /// recently used ones beyond it.
    pub(super) fn set_live_capacity(&mut self, live_capacity: usize) {
        self.live_capacity = live_capacity.clamp(1, MAX_LIVE_CAPACITY);
        self.trim(false);
    }

    pub(super) fn get(&mut self, room: &str, event: Option<&str>) -> Option<T> {
        let index = self
            .entries
            .iter()
            .position(|entry| entry.room == room && entry.event.as_deref() == event)?;
        let timeline = match &self.entries[index].timeline {
            CachedTimeline::Ready(value) => value.clone(),
            CachedTimeline::Loading { result, .. } => {
                result.borrow().as_ref()?.as_ref().ok()?.clone()
            }
        };
        let entry = self.entries.remove(index)?;
        self.entries.push_back(entry);
        Some(timeline)
    }

    pub(super) fn insert(&mut self, room: &str, event: Option<&str>, timeline: T) {
        self.entries
            .retain(|entry| entry.room != room || entry.event.as_deref() != event);
        self.entries.push_back(Entry {
            room: room.to_owned(),
            event: event.map(str::to_owned),
            timeline: CachedTimeline::Ready(timeline),
        });
        self.trim(event.is_some());
    }

    fn trim(&mut self, context: bool) {
        let capacity = if context {
            CONTEXT_CAPACITY
        } else {
            self.live_capacity
        };
        while self
            .entries
            .iter()
            .filter(|entry| entry.event.is_some() == context)
            .count()
            > capacity
        {
            let index = self
                .entries
                .iter()
                .position(|entry| entry.event.is_some() == context)
                .unwrap();
            self.entries.remove(index);
        }
    }
}

impl<T: Clone + Send + Sync + 'static> TimelineCache<T> {
    /// Pending and completed live timelines share one recency budget. The cache
    /// owns each worker; cancelling a caller only drops its result receiver.
    pub(super) fn load(
        &mut self,
        room: &str,
        stop: CancellationToken,
        build: impl Future<Output = Result<T, CoreError>> + Send + 'static,
    ) -> TimelineLoad<T> {
        if let Some(index) = self
            .entries
            .iter()
            .position(|entry| entry.room == room && entry.event.is_none())
        {
            let entry = self.entries.remove(index).unwrap();
            let loaded = match &entry.timeline {
                CachedTimeline::Ready(value) => Some(TimelineLoad::Ready(value.clone())),
                CachedTimeline::Loading { result, .. } => match result.borrow().as_ref() {
                    Some(Ok(value)) => Some(TimelineLoad::Ready(value.clone())),
                    Some(Err(_)) => None,
                    None if result.has_changed().is_ok() => {
                        Some(TimelineLoad::Loading(result.clone()))
                    }
                    None => None,
                },
            };
            if let Some(loaded) = loaded {
                self.entries.push_back(entry);
                return loaded;
            }
            // A failed or unexpectedly closed worker must not poison retries.
        }
        let (publish, result) = watch::channel(None);
        let worker = tokio::spawn(async move {
            let value = tokio::select! {
                biased;
                _ = stop.cancelled() => Err(CoreError::new(
                    CoreErrorKind::Closed, "This session has been closed.", false,
                )),
                value = build => value,
            };
            // Publishing cannot promote or reinsert an evicted room.
            publish.send_replace(Some(value));
        });
        self.entries.push_back(Entry {
            room: room.to_owned(),
            event: None,
            timeline: CachedTimeline::Loading {
                result: result.clone(),
                _worker: BuildWorker(worker),
            },
        });
        self.trim(false);
        TimelineLoad::Loading(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::Arc, time::Duration};

    use tokio::sync::oneshot;

    struct Dropped(Option<oneshot::Sender<()>>);

    impl Drop for Dropped {
        fn drop(&mut self) {
            let _ = self.0.take().unwrap().send(());
        }
    }

    fn held<T: Send + 'static>(
        value: T,
    ) -> (
        impl Future<Output = Result<T, CoreError>> + Send,
        oneshot::Sender<()>,
        oneshot::Receiver<()>,
    ) {
        let (release, wait) = oneshot::channel();
        let (dropped, observe_drop) = oneshot::channel();
        let guard = Dropped(Some(dropped));
        (
            async move {
                let _guard = guard;
                wait.await.unwrap();
                Ok(value)
            },
            release,
            observe_drop,
        )
    }

    async fn dropped(observe: oneshot::Receiver<()>) {
        tokio::time::timeout(Duration::from_secs(2), observe)
            .await
            .expect("cache worker did not stop")
            .unwrap();
    }

    #[test]
    fn live_capacity_can_grow_and_shrinking_releases_the_oldest_rooms() {
        let mut cache = TimelineCache::default();
        cache.set_live_capacity(5);
        let rooms: Vec<_> = (0..5).map(|_| Arc::new(())).collect();
        for (index, room) in rooms.iter().enumerate() {
            cache.insert(&format!("room{index}"), None, room.clone());
        }
        cache.insert("context", Some("$event"), Arc::new(()));
        for index in 0..5 {
            assert!(cache.get(&format!("room{index}"), None).is_some());
        }
        // Shrinking releases the least recently used rooms at once, not one
        // per later insert, and never an event context.
        cache.set_live_capacity(2);
        assert_eq!(Arc::strong_count(&rooms[0]), 1);
        assert_eq!(Arc::strong_count(&rooms[2]), 1);
        assert!(cache.get("room2", None).is_none());
        assert!(cache.get("room3", None).is_some());
        assert!(cache.get("room4", None).is_some());
        assert!(cache.get("context", Some("$event")).is_some());
        // The bounds are kept.
        cache.set_live_capacity(0);
        assert!(cache.get("room3", None).is_none());
        assert!(cache.get("room4", None).is_some());
        cache.set_live_capacity(usize::MAX);
        assert_eq!(cache.live_capacity, MAX_LIVE_CAPACITY);
    }

    #[test]
    fn least_recently_used_live_room_is_released_and_hits_refresh_recency() {
        let mut cache = TimelineCache::default();
        let first = Arc::new(());
        let second = Arc::new(());
        cache.insert("first", None, first.clone());
        cache.insert("second", None, second.clone());
        cache.insert("third", None, Arc::new(()));
        assert!(Arc::ptr_eq(&cache.get("first", None).unwrap(), &first));
        cache.insert("fourth", None, Arc::new(()));
        assert_eq!(Arc::strong_count(&second), 1);
        assert!(cache.get("second", None).is_none());
        assert!(cache.get("first", None).is_some());
        assert_eq!(cache.entries.len(), 3);
    }

    #[test]
    fn context_is_distinct_from_live_and_cannot_evict_a_live_room() {
        let mut cache = TimelineCache::default();
        for room in ["first", "second", "third"] {
            cache.insert(room, None, 1);
        }
        cache.insert("first", Some("event"), 2);
        assert_eq!(cache.get("first", None), Some(1));
        assert_eq!(cache.get("first", Some("event")), Some(2));
        cache.insert("second", Some("another-event"), 3);
        assert_eq!(cache.get("first", Some("event")), None);
        for room in ["first", "second", "third"] {
            assert_eq!(cache.get(room, None), Some(1));
        }
        assert_eq!(cache.entries.len(), 4);
    }

    #[test]
    fn replacing_a_duplicate_and_dropping_the_cache_release_owners() {
        let old = Arc::new(());
        let current = Arc::new(());
        let mut cache = TimelineCache::default();
        cache.insert("room", None, old.clone());
        cache.insert("room", None, current.clone());
        assert_eq!(Arc::strong_count(&old), 1);
        assert_eq!(cache.entries.len(), 1);
        drop(cache);
        assert_eq!(Arc::strong_count(&current), 1);
    }

    #[tokio::test]
    async fn cancelling_a_waiter_keeps_one_build_for_the_returning_room() {
        let mut cache = TimelineCache::with_live_capacity(2);
        let value = Arc::new(());
        let (build, release, observe_drop) = held(value.clone());
        let first = cache.load("room", CancellationToken::new(), build);
        drop(first);
        let returning = cache.load("room", CancellationToken::new(), async {
            panic!("the same room was built twice")
        });
        release.send(()).unwrap();
        assert!(Arc::ptr_eq(&returning.resolve().await.unwrap(), &value));
        dropped(observe_drop).await;
        assert!(Arc::ptr_eq(&cache.get("room", None).unwrap(), &value));
    }

    #[tokio::test]
    async fn loading_and_ready_rooms_share_the_budget_and_eviction_stops_a_held_build() {
        let mut cache = TimelineCache::with_live_capacity(2);
        cache.insert("ready", None, 1);
        let (build, release, observe_drop) = held(2);
        let evicted = cache.load("held", CancellationToken::new(), build);
        let third = cache.load("third", CancellationToken::new(), async { Ok(3) });
        assert!(cache.get("ready", None).is_none());
        assert_eq!(third.resolve().await.unwrap(), 3);
        let fourth = cache.load("fourth", CancellationToken::new(), async { Ok(4) });
        dropped(observe_drop).await;
        assert!(release.send(()).is_err());
        assert_eq!(
            evicted.resolve().await.unwrap_err().kind,
            CoreErrorKind::RoomUnavailable
        );
        assert_eq!(fourth.resolve().await.unwrap(), 4);
        assert!(cache.get("held", None).is_none());
        assert_eq!(cache.get("third", None), Some(3));
        assert_eq!(cache.entries.len(), 2);
    }

    #[tokio::test]
    async fn completion_order_cannot_promote_an_older_room() {
        let mut cache = TimelineCache::with_live_capacity(2);
        let (first_build, first_release, _) = held(1);
        let first = cache.load("first", CancellationToken::new(), first_build);
        let (second_build, second_release, _) = held(2);
        let second = cache.load("second", CancellationToken::new(), second_build);
        second_release.send(()).unwrap();
        assert_eq!(second.resolve().await.unwrap(), 2);
        first_release.send(()).unwrap();
        assert_eq!(first.resolve().await.unwrap(), 1);
        cache.insert("third", None, 3);
        assert!(cache.get("first", None).is_none());
        assert_eq!(cache.get("second", None), Some(2));
    }

    #[tokio::test]
    async fn a_failed_load_can_be_retried() {
        let mut cache = TimelineCache::default();
        let failed = cache.load("room", CancellationToken::new(), async {
            Err(CoreError::new(
                CoreErrorKind::Network,
                "Fixture failure",
                true,
            ))
        });
        assert_eq!(
            failed.resolve().await.unwrap_err().kind,
            CoreErrorKind::Network
        );
        let retried = cache.load("room", CancellationToken::new(), async { Ok(7) });
        assert_eq!(retried.resolve().await.unwrap(), 7);
        assert_eq!(cache.get("room", None), Some(7));
    }

    #[tokio::test]
    async fn session_stop_or_cache_drop_stops_pending_work_with_a_waiter_alive() {
        for stop_session in [false, true] {
            let mut cache = TimelineCache::default();
            let stop = CancellationToken::new();
            let (build, release, observe_drop) = held(1);
            let waiting = cache.load("room", stop.clone(), build);
            if stop_session {
                stop.cancel();
            } else {
                drop(cache);
            }
            dropped(observe_drop).await;
            assert!(release.send(()).is_err());
            assert_eq!(
                waiting.resolve().await.unwrap_err().kind,
                if stop_session {
                    CoreErrorKind::Closed
                } else {
                    CoreErrorKind::RoomUnavailable
                },
            );
        }
    }
}
