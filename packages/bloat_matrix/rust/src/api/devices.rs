use super::{runtime_value::RuntimeValue, session::ChatSession, types::*};
use matrix_sdk::{
    Client, HttpError,
    encryption::VerificationState,
    ruma::{
        OwnedDeviceId,
        api::{
            client::uiaa::{self, AuthType},
            error::ErrorKind,
        },
    },
};
use std::sync::Mutex;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

fn failed() -> CoreError {
    CoreError::new(
        CoreErrorKind::Network,
        "Could not update your devices. Check your connection and try again.",
        true,
    )
}

fn removal_error(error: HttpError, password_submitted: bool) -> CoreError {
    let mut response = &error;
    while let HttpError::Cached(inner) = response {
        response = inner;
    }
    // HTTP status takes precedence over an authentication code in a temporary
    // server failure. Never turn a failed request into a rejected password.
    if super::errors::http_is_retryable(response) {
        return failed();
    }
    let challenge = response.as_uiaa_response();
    let kind = challenge
        .and_then(|challenge| challenge.auth_error.as_ref().map(|error| &error.kind))
        .or_else(|| response.client_api_error_kind());
    if matches!(kind, Some(ErrorKind::LimitExceeded(_))) {
        return CoreError::new(
            CoreErrorKind::Network,
            "Too many device-removal attempts. Wait a moment and try again.",
            true,
        );
    }
    if password_submitted && matches!(kind, Some(ErrorKind::Forbidden | ErrorKind::Unauthorized)) {
        return CoreError::new(
            CoreErrorKind::Authentication,
            "The homeserver rejected device-removal authentication. Check your password and try again.",
            true,
        );
    }
    if password_submitted && challenge.is_some() {
        return CoreError::new(
            CoreErrorKind::Authentication,
            "The homeserver requires further authentication to remove this device. Start a new attempt.",
            true,
        );
    }
    let refresh_failed = matches!(response, HttpError::RefreshToken(_));
    if super::session::session_token_is_invalid(&error.into()) {
        return CoreError::new(
            CoreErrorKind::SessionExpired,
            "Your session has expired. Sign in again before removing devices.",
            false,
        );
    }
    // A refresh failure belongs to the saved session, not the password just
    // submitted. Only definite token rejection above makes that session expire.
    if refresh_failed {
        return failed();
    }
    CoreError::new(
        CoreErrorKind::Network,
        "The homeserver refused device removal or returned an invalid or unsupported response. Contact its administrator if this continues.",
        false,
    )
}
fn device_id(value: &str) -> Result<OwnedDeviceId, CoreError> {
    if value.is_empty() || value.len() > 4096 {
        return Err(CoreError::new(
            CoreErrorKind::InvalidInput,
            "Invalid device identifier.",
            false,
        ));
    }
    Ok(value.into())
}

fn inactive_attempt() -> CoreError {
    CoreError::new(
        CoreErrorKind::Closed,
        "This device-removal attempt is no longer active. Start a new attempt.",
        false,
    )
}

struct PendingRemoval {
    device: OwnedDeviceId,
    session: Option<String>,
}

/// One password challenge for one device. It never retains a password or shares
/// challenge state with another attempt, including a retry for the same device.
pub struct DeviceRemovalAttempt {
    client: RuntimeValue<Client>,
    pending: Mutex<Option<PendingRemoval>>,
    stop: CancellationToken,
}

impl DeviceRemovalAttempt {
    pub async fn submit_password(&self, password: String) -> Result<(), CoreError> {
        // Consume before validation or await. A rejected password, failed
        // request, concurrent submit or dropped future cannot reuse this UIAA
        // session; retry starts with a new unauthenticated delete request.
        let password = Zeroizing::new(password);
        let pending = self
            .pending
            .lock()
            .unwrap()
            .take()
            .ok_or_else(inactive_attempt)?;
        if self.stop.is_cancelled() {
            return Err(inactive_attempt());
        }
        if password.is_empty() || password.len() > 32000 {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Enter your account password.",
                false,
            ));
        }
        let own = self.client.user_id().ok_or_else(failed)?;
        let mut auth = uiaa::Password::new(
            uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(own.to_string())),
            password.to_string(),
        );
        auth.session = pending.session;
        let devices = [pending.device];
        tokio::select! {
            biased;
            _ = self.stop.cancelled() => Err(inactive_attempt()),
            result = self.client.delete_devices(&devices, Some(uiaa::AuthData::Password(auth))) => {
                result.map(|_| ()).map_err(|error| removal_error(error, true))
            }
        }
    }

    /// Local cancellation only: no server request is needed to abandon a UIAA
    /// challenge. If a request was already sent, cancellation cannot undo it.
    pub fn cancel(&self) {
        self.stop.cancel();
        self.pending.lock().unwrap().take();
    }
}

