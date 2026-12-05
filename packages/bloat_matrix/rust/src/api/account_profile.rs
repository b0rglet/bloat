//! Account profile and first-client setup. SDK objects and credentials stay here.
pub use super::types::AccountProfile;
use matrix_sdk::{
    authentication::AuthSession,
    encryption::VerificationState,
    ruma::api::client::{keys::get_keys, uiaa},
};
use zeroize::Zeroizing;

use super::{session::ChatSession, types::*};

fn account_error(action: &str, error: &matrix_sdk::Error) -> CoreError {
    if super::session::session_token_is_invalid(error) {
        return CoreError::new(
            CoreErrorKind::SessionExpired,
            "Your session has expired. Sign in again to manage this account.",
            false,
        );
    }
    let retryable = matches!(error, matrix_sdk::Error::Timeout)
        || matches!(error, matrix_sdk::Error::Http(error) if super::errors::http_is_retryable(error));
    CoreError::new(
        if retryable {
            CoreErrorKind::Network
        } else {
            CoreErrorKind::Authentication
        },
        &format!(
            "Could not {action}. {}",
            if retryable {
                "Check your connection and try again."
            } else {
                "The server rejected the request. Check this account's permissions and authentication."
            }
        ),
        retryable,
    )
}

fn checked_name(value: &str, empty: bool) -> Result<&str, CoreError> {
    let value = value.trim();
    if (!empty && value.is_empty()) || value.len() > 255 || value.chars().any(char::is_control) {
        return Err(CoreError::invalid(
            "Use a name of at most 255 bytes without line breaks or control characters.",
        ));
    }
    Ok(value)
}

fn checked_avatar(mime: &str, bytes: &[u8]) -> Result<mime::Mime, CoreError> {
    let matches = match mime {
        "image/png" => bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
        "image/jpeg" => bytes.starts_with(&[0xff, 0xd8, 0xff]),
        "image/webp" => bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP",
        _ => false,
    };
    if bytes.is_empty() || bytes.len() > 4 * 1024 * 1024 || !matches {
        return Err(CoreError::invalid(
            "Choose a PNG, JPEG or WebP profile image no larger than 4 MiB.",
        ));
    }
    mime.parse()
        .map_err(|_| CoreError::invalid("Unsupported profile image format."))
}

fn password_flow(challenge: &uiaa::UiaaInfo) -> bool {
    challenge.flows.iter().any(|flow| {
        flow.stages.contains(&uiaa::AuthType::Password)
            && flow.stages.iter().all(|stage| {
                *stage == uiaa::AuthType::Password || challenge.completed.contains(stage)
            })
    })
}

impl ChatSession {
    pub async fn account_profile(&self) -> Result<AccountProfile, CoreError> {
        self.ensure_open()?;
        let account = self.client.account();
        let display_name = account
            .get_display_name()
            .await
            .map_err(|e| account_error("load your profile", &e))?
            .unwrap_or_default();
        let has_avatar = account
            .get_avatar_url()
            .await
            .map_err(|e| account_error("load your profile", &e))?
            .is_some();
        let devices = self
            .client
            .devices()
            .await
            .map_err(|e| account_error("load your device name", &e.into()))?;
        let device_name = devices
            .devices
            .into_iter()
            .find(|device| Some(device.device_id.as_ref()) == self.client.device_id())
            .and_then(|device| device.display_name)
            .unwrap_or_default();
        Ok(AccountProfile {
            display_name,
            device_name,
            has_avatar,
            managed_account: matches!(self.client.session(), Some(AuthSession::OAuth(_))),
        })
    }

    pub async fn set_profile_name(&self, name: String) -> Result<(), CoreError> {
        self.ensure_open()?;
        let name = checked_name(&name, true)?;
        self.client
            .account()
            .set_display_name((!name.is_empty()).then_some(name))
            .await
            .map_err(|e| account_error("update your display name", &e))
    }

