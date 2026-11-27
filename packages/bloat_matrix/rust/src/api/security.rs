use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

use matrix_sdk::{
    Client,
    encryption::{
        VerificationState,
        recovery::RecoveryState,
        verification::{SasState, SasVerification, VerificationRequest, VerificationRequestState},
    },
    ruma::{
        UserId,
        events::{key::verification::VerificationMethod, room::member::MembershipState},
    },
};
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

use super::runtime_value::RuntimeValue;
use super::{session::ChatSession, types::*};
use crate::ffi::StreamSink;

impl ChatSession {
    pub async fn watch_device_verification(&self, sink: StreamSink<bool>) -> Result<(), CoreError> {
        self.ensure_open()?;
        let mut changes = self.client.encryption().verification_state();
        loop {
            let state = tokio::select! {
                _ = self.stop.cancelled() => return Ok(()),
                next = changes.next() => match next { Some(state) => state, None => return Ok(()) },
            };
            if sink
                .add(state == VerificationState::Verified)
                .await
                .is_err()
            {
                return Ok(());
            }
        }
    }

    pub async fn security_status(&self) -> Result<AccountSecurity, CoreError> {
        let encryption = self.client.encryption();
        // A cancelled first setup can leave locally generated keys before
        // publication. Keep setup available until the server has the identity.
        let locally_verified = encryption.verification_state().get() == VerificationState::Verified;
        // A verified device already has the SDK's server-observed cross-signature.
        // Keep ordinary verified-account checks usable offline. Only ambiguous
        // first-setup/unverified states need the publication query.
        let has_identity = if locally_verified {
            let own = self.client.user_id().ok_or_else(security_error)?;
            encryption
                .get_user_identity(own)
                .await
                .map_err(|_| security_error())?
                .is_some()
        } else {
            self.has_published_identity().await?
        };
        let verified = has_identity && locally_verified;
        let can_initialize =
            !has_identity || (!verified && self.can_finish_encryption_setup().await?);
        Ok(AccountSecurity {
            device_id: self
                .client
                .device_id()
                .map(ToString::to_string)
                .unwrap_or_default(),
            verified,
            recovery: match encryption.recovery().state() {
                RecoveryState::Unknown => "unknown",
                RecoveryState::Enabled => "enabled",
                RecoveryState::Disabled => "disabled",
                RecoveryState::Incomplete => "incomplete",
            }
            .to_owned(),
            backup: format!("{:?}", encryption.backups().state()),
            has_identity,
            can_initialize,
        })
    }

    pub async fn request_device_verification(&self) -> Result<DeviceVerification, CoreError> {
        self.ensure_open()?;
        let own = self.client.user_id().ok_or_else(security_error)?;
        let identity = self.client.encryption().request_user_identity(own).await.map_err(|_| security_error())?
            .ok_or_else(|| CoreError::new(CoreErrorKind::Authentication,
                "No account identity is available. Set up your account in an existing trusted client first, then retry.", false))?;
        let request = identity
            .request_verification_with_methods(vec![VerificationMethod::SasV1])
            .await
            .map_err(|_| security_error())?;
        Ok(DeviceVerification {
            client: RuntimeValue::new(self.client.clone()),
            request: RuntimeValue::new(request),
            sas: Mutex::new(None),
            confirmed: AtomicBool::new(false),
            stop: self.stop.child_token(),
        })
    }

    pub(super) async fn ensure_user_verification_ready(&self) -> Result<(), CoreError> {
        self.ensure_open()?;
        let encryption = self.client.encryption();
        if encryption.verification_state().get() != VerificationState::Verified
            || !encryption
                .cross_signing_status()
                .await
                .is_some_and(|status| status.is_complete())
        {
            return Err(CoreError::new(
                CoreErrorKind::Authentication,
                "Verify this device or recover your account keys before verifying another person.",
                false,
            ));
        }
        Ok(())
    }

