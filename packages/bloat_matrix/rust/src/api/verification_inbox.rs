use super::{
    runtime_value::RuntimeValue, security::DeviceVerification, session::ChatSession, types::*,
};
use crate::ffi::StreamSink;
use matrix_sdk::{
    Client,
    encryption::verification::VerificationRequest,
    ruma::events::key::verification::{
        VerificationMethod, request::ToDeviceKeyVerificationRequestEvent,
    },
};
use std::{
    collections::BTreeMap,
    sync::{Arc, atomic::AtomicBool},
    time::{Duration, Instant},
};
use tokio::sync::{Mutex, Notify};

struct Pending {
    request: RuntimeValue<VerificationRequest>,
    offer: VerificationOffer,
    received: Instant,
}

// Acceptance advances the SDK request before its network send completes. The
// same request cannot safely be accepted again after an error or cancellation.
// End that attempt even if its FFI caller disappears before receiving a reply.
struct AcceptanceAttempt {
    request: Option<VerificationRequest>,
    runtime: tokio::runtime::Handle,
}
impl Drop for AcceptanceAttempt {
    fn drop(&mut self) {
        if let Some(request) = self.request.take() {
            self.runtime.spawn(async move {
                // SDK cancellation changes local state before sending. Delivery
                // is best effort while offline and must not hold up shutdown.
                let _ = tokio::time::timeout(Duration::from_secs(2), request.cancel()).await;
            });
        }
    }
}
#[derive(Default)]
pub(super) struct VerificationInbox {
    pending: Mutex<BTreeMap<String, Pending>>,
    changed: Notify,
}
impl VerificationInbox {
    pub(super) fn install(client: &Client) -> Arc<Self> {
        let inbox = Arc::new(Self::default());
        let weak = Arc::downgrade(&inbox);
        client.add_event_handler(
            move |event: ToDeviceKeyVerificationRequestEvent, client: Client| {
                let weak = weak.clone();
                async move {
                    let Some(inbox) = weak.upgrade() else { return };
                    if client.user_id() != Some(event.sender.as_ref()) {
                        return;
                    }
                    let Some(request) = client
                        .encryption()
                        .get_verification_request(&event.sender, &event.content.transaction_id)
                        .await
                    else {
                        return;
                    };
                    if !request.is_self_verification()
                        || request.is_passive()
                        || request.is_cancelled()
                        || request.is_done()
                    {
                        return;
                    }
                    let id = request.flow_id().to_owned();
                    let offer = VerificationOffer {
                        id: id.clone(),
                        user_id: event.sender.to_string(),
                        device_id: event.content.from_device.to_string(),
                    };
                    let mut pending = inbox.pending.lock().await;
                    let removed = if pending.len() >= 8 && !pending.contains_key(&id) {
                        let oldest = pending
                            .iter()
                            .min_by_key(|(_, p)| p.received)
                            .map(|(id, _)| id.clone());
                        oldest.and_then(|id| pending.remove(&id))
                    } else {
                        None
                    };
                    pending.entry(id).or_insert_with(|| Pending {
                        request: RuntimeValue::new(request),
                        offer,
                        received: Instant::now(),
                    });
                    drop(pending);
                    inbox.changed.notify_waiters();
                    if let Some(removed) = removed {
                        let _ = removed.request.cancel().await;
                    }
                }
            },
        );
        inbox
    }
    pub(super) async fn offers(&self) -> Vec<VerificationOffer> {
        let mut pending = self.pending.lock().await;
        pending.retain(|_, p| {
            p.received.elapsed() < Duration::from_secs(600)
                && !p.request.is_done()
                && !p.request.is_cancelled()
                && !p.request.is_passive()
        });
        pending.values().map(|p| p.offer.clone()).collect()
    }
}
fn unavailable() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "This verification request has expired or was handled on another device.",
        false,
    )
}
impl ChatSession {
    pub async fn watch_verification_offers(
        &self,
        sink: StreamSink<Vec<VerificationOffer>>,
    ) -> Result<(), CoreError> {
        let mut previous = None;
        loop {
            let changed = self.verification_inbox.changed.notified();
            let offers = self.verification_inbox.offers().await;
            let idle = offers.is_empty();
            if previous.as_ref() != Some(&offers) {
                if sink.add(offers.clone()).await.is_err() {
                    return Ok(());
                }
                previous = Some(offers);
            }
            tokio::select! {
                _ = self.stop.cancelled() => return Ok(()),
                _ = changed => {},
                _ = tokio::time::sleep(Duration::from_secs(1)), if !idle => {},
            }
        }
    }
    pub async fn accept_verification_offer(
        &self,
        id: String,
    ) -> Result<DeviceVerification, CoreError> {
        self.ensure_open()?;
        let _ = self.verification_inbox.offers().await;
        let pending = self
            .verification_inbox
            .pending
            .lock()
            .await
            .remove(&id)
            .ok_or_else(unavailable)?;
        self.verification_inbox.changed.notify_waiters();
        let mut attempt = AcceptanceAttempt {
            request: Some(pending.request.clone()),
            runtime: tokio::runtime::Handle::current(),
        };
        pending
            .request
            .accept_with_methods(vec![VerificationMethod::SasV1])
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Network,
                    "Could not accept verification. This attempt has ended. Reconnect and start a new verification on the other device.",
                    false,
                )
            })?;
        attempt.request.take();
        Ok(DeviceVerification {
            request: pending.request,
            sas: Mutex::new(None),
            confirmed: AtomicBool::new(false),
            stop: self.stop.child_token(),
        })
    }
    pub async fn reject_verification_offer(&self, id: String) -> Result<(), CoreError> {
        self.ensure_open()?;
        let pending = self.verification_inbox.pending.lock().await.remove(&id);
        self.verification_inbox.changed.notify_waiters();
        if let Some(pending) = pending {
            pending.request.cancel().await.map_err(|_| unavailable())?;
        }
        Ok(())
    }
}