    pub async fn set_device_name(&self, name: String) -> Result<(), CoreError> {
        self.ensure_open()?;
        let name = checked_name(&name, false)?;
        let id = self
            .client
            .device_id()
            .ok_or_else(|| CoreError::invalid("This session has no device."))?;
        self.client
            .rename_device(id, name)
            .await
            .map_err(|e| account_error("rename this device", &e.into()))?;
        Ok(())
    }

    pub async fn set_profile_avatar(&self, mime: String, bytes: Vec<u8>) -> Result<(), CoreError> {
        self.ensure_open()?;
        if bytes.is_empty() && mime.is_empty() {
            self.client
                .account()
                .set_avatar_url(None)
                .await
                .map_err(|e| account_error("remove your profile image", &e))?;
        } else {
            let mime = checked_avatar(&mime, &bytes)?;
            self.client
                .account()
                .upload_avatar(&mime, bytes)
                .await
                .map_err(|e| account_error("update your profile image", &e))?;
        }
        Ok(())
    }

    /// Returns false only when a fresh password confirmation is required.
    /// Existing server identities are never reset by this operation.
    pub async fn initialize_encryption(&self, password: Option<String>) -> Result<bool, CoreError> {
        let password = password.map(Zeroizing::new);
        let _guard = self.security_changes.lock().await;
        self.ensure_open()?;
        if self.existing_encryption_identity().await? {
            return Ok(true);
        }
        let encryption = self.client.encryption();
        match encryption.bootstrap_cross_signing(None).await {
            Ok(()) => Ok(true),
            Err(error) => {
                let Some(challenge) = error.as_uiaa_response() else {
                    return Err(account_error("set up encryption", &error));
                };
                if !password_flow(challenge) {
                    return Err(CoreError::new(
                        CoreErrorKind::Authentication,
                        "Your server requires an authentication method that Bloat cannot yet use for encryption setup. Complete setup in your provider's supported client, then verify or recover this device.",
                        false,
                    ));
                }
                let Some(password) = password else {
                    return Ok(false);
                };
                if password.is_empty() || password.len() > 4096 {
                    return Err(CoreError::invalid("Enter your account password."));
                }
                // Another device may have initialized the account while the
                // password prompt was open. Recheck before an authenticated upload.
                if self.existing_encryption_identity().await? {
                    return Ok(true);
                }
                let own = self
                    .client
                    .user_id()
                    .ok_or_else(|| CoreError::invalid("This session has no account."))?;
                let mut auth = uiaa::Password::new(
                    uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(own.to_string())),
                    password.to_string(),
                );
                auth.session = challenge.session.clone();
                encryption
                    .bootstrap_cross_signing(Some(uiaa::AuthData::Password(auth)))
                    .await
                    .map_err(|e| account_error("confirm encryption setup", &e))?;
                Ok(true)
            }
        }
    }

    /// A network query is necessary: local SDK state can already contain keys
    /// from an interrupted upload, and must not be mistaken for a published identity.
    pub(super) async fn has_published_identity(&self) -> Result<bool, CoreError> {
        self.ensure_open()?;
        let own = self
            .client
            .user_id()
            .ok_or_else(|| CoreError::invalid("This session has no account."))?;
        let mut request = get_keys::v3::Request::new();
        request.device_keys.insert(own.to_owned(), Vec::new());
        let response = self
            .client
            .send(request)
            .await
            .map_err(|e| account_error("check your existing encryption identity", &e.into()))?;
        if !response.failures.is_empty() {
            return Err(CoreError::new(
                CoreErrorKind::Network,
                "The server could not confirm whether encryption is already set up. Try again when it is available.",
                true,
            ));
        }
        Ok(response.master_keys.contains_key(own))
    }

    async fn existing_encryption_identity(&self) -> Result<bool, CoreError> {
        if !self.has_published_identity().await? {
            return Ok(false);
        }
        let encryption = self.client.encryption();
        if self.can_finish_encryption_setup().await? {
            // Uploading the identity and signing the device are separate SDK
            // requests. Complete an interrupted signature upload only with
            // matching verified identity and complete local private keys.
            return Ok(encryption.verification_state().get() == VerificationState::Verified);
        }
        Err(CoreError::new(
            CoreErrorKind::Authentication,
            "This account already has an encryption identity. Verify this device or restore your existing recovery key; your identity has not been replaced.",
            false,
        ))
    }

    pub(super) async fn can_finish_encryption_setup(&self) -> Result<bool, CoreError> {
        let encryption = self.client.encryption();
        if !encryption
            .cross_signing_status()
            .await
            .is_some_and(|status| status.is_complete())
        {
            return Ok(false);
        }
        let own = self
            .client
            .user_id()
            .ok_or_else(|| CoreError::invalid("This session has no account."))?;
        let identity = encryption
            .request_user_identity(own)
            .await
            .map_err(|error| account_error("check your existing encryption identity", &error))?;
        Ok(identity.is_some_and(|identity| identity.is_verified()))
    }

    pub async fn rotate_recovery_key(&self) -> Result<String, CoreError> {
        let _guard = self.security_changes.lock().await;
        self.ensure_user_verification_ready().await?;
        let encryption = self.client.encryption();
        if encryption.recovery().state() != matrix_sdk::encryption::recovery::RecoveryState::Enabled
            || !encryption.backups().are_enabled().await
        {
            return Err(CoreError::new(
                CoreErrorKind::Authentication,
                "Restore your existing recovery key and backup before changing the recovery key.",
                false,
            ));
        }
        encryption.recovery().reset_key().await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not change the recovery key. Refresh account security before trying again.",
                true,
            )
        })
    }

    pub async fn account_management_url(&self) -> Result<Option<String>, CoreError> {
        self.ensure_open()?;
        if !matches!(self.client.session(), Some(AuthSession::OAuth(_))) {
            return Ok(None);
        }
        let metadata = self.client.oauth().server_metadata().await.map_err(|_| CoreError::new(
            CoreErrorKind::Network, "Could not load your account provider's settings. Check your connection and try again.", true))?;
        let Some(uri) = metadata.account_management_uri else {
            return Ok(None);
        };
        let uri = url::Url::parse(uri.as_str()).map_err(|_| {
            CoreError::invalid("Your provider returned an invalid account settings address.")
        })?;
        if uri.scheme() != "https"
            || uri.host_str().is_none()
            || !uri.username().is_empty()
            || uri.password().is_some()
        {
            return Err(CoreError::invalid(
                "Your provider's account settings must use a secure HTTPS address.",
            ));
        }
        Ok(Some(uri.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profile_names_are_bounded_and_single_line() {
        assert_eq!(checked_name("  Alice  ", true).unwrap(), "Alice");
        assert!(checked_name("", true).is_ok());
        assert!(checked_name("", false).is_err());
        assert!(checked_name("Alice\nAdmin", true).is_err());
        assert!(checked_name(&"é".repeat(128), true).is_err());
    }

    #[test]
    fn avatar_rejects_mislabeled_or_oversized_content() {
        assert!(checked_avatar("image/png", b"\x89PNG\r\n\x1a\nrest").is_ok());
        assert!(checked_avatar("image/png", b"<svg></svg>").is_err());
        assert!(checked_avatar("image/svg+xml", b"<svg></svg>").is_err());
        assert!(checked_avatar("image/jpeg", &vec![0xff; 4 * 1024 * 1024 + 1]).is_err());
    }

    #[test]
    fn password_setup_never_skips_other_authentication_stages() {
        let challenge: uiaa::UiaaInfo = serde_json::from_value(serde_json::json!({
            "flows": [{"stages": ["m.login.password", "m.login.email.identity"]}],
            "params": {}, "session": "disposable"
        }))
        .unwrap();
        assert!(!password_flow(&challenge));
        let challenge: uiaa::UiaaInfo = serde_json::from_value(serde_json::json!({
            "flows": [{"stages": ["m.login.password"]}], "params": {}, "session": "disposable"
        }))
        .unwrap();
        assert!(password_flow(&challenge));
    }
}

/// An IANA zone name such as `Europe/Berlin`, as `m.tz` holds. Other people's
/// profiles are untrusted, so anything else reads as no zone.
fn zone_name(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 64
        && value
            .split('/')
            .all(|part| !part.is_empty() && part != "." && part != "..")
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'/' | b'_' | b'+' | b'-'))
}

