// Modified for Bloat from eyeball 0.8.8.
// See the crate-root BLOAT-PATCH.md for the changes.
// SPDX-License-Identifier: MPL-2.0

use std::{
    hash::{Hash, Hasher},
    mem,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, RwLock, Weak,
    },
    task::Waker,
};

#[derive(Debug)]
pub struct ObservableState<T> {
    /// The inner value.
    value: T,

    /// The version of the value.
    ///
    /// Starts at 1 and is incremented by 1 each time the value is updated.
    /// When the observable is dropped, this is set to 0 to indicate no further
    /// updates will happen.
    version: AtomicU64,

    /// List of wakers.
    ///
    /// This is part of `ObservableState` and uses extra locking so that it is
    /// guaranteed that it's only updated by subscribers while the value is
    /// locked for reading. This way, it is guaranteed that between a subscriber
    /// reading the value and adding a waker because the value hasn't changed
    /// yet, no updates to the value could have happened.
    wakers: RwLock<Vec<Weak<SubscriberWaker>>>,
}

/// A subscriber owns its task reference; the publisher only keeps a weak slot.
#[derive(Debug, Default)]
pub(crate) struct SubscriberWaker(Mutex<Option<Waker>>);

impl<T> ObservableState<T> {
    pub(crate) fn new(value: T) -> Self {
        Self {
            value,
            version: AtomicU64::new(1),
            wakers: Default::default(),
        }
    }

    /// Get a reference to the inner value.
    pub(crate) fn get(&self) -> &T {
        &self.value
    }

    /// Get the current version of the inner value.
    pub(crate) fn version(&self) -> u64 {
        self.version.load(Ordering::Acquire)
    }

    pub(crate) fn add_waker(&self, slot: &Arc<SubscriberWaker>, waker: &Waker) {
        let (previous, closed_waker) = {
            // Publisher drop can close while subscribers hold read guards.
            // Serialize closure and registration using list -> slot lock order.
            let mut slots = self.wakers.write().unwrap();
            let mut registered = slot.0.lock().unwrap();
            let previous = if registered.as_ref().is_some_and(|old| old.will_wake(waker)) {
                None
            } else {
                registered.replace(waker.clone())
            };
            if self.version() == 0 {
                // The subscriber already read the open version and will return
                // Pending. Schedule another poll, without retaining its task.
                (previous, registered.take())
            } else {
                slots.retain(|slot| slot.strong_count() != 0);
                if !slots
                    .iter()
                    .any(|old| std::ptr::eq(old.as_ptr(), Arc::as_ptr(slot)))
                {
                    slots.push(Arc::downgrade(slot));
                }
                (previous, None)
            }
        };
        // Both callbacks and destruction can release tasks and subscribers.
        drop(previous);
        if let Some(waker) = closed_waker {
            waker.wake();
        }
    }

    pub(crate) fn set(&mut self, value: T) -> T {
        let result = mem::replace(&mut self.value, value);
        self.incr_version_and_wake();
        result
    }

    pub(crate) fn set_if_not_eq(&mut self, value: T) -> Option<T>
    where
        T: PartialEq,
    {
        if self.value != value {
            Some(self.set(value))
        } else {
            None
        }
    }

    pub(crate) fn set_if_hash_not_eq(&mut self, value: T) -> Option<T>
    where
        T: Hash,
    {
        if hash(&self.value) != hash(&value) {
            Some(self.set(value))
        } else {
            None
        }
    }

    pub(crate) fn update(&mut self, f: impl FnOnce(&mut T)) {
        f(&mut self.value);
        self.incr_version_and_wake();
    }

    pub(crate) fn update_if(&mut self, f: impl FnOnce(&mut T) -> bool) {
        if f(&mut self.value) {
            self.incr_version_and_wake();
        }
    }

    /// "Close" the state – indicate that no further updates will happen.
    pub(crate) fn close(&self) {
        let wakers = {
            let mut slots = self.wakers.write().unwrap();
            self.version.store(0, Ordering::Release);
            mem::take(&mut *slots)
        };
        // Wake callbacks must run after releasing the registration-list lock.
        wake(wakers);
    }

    fn incr_version_and_wake(&mut self) {
        self.version.fetch_add(1, Ordering::Release);
        wake(self.wakers.get_mut().unwrap().drain(..));
    }
}

