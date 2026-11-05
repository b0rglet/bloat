use super::{session::ChatSession, types::*};
use matrix_sdk::{
    encryption::VerificationState,
    ruma::{
        OwnedDeviceId,
        api::client::uiaa::{self, AuthType},
    },
};
use std::{
    collections::HashMap,
    time::{Duration, Instant},
};
use tokio::sync::Mutex;

pub(super) type DeviceRemovalChallenges = Mutex<HashMap<String, (Instant, uiaa::UiaaInfo)>>;
fn failed() -> CoreError {
    CoreError::new(
        CoreErrorKind::Network,
        "Could not update your devices. Check your connection and try again.",
        true,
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
impl ChatSession {
    pub async fn account_devices(&self) -> Result<Vec<AccountDevice>, CoreError> {
        self.ensure_open()?;
        let own = self.client.user_id().ok_or_else(failed)?;
        let response = self.client.devices().await.map_err(|_| failed())?;
        let mut devices = response.devices;
        // Keep this session visible even if a very large server list reaches
        // the presentation bound.
        devices.sort_by(|a, b| {
            let current = self.client.device_id();
            (current == Some(b.device_id.as_ref()))
                .cmp(&(current == Some(a.device_id.as_ref())))
                .then_with(|| b.last_seen_ts.cmp(&a.last_seen_ts))
        });
        let mut output = Vec::new();
        for device in devices.into_iter().take(512) {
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
        output.sort_by(|a, b| {
            b.current
                .cmp(&a.current)
                .then_with(|| b.last_seen_ms.cmp(&a.last_seen_ms))
                .then_with(|| a.id.cmp(&b.id))
        });
        Ok(output)
    }
    pub async fn remove_account_device(
        &self,
        id: String,
        password: Option<String>,
    ) -> Result<DeviceRemoval, CoreError> {
        self.ensure_open()?;
        let parsed = device_id(&id)?;
        if self.client.device_id() == Some(parsed.as_ref()) {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Use Sign out to end this device's session.",
                false,
            ));
        }
        if password
            .as_ref()
            .is_some_and(|p| p.is_empty() || p.len() > 32000)
        {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Enter your account password.",
                false,
            ));
        }
        let challenge = {
            let mut pending = self.device_removals.lock().await;
            pending.retain(|_, (created, _)| created.elapsed() < Duration::from_secs(300));
            pending.get(&id).map(|(_, value)| value.clone())
        };
        let challenge = if let (Some(challenge), Some(_)) = (challenge.as_ref(), password.as_ref())
        {
            challenge.clone()
        } else {
            match self
                .client
                .delete_devices(std::slice::from_ref(&parsed), None)
                .await
            {
                Ok(_) => {
                    self.device_removals.lock().await.remove(&id);
                    return Ok(DeviceRemoval {
                        password_required: false,
                    });
                }
                Err(error) => error.as_uiaa_response().cloned().ok_or_else(failed)?,
            }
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
        if let Some(password) = password {
            let own = self.client.user_id().ok_or_else(failed)?;
            let mut auth = uiaa::Password::new(
                uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(own.to_string())),
                password,
            );
            auth.session = challenge.session;
            self.client
                .delete_devices(&[parsed], Some(uiaa::AuthData::Password(auth)))
                .await
                .map_err(|_| {
                    CoreError::new(
                        CoreErrorKind::Authentication,
                        "Could not authenticate device removal. Check your password and try again.",
                        true,
                    )
                })?;
            self.device_removals.lock().await.remove(&id);
            Ok(DeviceRemoval {
                password_required: false,
            })
        } else {
            let mut pending = self.device_removals.lock().await;
            if pending.len() >= 8
                && !pending.contains_key(&id)
                && let Some(oldest) = pending
                    .iter()
                    .min_by_key(|(_, entry)| entry.0)
                    .map(|(id, _)| id.clone())
            {
                pending.remove(&oldest);
            }
            pending.insert(id, (Instant::now(), challenge));
            Ok(DeviceRemoval {
                password_required: true,
            })
        }
    }
}