    pub async fn request_user_verification(
        &self,
        user_id: String,
    ) -> Result<DeviceVerification, CoreError> {
        self.ensure_open()?;
        let user = verification_user(&user_id, self.client.user_id())?;
        self.ensure_user_verification_ready().await?;
        if !shares_joined_room(&self.client, &user).await? {
            return Err(CoreError::invalid(
                "Choose a current member of a room you have joined.",
            ));
        }
        let identity = self
            .client
            .encryption()
            .request_user_identity(&user)
            .await
            .map_err(|_| security_error())?
            .ok_or_else(|| {
                CoreError::new(
                    CoreErrorKind::Authentication,
                    "This person has not set up a verification identity yet.",
                    false,
                )
            })?;
        // Use the SDK's DM selection and request state machine. Serialize with
        // our other direct-conversation creation path to avoid duplicate DMs.
        let _creation = self.dm_creations.lock().await;
        self.ensure_open()?;
        let request = identity
            .request_verification_with_methods(vec![VerificationMethod::SasV1])
            .await
            .map_err(|_| security_error())?;
        Ok(DeviceVerification {
            client: RuntimeValue::new(self.client.clone()),
            request: RuntimeValue::new(request),
            sas: Mutex::new(None),
            confirmed: AtomicBool::new(false),
            stop: self.stop.child_token(),
        })
    }

    pub async fn recover_keys(&self, recovery_key: String) -> Result<(), CoreError> {
        let _guard = self.security_changes.lock().await;
        self.ensure_open()?;
        let recovery_key = Zeroizing::new(recovery_key);
        if recovery_key.trim().is_empty() {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Enter a recovery key or passphrase.",
                false,
            ));
        }
        self.client.encryption().recovery().recover(&recovery_key).await.map_err(|_| CoreError::new(
            CoreErrorKind::Authentication, "Could not recover your keys. Check the recovery key or passphrase and your connection. Your existing identity has not been reset.", true))?;
        let timeline = self
            .active_timeline
            .lock()
            .await
            .as_ref()
            .map(|active| active.timeline.clone());
        if let Some(timeline) = timeline {
            use matrix_sdk_ui::timeline::{EncryptedMessage, MsgLikeKind, TimelineItemContent};
            let sessions: Vec<String> = timeline
                .items()
                .await
                .iter()
                .filter_map(|item| {
                    let event = item.as_event()?;
                    if let TimelineItemContent::MsgLike(content) = event.content()
                        && let MsgLikeKind::UnableToDecrypt(EncryptedMessage::MegolmV1AesSha2 {
                            session_id,
                            ..
                        }) = &content.kind
                    {
                        Some(session_id.clone())
                    } else {
                        None
                    }
                })
                .collect();
            timeline.retry_decryption(sessions).await;
        }
        Ok(())
    }

    pub async fn enable_key_recovery(&self) -> Result<String, CoreError> {
        let _guard = self.security_changes.lock().await;
        self.ensure_open()?;
        let encryption = self.client.encryption();
        if encryption.verification_state().get() != VerificationState::Verified
            || !encryption
                .cross_signing_status()
                .await
                .is_some_and(|status| status.is_complete())
        {
            return Err(CoreError::new(
                CoreErrorKind::Authentication,
                "Verify this device or recover your existing keys before setting up recovery.",
                false,
            ));
        }
        if encryption.recovery().state() != RecoveryState::Disabled {
            return Err(CoreError::new(
                CoreErrorKind::Authentication,
                "Recovery already exists or its state is not known yet. Recover the existing keys instead of replacing them.",
                false,
            ));
        }
        encryption.recovery().enable().await.map_err(|_| CoreError::new(CoreErrorKind::Network,
            "Could not enable recovery. An existing backup or recovery key will not be replaced.", true))
    }
}

fn verification_user(
    value: &str,
    own: Option<&UserId>,
) -> Result<matrix_sdk::ruma::OwnedUserId, CoreError> {
    let user = (value.len() <= 4096)
        .then(|| UserId::parse(value.trim()))
        .transpose()
        .map_err(|_| CoreError::invalid("Choose a complete Matrix user ID to verify."))?
        .ok_or_else(|| CoreError::invalid("Choose a complete Matrix user ID to verify."))?;
    if own == Some(user.as_ref()) {
        return Err(CoreError::invalid(
            "Use device verification for your own account.",
        ));
    }
    Ok(user)
}

fn security_error() -> CoreError {
    CoreError::new(
        CoreErrorKind::Network,
        "Could not check account security. Wait for sync and try again.",
        true,
    )
}