impl Drop for DeviceRemovalAttempt {
    fn drop(&mut self) {
        self.cancel();
    }
}

impl ChatSession {
    pub async fn account_devices(&self) -> Result<Vec<AccountDevice>, CoreError> {
        Ok(self.account_device_list(None, false).await?.devices)
    }

    pub async fn account_devices_page(
        &self,
        from: Option<String>,
    ) -> Result<AccountDevicePage, CoreError> {
        self.account_device_list(from, true).await
    }

    async fn account_device_list(
        &self,
        from: Option<String>,
        paged: bool,
    ) -> Result<AccountDevicePage, CoreError> {
        self.ensure_open()?;
        if let Some(from) = &from {
            device_id(from)?;
        }
        let own = self.client.user_id().ok_or_else(failed)?;
        let response = self.client.devices().await.map_err(|_| failed())?;
        let mut devices = response.devices;
        let total = devices.len().min(u32::MAX as usize) as u32;
        // Stable IDs keep live last-seen updates from moving devices between
        // pages. The current session is pinned to the first page.
        devices.sort_by(|a, b| {
            let current = self.client.device_id();
            (current == Some(b.device_id.as_ref()))
                .cmp(&(current == Some(a.device_id.as_ref())))
                .then_with(|| a.device_id.cmp(&b.device_id))
        });
        if let Some(from) = from {
            devices.retain(|device| {
                self.client.device_id() != Some(device.device_id.as_ref())
                    && device.device_id.as_str() > from.as_str()
            });
        }
        let has_more = paged && devices.len() > 200;
        if paged {
            devices.truncate(200);
        }
        let next_cursor =
            has_more.then(|| devices.last().expect("nonempty page").device_id.to_string());
        let mut output = Vec::new();
        for device in devices {
            let current = self.client.device_id() == Some(device.device_id.as_ref());
            let trust = if current {
                if self.client.encryption().verification_state().get()
                    == VerificationState::Verified
                {
                    "verified"
                } else {
                    "unverified"
                }
            } else {
                match self
                    .client
                    .encryption()
                    .get_device(own, &device.device_id)
                    .await
                    .map_err(|_| failed())?
                {
                    Some(device) if device.is_verified() => "verified",
                    Some(_) => "unverified",
                    None => "unknown",
                }
            };
            output.push(AccountDevice {
                id: device.device_id.to_string(),
                name: device.display_name.unwrap_or_default(),
                current,
                trust: trust.to_owned(),
                last_seen_ms: device
                    .last_seen_ts
                    .map(|t| u64::from(t.0).min(i64::MAX as u64) as i64),
                last_seen_ip: device.last_seen_ip,
            });
        }
        Ok(AccountDevicePage {
            devices: output,
            total,
            next_cursor,
        })
    }
    pub async fn begin_device_removal(
        &self,
        id: String,
    ) -> Result<Option<DeviceRemovalAttempt>, CoreError> {
        self.ensure_open()?;
        let parsed = device_id(&id)?;
        if self.client.device_id() == Some(parsed.as_ref()) {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Use Sign out to end this device's session.",
                false,
            ));
        }
        let stop = self.stop.child_token();
        let response = tokio::select! {
            biased;
            _ = stop.cancelled() => return Err(inactive_attempt()),
            result = self.client.delete_devices(std::slice::from_ref(&parsed), None) => result,
        };
        self.ensure_open()?;
        let challenge = match response {
            Ok(_) => return Ok(None),
            Err(error) => error
                .as_uiaa_response()
                .cloned()
                .ok_or_else(|| removal_error(error, false))?,
        };
        if !challenge.flows.iter().any(|flow| {
            flow.stages.contains(&AuthType::Password)
                && flow.stages.iter().all(|stage| {
                    *stage == AuthType::Password || challenge.completed.contains(stage)
                })
        }) {
            return Err(CoreError::new(
                CoreErrorKind::Authentication,
                "This server requires device removal through its account management page.",
                false,
            ));
        }
        Ok(Some(DeviceRemovalAttempt {
            client: RuntimeValue::new((*self.client).clone()),
            pending: Mutex::new(Some(PendingRemoval {
                device: parsed,
                session: challenge.session,
            })),
            stop,
        }))
    }
}

#[cfg(test)]
#[path = "devices_tests.rs"]
pub(crate) mod tests;
