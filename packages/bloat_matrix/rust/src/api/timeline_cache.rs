//! A small set of SDK-owned timelines keeps warm rooms ready without rebuilding
//! their decrypted items or discarding history already paginated by the reader.
use std::collections::VecDeque;

const LIVE_CAPACITY: usize = 3;
const CONTEXT_CAPACITY: usize = 1;

struct Entry<T> {
    room: String,
    event: Option<String>,
    timeline: T,
}

pub(super) struct TimelineCache<T> {
    entries: VecDeque<Entry<T>>,
}

impl<T> Default for TimelineCache<T> {
    fn default() -> Self {
        Self {
            entries: VecDeque::new(),
        }
    }
}

impl<T: Clone> TimelineCache<T> {
    pub(super) fn get(&mut self, room: &str, event: Option<&str>) -> Option<T> {
        let index = self
            .entries
            .iter()
            .position(|entry| entry.room == room && entry.event.as_deref() == event)?;
        let entry = self.entries.remove(index)?;
        let timeline = entry.timeline.clone();
        self.entries.push_back(entry);
        Some(timeline)
    }

    pub(super) fn insert(&mut self, room: &str, event: Option<&str>, timeline: T) {
        self.entries
            .retain(|entry| entry.room != room || entry.event.as_deref() != event);
        self.entries.push_back(Entry {
            room: room.to_owned(),
            event: event.map(str::to_owned),
            timeline,
        });
        let context = event.is_some();
        let capacity = if context {
            CONTEXT_CAPACITY
        } else {
            LIVE_CAPACITY
        };
        if self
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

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
}
