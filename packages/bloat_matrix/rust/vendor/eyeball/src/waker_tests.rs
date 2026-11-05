// Bloat regression coverage for this crate.
// SPDX-License-Identifier: MPL-2.0

use crate::{Observable, Subscriber};
use futures_core::Stream;
use std::{
    pin::Pin,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    task::{Context, Poll, Wake, Waker},
};

struct Task(AtomicUsize);
impl Wake for Task {
    fn wake(self: Arc<Self>) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
}
fn pending(subscriber: &mut Subscriber<u8>, waker: &Waker) {
    for _ in 0..10 {
        match Pin::new(&mut *subscriber).poll_next(&mut Context::from_waker(waker)) {
            Poll::Pending => return,
            Poll::Ready(Some(_)) => {}
            Poll::Ready(None) => panic!("An open observable must not close"),
        }
    }
    panic!("Expected an idle observer");
}

#[test]
fn dropping_idle_subscriber_releases_its_polling_task() {
    let observable = Observable::new(0u8);
    let task = Arc::new(Task(AtomicUsize::new(0)));
    let weak = Arc::downgrade(&task);
    let waker = Waker::from(task.clone());
    let mut subscriber = Observable::subscribe(&observable);
    pending(&mut subscriber, &waker);
    drop(subscriber);
    drop(waker);
    drop(task);
    assert_eq!(
        weak.strong_count(),
        0,
        "An idle publisher must not retain a cancelled task."
    );
}

#[test]
fn repeated_pending_polls_register_one_waker() {
    let observable = Observable::new(0u8);
    let task = Arc::new(Task(AtomicUsize::new(0)));
    let waker = Waker::from(task.clone());
    let mut subscriber = Observable::subscribe(&observable);
    for _ in 0..256 {
        pending(&mut subscriber, &waker);
    }
    assert_eq!(
        Arc::strong_count(&task),
        3,
        "One subscriber needs only one task reference."
    );
}

#[test]
fn cloned_subscribers_have_independent_registration_lifetimes() {
    let observable = Observable::new(0u8);
    let task = Arc::new(Task(AtomicUsize::new(0)));
    let waker = Waker::from(task.clone());
    let mut first = Observable::subscribe(&observable);
    let mut second = first.clone();
    pending(&mut first, &waker);
    pending(&mut second, &waker);
    assert_eq!(Arc::strong_count(&task), 4);
    drop(first);
    assert_eq!(Arc::strong_count(&task), 3);
    drop(second);
    assert_eq!(Arc::strong_count(&task), 2);
}

#[test]
fn updates_wake_each_subscriber_once_and_allow_reregistration() {
    let mut observable = Observable::new(0u8);
    let task = Arc::new(Task(AtomicUsize::new(0)));
    let waker = Waker::from(task.clone());
    let mut first = Observable::subscribe(&observable);
    let mut second = first.clone();
    for value in 1..=3 {
        for _ in 0..10 {
            pending(&mut first, &waker);
            pending(&mut second, &waker);
        }
        Observable::set(&mut observable, value);
        assert_eq!(task.0.load(Ordering::Relaxed), usize::from(value) * 2);
        assert_eq!(Arc::strong_count(&task), 2);
    }
}

#[cfg(feature = "async-lock")]
#[tokio::test]
async fn async_subscribers_deduplicate_and_release_pending_task_references() {
    use crate::AsyncLock;
    let observable = Observable::<u8, AsyncLock>::new_async(0);
    let task = Arc::new(Task(AtomicUsize::new(0)));
    let weak = Arc::downgrade(&task);
    let waker = Waker::from(task.clone());
    let mut subscriber = Observable::subscribe_async(&observable);
    for _ in 0..256 {
        assert!(Pin::new(&mut subscriber)
            .poll_next(&mut Context::from_waker(&waker))
            .is_pending());
    }
    // Tokio's cooperative scheduler can temporarily retain one deferred wake.
    assert!(Arc::strong_count(&task) <= 4);
    drop(subscriber);
    drop(waker);
    drop(task);
    tokio::task::yield_now().await;
    assert_eq!(weak.strong_count(), 0);
}

#[tokio::test]
async fn closing_idle_sync_subscribers_finishes_and_releases_polling_tasks() {
    for _ in 0..64 {
        let observable = crate::SharedObservable::new(0u8);
        let mut subscriber = observable.subscribe();
        let lifetime = Arc::new(());
        let weak = Arc::downgrade(&lifetime);
        let (ready, pending) = tokio::sync::oneshot::channel();
        let task = tokio::spawn(async move {
            let _lifetime = lifetime;
            let mut ready = Some(ready);
            futures_util::future::poll_fn(|cx| {
                let result = Pin::new(&mut subscriber).poll_next(cx);
                if result.is_pending() {
                    if let Some(ready) = ready.take() {
                        let _ = ready.send(());
                    }
                }
                result
            })
            .await
        });
        pending.await.unwrap();
        drop(observable);
        assert_eq!(task.await.unwrap(), None);
        assert!(weak.upgrade().is_none());
    }
}

#[cfg(feature = "async-lock")]
#[tokio::test]
async fn closing_idle_async_subscribers_finishes_and_releases_polling_tasks() {
    for _ in 0..64 {
        let observable = crate::SharedObservable::<u8, crate::AsyncLock>::new_async(0);
        let mut subscriber = observable.subscribe().await;
        let lifetime = Arc::new(());
        let weak = Arc::downgrade(&lifetime);
        let (ready, pending) = tokio::sync::oneshot::channel();
        let task = tokio::spawn(async move {
            let _lifetime = lifetime;
            let mut ready = Some(ready);
            futures_util::future::poll_fn(|cx| {
                let result = Pin::new(&mut subscriber).poll_next(cx);
                if result.is_pending() {
                    if let Some(ready) = ready.take() {
                        let _ = ready.send(());
                    }
                }
                result
            })
            .await
        });
        pending.await.unwrap();
        drop(observable);
        assert_eq!(task.await.unwrap(), None);
        assert!(weak.upgrade().is_none());
    }
}