fn hash<T: Hash>(value: &T) -> u64 {
    use std::collections::hash_map::DefaultHasher;

    let mut hasher = DefaultHasher::new();
    value.hash(&mut hasher);
    hasher.finish()
}

fn wake<I>(wakers: I)
where
    I: IntoIterator<Item = Weak<SubscriberWaker>>,
    I::IntoIter: ExactSizeIterator,
{
    let iter = wakers.into_iter();
    #[cfg(feature = "tracing")]
    {
        let num_wakers = iter.len();
        if num_wakers > 0 {
            tracing::debug!("Waking up {num_wakers} waiting subscribers");
        } else {
            tracing::debug!("No wakers");
        }
    }
    for slot in iter {
        if let Some(slot) = slot.upgrade() {
            let waker = slot.0.lock().unwrap().take();
            if let Some(waker) = waker {
                waker.wake();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{ObservableState, SubscriberWaker};
    use std::{
        sync::{
            atomic::{AtomicUsize, Ordering},
            Arc, Weak,
        },
        task::{Wake, Waker},
    };
    struct Task;
    impl Wake for Task {
        fn wake(self: Arc<Self>) {}
    }

    #[test]
    fn repeated_subscribe_drop_cycles_keep_weak_registration_metadata_bounded() {
        let state = ObservableState::new(0u8);
        let waker = Waker::from(Arc::new(Task));
        for _ in 0..10_000 {
            let slot = Arc::new(SubscriberWaker::default());
            state.add_waker(&slot, &waker);
            state.add_waker(&slot, &waker);
            assert_eq!(state.wakers.read().unwrap().len(), 1);
        }
    }

    struct ClosingTask {
        state: Weak<ObservableState<u8>>,
        slot: Weak<SubscriberWaker>,
        wakes: AtomicUsize,
    }

    impl Wake for ClosingTask {
        fn wake(self: Arc<Self>) {
            self.wake_by_ref();
        }

        fn wake_by_ref(self: &Arc<Self>) {
            // Real executors can poll or drop subscribers from a wake callback.
            // Detect lock reentrancy without allowing a failing test to hang.
            let state = self.state.upgrade().unwrap();
            assert!(
                state.wakers.try_write().is_ok(),
                "wake held registration list"
            );
            let slot = self.slot.upgrade().unwrap();
            assert!(slot.0.try_lock().is_ok(), "wake held subscriber slot");
            self.wakes.fetch_add(1, Ordering::SeqCst);
        }
    }

    fn closing_task(
        state: &Arc<ObservableState<u8>>,
        slot: &Arc<SubscriberWaker>,
    ) -> Arc<ClosingTask> {
        Arc::new(ClosingTask {
            state: Arc::downgrade(state),
            slot: Arc::downgrade(slot),
            wakes: AtomicUsize::new(0),
        })
    }

    #[test]
    fn close_between_version_read_and_registration_wakes_and_releases_task() {
        let state = Arc::new(ObservableState::new(0u8));
        let slot = Arc::new(SubscriberWaker::default());
        let task = closing_task(&state, &slot);
        let weak_task = Arc::downgrade(&task);
        let waker = Waker::from(task.clone());

        // The subscriber has read the current version and will return Pending.
        // Publisher drop can close concurrently because both hold read guards.
        assert_eq!(state.version(), 1);
        state.close();
        state.add_waker(&slot, &waker);

        assert_eq!(task.wakes.load(Ordering::SeqCst), 1);
        assert!(slot.0.lock().unwrap().is_none());
        assert!(state.wakers.read().unwrap().is_empty());
        drop(waker);
        drop(task);
        assert!(
            weak_task.upgrade().is_none(),
            "closed registration retained the task"
        );
    }

    #[test]
    fn close_wakes_after_unlocking_registration_list() {
        let state = Arc::new(ObservableState::new(0u8));
        let slot = Arc::new(SubscriberWaker::default());
        let task = closing_task(&state, &slot);
        let waker = Waker::from(task.clone());
        state.add_waker(&slot, &waker);

        state.close();

        assert_eq!(task.wakes.load(Ordering::SeqCst), 1);
        assert!(slot.0.lock().unwrap().is_none());
        assert!(state.wakers.read().unwrap().is_empty());
    }
}