/// Not set, or a server that keeps no extended profile fields.
fn no_profile_field(error: &matrix_sdk::Error) -> bool {
    use matrix_sdk::ruma::api::error::ErrorKind;
    matches!(
        error.client_api_error_kind(),
        Some(ErrorKind::NotFound | ErrorKind::Unrecognized)
    )
}

impl ChatSession {
    /// The time zone [user_id] shares on their profile (`m.tz`, MSC4175), or
    /// none when they share none or their server keeps no such field.
    pub async fn profile_time_zone(&self, user_id: String) -> Result<Option<String>, CoreError> {
        use matrix_sdk::ruma::{
            UserId,
            profile::{ProfileFieldName, ProfileFieldValue},
        };
        self.ensure_open()?;
        let user = UserId::parse(user_id.as_str())
            .map_err(|_| CoreError::invalid("Choose a valid Matrix user."))?;
        match self
            .client
            .account()
            .fetch_profile_field_of(user, ProfileFieldName::TimeZone)
            .await
        {
            Ok(Some(ProfileFieldValue::TimeZone(zone))) if zone_name(&zone) => Ok(Some(zone)),
            Ok(_) => Ok(None),
            Err(error) if no_profile_field(&error) => Ok(None),
            Err(error) => Err(account_error("read this person's time zone", &error)),
        }
    }

