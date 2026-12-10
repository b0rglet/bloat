//! Room calls from a signed-in session: who is in a room's call, and joining
//! it.

use std::{
    collections::HashSet,
    sync::{Arc, Mutex, Weak},
    time::Duration,
};

use matrix_sdk::ruma::{events::AnySyncStateEvent, serde::Raw};
use tokio::sync::Notify;

use super::{CallAudio, CallIntent, CallSession, CallVideo, MEMBER_POLL, membership, now_ms};
use crate::{
    api::{
        ChatSession,
        types::{CoreError, CoreErrorKind},
    },
    ffi::StreamSink,
};

/// How long closing or signing out waits for each call to leave.
const LEAVE_ON_CLOSE: Duration = Duration::from_secs(5);

/// The calls a session has joined, so that it can leave them while it can
/// still reach the server: before signing out revokes its token, and before
/// it closes.
#[derive(Default)]
pub struct CallRegistry(Mutex<Vec<Weak<CallSession>>>);

impl CallRegistry {
    fn add(&self, call: &Arc<CallSession>) {
        let mut calls = self.0.lock().unwrap();
        calls.retain(|call| call.strong_count() > 0);
        calls.push(Arc::downgrade(call));
    }

    /// Leaves every call, giving each a few seconds.
    pub(crate) async fn leave_all(&self) {
        let calls: Vec<Arc<CallSession>> = {
            let mut calls = self.0.lock().unwrap();
            calls.drain(..).filter_map(|call| call.upgrade()).collect()
        };
        futures_util::future::join_all(
            calls
                .iter()
                .map(|call| tokio::time::timeout(LEAVE_ON_CLOSE, call.leave())),
        )
        .await;
    }
}

impl ChatSession {
    /// Joins a room's call with the microphone on and the camera off. The
    /// call is returned at once, connecting, so signing out or closing this
    /// session leaves it even while it connects.
    pub async fn join_call(&self, room_id: String) -> Result<Arc<CallSession>, CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let call = Arc::new(
            CallSession::join(
                (*self.client).clone(),
                room,
                CallIntent::Audio,
                CallAudio::Platform,
                CallVideo::Platform,
                &self.stop,
            )
            .await?,
        );
        self.calls.add(&call);
        Ok(call)
    }

    /// The users in a room's call, oldest membership first, now and whenever
    /// that changes. Expired memberships drop out within a few seconds.
    pub async fn watch_room_call(
        &self,
        room_id: String,
        sink: StreamSink<Vec<String>>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let changed = Arc::new(Notify::new());
        let _handler = self
            .client
            .event_handler_drop_guard(self.client.add_room_event_handler(room.room_id(), {
                let changed = changed.clone();
                move |event: Raw<AnySyncStateEvent>| {
                    let changed = changed.clone();
                    async move {
                        if event.get_field::<String>("type").ok().flatten().as_deref()
                            == Some(membership::MEMBER_EVENT_TYPE)
                        {
                            changed.notify_one();
                        }
                    }
                }
            }));
        let mut last = None;
        loop {
            let members = membership::members(&room, now_ms()).await.map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not read who is in the call.",
                    true,
                )
            })?;
            let mut seen = HashSet::new();
            let users: Vec<String> = members
                .into_iter()
                .map(|member| member.participant.user_id)
                .filter(|user| seen.insert(user.clone()))
                .collect();
            if last.as_ref() != Some(&users) {
                if sink.add(users.clone()).await.is_err() {
                    break;
                }
                last = Some(users);
            }
            tokio::select! {
                _ = self.stop.cancelled() => break,
                _ = changed.notified() => {}
                _ = tokio::time::sleep(MEMBER_POLL) => {}
            }
        }
        Ok(())
    }
}