async fn shares_joined_room(client: &Client, user: &UserId) -> Result<bool, CoreError> {
    let mut unknown = Vec::new();
    for room in client.joined_rooms() {
        match room.get_member_no_sync(user).await {
            Ok(Some(member)) if member.membership() == &MembershipState::Join => return Ok(true),
            Ok(Some(_)) => {}
            Ok(None) | Err(_) => unknown.push(room),
        }
    }
    // A lazy-loaded room can lack this member locally. Check those rooms only
    // after exhausting the cache, and don't let one unavailable room hide a
    // valid shared membership in another room.
    use futures_util::{StreamExt, stream};
    use matrix_sdk::ruma::{api::client::state::get_state_event_for_key, events::StateEventType};
    let checks = stream::iter(unknown)
        .map(|room| async move {
            let request = get_state_event_for_key::v3::Request::new(
                room.room_id().to_owned(),
                StateEventType::RoomMember,
                user.to_string(),
            );
            match room.client().send(request).await {
                Ok(response) => response
                    .into_content()
                    .get_field::<MembershipState>("membership")
                    .ok()
                    .flatten()
                    .map(|membership| membership == MembershipState::Join),
                Err(e)
                    if e.as_client_api_error()
                        .is_some_and(|e| e.status_code.as_u16() == 404) =>
                {
                    Some(false)
                }
                Err(_) => None,
            }
        })
        .buffer_unordered(4);
    tokio::pin!(checks);
    tokio::time::timeout(Duration::from_secs(20), async {
        let mut uncertain = false;
        while let Some(result) = checks.next().await {
            match result {
                Some(true) => return Ok(true),
                Some(false) => {}
                None => uncertain = true,
            }
        }
        if uncertain {
            Err(security_error())
        } else {
            Ok(false)
        }
    })
    .await
    .map_err(|_| security_error())?
}

pub struct DeviceVerification {
    pub(super) client: RuntimeValue<Client>,
    pub(super) request: RuntimeValue<VerificationRequest>,
    pub(super) sas: Mutex<Option<SasVerification>>,
    pub(super) confirmed: AtomicBool,
    pub(crate) stop: CancellationToken,
}

impl Drop for DeviceVerification {
    fn drop(&mut self) {
        self.stop.cancel();
        if let Some(sas) = self.sas.get_mut().take() {
            self.request.defer_drop(sas);
        }
    }
}

impl DeviceVerification {
    pub async fn watch(&self, sink: StreamSink<VerificationUpdate>) -> Result<(), CoreError> {
        let mut ticker = tokio::time::interval(Duration::from_millis(200));
        let mut started = false;
        let mut accepted = false;
        let mut previous = String::new();
        loop {
            tokio::select! { _ = self.stop.cancelled() => return Ok(()), _ = ticker.tick() => {} }
            let update = self.update(&mut started, &mut accepted).await?;
            let update_stage = update.stage.clone();
            let signature = format!("{}{:?}{:?}", update.stage, update.emoji, update.decimals);
            if signature != previous {
                previous = signature;
                if sink.add(update).await.is_err() {
                    return Ok(());
                }
            }
            if matches!(update_stage.as_str(), "done" | "cancelled") {
                return Ok(());
            }
        }
    }

