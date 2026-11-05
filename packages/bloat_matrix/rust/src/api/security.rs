use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

use matrix_sdk::{
    encryption::{
        VerificationState,
        recovery::RecoveryState,
        verification::{SasState, SasVerification, VerificationRequest, VerificationRequestState},
    },
    ruma::events::key::verification::VerificationMethod,
};
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

use super::runtime_value::RuntimeValue;
use super::{session::ChatSession, types::*};
use crate::ffi::StreamSink;

impl ChatSession {
    pub async fn security_status(&self) -> Result<AccountSecurity, CoreError> {
        let encryption = self.client.encryption();
        let user_id = self.client.user_id().ok_or_else(security_error)?;
        Ok(AccountSecurity {
            device_id: self
                .client
                .device_id()
                .map(ToString::to_string)
                .unwrap_or_default(),
            verified: encryption.verification_state().get() == VerificationState::Verified,
            recovery: match encryption.recovery().state() {
                RecoveryState::Unknown => "unknown",
                RecoveryState::Enabled => "enabled",
                RecoveryState::Disabled => "disabled",
                RecoveryState::Incomplete => "incomplete",
            }
            .to_owned(),
            backup: format!("{:?}", encryption.backups().state()),
            has_identity: encryption
                .get_user_identity(user_id)
                .await
                .map_err(|_| security_error())?
                .is_some(),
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
            request: RuntimeValue::new(request),
            sas: Mutex::new(None),
            confirmed: AtomicBool::new(false),
            stop: self.stop.child_token(),
        })
    }

    pub async fn recover_keys(&self, recovery_key: String) -> Result<(), CoreError> {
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

fn security_error() -> CoreError {
    CoreError::new(
        CoreErrorKind::Network,
        "Could not check account security. Wait for sync and try again.",
        true,
    )
}

pub struct DeviceVerification {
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
        if matches!(state, VerificationRequestState::Ready { .. }) && !*started {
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
            && matches!(sas.state(), SasState::Started { .. })
            && !*accepted
        {
            *accepted = true;
            sas.accept().await.map_err(|_| security_error())?;
        }
        let stage = if self.request.is_cancelled()
            || sas.as_ref().is_some_and(SasVerification::is_cancelled)
        {
            "cancelled"
        } else if self.request.is_done() || sas.as_ref().is_some_and(SasVerification::is_done) {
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

    pub async fn confirm(&self) -> Result<(), CoreError> {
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
        if !self.request.is_done() {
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