    /// Shares [zone] as this account's time zone, or with none, stops sharing
    /// one.
    pub async fn set_profile_time_zone(&self, zone: Option<String>) -> Result<(), CoreError> {
        use matrix_sdk::ruma::{
            api::error::ErrorKind,
            profile::{ProfileFieldName, ProfileFieldValue},
        };
        self.ensure_open()?;
        let account = self.client.account();
        let result = match zone {
            Some(zone) => {
                if !zone_name(&zone) {
                    return Err(CoreError::invalid(
                        "This device's time zone has no name to share.",
                    ));
                }
                account
                    .set_profile_field(ProfileFieldValue::TimeZone(zone))
                    .await
            }
            None => match account
                .delete_profile_field(ProfileFieldName::TimeZone)
                .await
            {
                Err(error) if no_profile_field(&error) => Ok(()),
                other => other,
            },
        };
        result.map_err(|error| match error.client_api_error_kind() {
            Some(ErrorKind::Unrecognized) => CoreError::new(
                CoreErrorKind::InvalidInput,
                "This account's server does not keep time zones on profiles.",
                false,
            ),
            _ => account_error("update your shared time zone", &error),
        })
    }

    /// Whether this account tells its server it is online while Bloat syncs.
    /// Off, as every session starts, each sync says offline, so people who
    /// share a room see neither an online state nor a last-active time from
    /// this device. The change is also sent at once, best effort: every sync
    /// carries it from now on anyway.
    pub async fn set_share_presence(&self, share: bool) -> Result<(), CoreError> {
        use matrix_sdk::ruma::presence::PresenceState;
        self.ensure_open()?;
        let presence = if share {
            PresenceState::Online
        } else {
            PresenceState::Offline
        };
        let _ = self.client.set_presence(presence, None, true).await;
        Ok(())
    }
}

#[cfg(test)]
#[test]
fn zone_names_are_iana_names_only() {
    for name in [
        "Europe/Berlin",
        "America/Argentina/Buenos_Aires",
        "UTC",
        "Etc/GMT+5",
        "America/Port-au-Prince",
    ] {
        assert!(zone_name(name), "{name}");
    }
    for name in [
        "",
        "/etc/passwd",
        "Europe/../Berlin",
        "Europe//Berlin",
        "Europe/Berlin/",
        "Zone Name",
        "Europe/Berlin\n",
        &"A".repeat(65),
    ] {
        assert!(!zone_name(name), "{name:?}");
    }
}