    pub(super) async fn update(
        &self,
        started: &mut bool,
        accepted: &mut bool,
    ) -> Result<VerificationUpdate, CoreError> {
        let state = self.request.state();
        if !self.request.is_passive()
            && matches!(state, VerificationRequestState::Ready { .. })
            && !*started
        {
            *started = true;
            if let Some(sas) = self
                .request
                .start_sas()
                .await
                .map_err(|_| security_error())?
            {
                *self.sas.lock().await = Some(sas);
            }
        }
        if let VerificationRequestState::Transitioned { verification } = state
            && let Some(sas) = verification.sas()
        {
            *self.sas.lock().await = Some(sas);
        }
        let sas = self.sas.lock().await.clone();
        if let Some(sas) = &sas
            && !self.request.is_passive()
            && matches!(sas.state(), SasState::Started { .. })
            && !*accepted
        {
            *accepted = true;
            sas.accept().await.map_err(|_| security_error())?;
        }
        let stage = if self.request.is_cancelled()
            || self.request.is_passive()
            || sas.as_ref().is_some_and(SasVerification::is_cancelled)
        {
            "cancelled"
        } else if self.request.is_done() || sas.as_ref().is_some_and(SasVerification::is_done) {
            if !self.request.is_self_verification() {
                self.await_verified_identity().await?;
            }
            "done"
        } else if self.confirmed.load(Ordering::SeqCst) {
            "waiting"
        } else if sas.as_ref().is_some_and(SasVerification::can_be_presented) {
            "compare"
        } else {
            "requested"
        };
        let emoji = sas.as_ref().and_then(SasVerification::emoji);
        let decimals = sas
            .as_ref()
            .and_then(SasVerification::decimals)
            .map(|(a, b, c)| vec![a, b, c])
            .unwrap_or_default();
        let device_id = sas
            .as_ref()
            .map(|sas| sas.other_device().device_id().to_string())
            .unwrap_or_default();
        Ok(VerificationUpdate {
            stage: stage.to_owned(),
            device_id,
            emoji: emoji
                .as_ref()
                .map(|values| values.iter().map(|emoji| emoji.symbol.to_owned()).collect())
                .unwrap_or_default(),
            emoji_labels: emoji
                .as_ref()
                .map(|values| {
                    values
                        .iter()
                        .map(|emoji| emoji.description.to_owned())
                        .collect()
                })
                .unwrap_or_default(),
            decimals,
        })
    }

    async fn await_verified_identity(&self) -> Result<(), CoreError> {
        let encryption = self.client.encryption();
        let user = self.request.other_user_id();
        if encryption
            .get_user_identity(user)
            .await
            .map_err(|_| security_error())?
            .is_some_and(|identity| identity.is_verified())
        {
            return Ok(());
        }
        // SAS can finish before the SDK's queued cross-signing signature upload.
        // Refresh through the SDK until its identity store confirms trust; never
        // equate a successful device comparison with a signed user identity.
        let refresh = async {
            loop {
                if encryption
                    .request_user_identity(user)
                    .await
                    .ok()
                    .flatten()
                    .is_some_and(|identity| identity.is_verified())
                {
                    return;
                }
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        };
        tokio::select! {
            _ = self.stop.cancelled() => Err(CoreError::invalid("This verification attempt has ended.")),
            result = tokio::time::timeout(Duration::from_secs(30), refresh) => result.map_err(|_| CoreError::new(
                CoreErrorKind::Authentication,
                "The comparison finished, but this person's identity could not be verified. Check your connection and verify this device or recover your account keys, then start a new verification.",
                false,
            )),
        }
    }

    pub async fn confirm(&self) -> Result<(), CoreError> {
        if self.stop.is_cancelled() || self.request.is_passive() || self.request.is_cancelled() {
            return Err(CoreError::invalid("This verification attempt has ended."));
        }
        let sas = self.sas.lock().await.clone().ok_or_else(security_error)?;
        if !sas.can_be_presented() || self.confirmed.swap(true, Ordering::SeqCst) {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "There is no new verification code to confirm.",
                false,
            ));
        }
        if sas.confirm().await.is_err() {
            self.confirmed.store(false, Ordering::SeqCst);
            return Err(security_error());
        }
        Ok(())
    }

    pub async fn cancel(&self, mismatch: bool) -> Result<(), CoreError> {
        if !self.request.is_done() && !self.request.is_passive() {
            if mismatch {
                if let Some(sas) = self.sas.lock().await.clone() {
                    sas.mismatch().await.map_err(|_| security_error())?;
                }
            } else {
                self.request.cancel().await.map_err(|_| security_error())?;
            }
        }
        self.stop.cancel();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::user_id;

    #[test]
    fn person_verification_requires_a_complete_other_user_id() {
        let own = user_id!("@alice:example.org");
        assert_eq!(
            verification_user(" @bob:example.org ", Some(own)).unwrap(),
            user_id!("@bob:example.org")
        );
        for value in [
            "",
            "bob",
            "@bob",
            "@alice:example.org",
            "https://example.org",
        ] {
            let error = verification_user(value, Some(own)).unwrap_err();
            assert_eq!(error.kind, CoreErrorKind::InvalidInput);
            assert!(!error.retryable);
        }
        assert!(verification_user(&"x".repeat(4097), Some(own)).is_err());
    }
}
