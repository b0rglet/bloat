//! Finding the homeserver's LiveKit service and getting a LiveKit token from
//! it, as MSC4195 describes: the client proves who it is with a Matrix OpenID
//! token, and the MatrixRTC authorization service (lk-jwt-service) checks it
//! with the homeserver and returns the SFU's URL and a token for the room.
//!
//! Bloat sends state-event memberships, so it uses the service's `/sfu/get`,
//! which names the LiveKit participant `@user:server:DEVICE` as Element Call
//! expects for them. (`/get_token` belongs to the MSC4143 sticky-event form
//! and names participants by a hash.)

use std::time::Duration;

use matrix_sdk::{
    Client,
    ruma::api::client::{account::request_openid_token, rtc::RtcTransport},
};
use serde::Deserialize;
use serde_json::json;
use url::Url;

use crate::api::types::{CoreError, CoreErrorKind};

/// The LiveKit authorization service the homeserver advertises.
pub(crate) struct LiveKitService {
    /// Exactly as advertised: memberships name it, and other clients compare
    /// it with their own as a string.
    pub(crate) advertised: String,
    pub(crate) url: Url,
}

/// The LiveKit authorization service the homeserver advertises.
pub(crate) async fn livekit_service(client: &Client) -> Result<LiveKitService, CoreError> {
    let transports = client
        .discover_rtc_transports()
        .await
        .map_err(|error| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not look up this server's call service.",
                super::super::errors::http_is_retryable(&error),
            )
        })?
        .unwrap_or_default();
    let url = transports
        .iter()
        .find_map(|transport| match transport {
            RtcTransport::LiveKit(livekit) => Some(livekit.service_url.clone()),
            _ => None,
        })
        .ok_or_else(|| {
            CoreError::new(
                CoreErrorKind::InvalidInput,
                "This server does not offer calls.",
                false,
            )
        })?;
    Ok(LiveKitService {
        url: service_url(&url)?,
        advertised: url,
    })
}

/// A service URL Bloat may send an OpenID token to: HTTPS, or HTTP on this
/// machine for local servers.
pub(crate) fn service_url(raw: &str) -> Result<Url, CoreError> {
    let invalid = || {
        CoreError::new(
            CoreErrorKind::InvalidInput,
            "This server's call service address is not usable.",
            false,
        )
    };
    let url = Url::parse(raw).map_err(|_| invalid())?;
    let secure = url.scheme() == "https"
        || url.scheme() == "http" && super::super::client_setup::is_loopback_url(&url);
    if !secure || url.cannot_be_a_base() || !url.username().is_empty() || url.password().is_some() {
        return Err(invalid());
    }
    Ok(url)
}

/// What the authorization service grants: where the SFU is and the token for
/// this device in the call's LiveKit room.
#[derive(Clone, Deserialize)]
pub(crate) struct SfuGrant {
    pub(crate) url: String,
    pub(crate) jwt: String,
}

impl std::fmt::Debug for SfuGrant {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SfuGrant")
            .field("url", &self.url)
            .finish_non_exhaustive()
    }
}

/// The largest grant reply read.
const MAX_GRANT_BYTES: usize = 64 * 1024;

fn http() -> Result<reqwest::Client, CoreError> {
    reqwest::Client::builder()
        .user_agent("Bloat")
        .min_tls_version(reqwest::tls::Version::TLS_1_2)
        // The request carries an OpenID token: never replay it elsewhere.
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(20))
        .build()
        .map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not prepare the call service request.",
                false,
            )
        })
}

/// Asks the authorization service at `service` for this device's LiveKit
/// token for `room_id`'s call.
pub(crate) async fn request_grant(
    client: &Client,
    service: &Url,
    room_id: &str,
) -> Result<SfuGrant, CoreError> {
    let user_id = client
        .user_id()
        .ok_or_else(|| {
            CoreError::new(
                CoreErrorKind::SessionExpired,
                "Sign in again to join calls.",
                false,
            )
        })?
        .to_owned();
    let device_id = client
        .device_id()
        .ok_or_else(|| {
            CoreError::new(
                CoreErrorKind::SessionExpired,
                "Sign in again to join calls.",
                false,
            )
        })?
        .to_owned();
    let token = client
        .send(request_openid_token::v3::Request::new(user_id.clone()))
        .await
        .map_err(|error| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not prove your identity to the call service.",
                super::super::errors::http_is_retryable(&error),
            )
        })?;
    let body = json!({
        "room": room_id,
        "openid_token": {
            "access_token": token.access_token,
            "token_type": token.token_type.as_str(),
            "matrix_server_name": token.matrix_server_name.as_str(),
            "expires_in": token.expires_in.as_secs(),
        },
        "device_id": device_id.as_str(),
    });
    let mut endpoint = service.clone();
    endpoint
        .path_segments_mut()
        .map_err(|_| CoreError::invalid("This server's call service address is not usable."))?
        .pop_if_empty()
        .extend(["sfu", "get"]);
    let response = http()?
        .post(endpoint)
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .body(body.to_string())
        .send()
        .await
        .map_err(|error| {
            CoreError::new(
                CoreErrorKind::Network,
                "The call service could not be reached.",
                !error.is_builder(),
            )
        })?;
    let status = response.status();
    if !status.is_success() {
        return Err(CoreError::new(
            if status == reqwest::StatusCode::UNAUTHORIZED
                || status == reqwest::StatusCode::FORBIDDEN
            {
                CoreErrorKind::Authentication
            } else {
                CoreErrorKind::Network
            },
            "The call service refused to let this device join.",
            status.is_server_error() || status == reqwest::StatusCode::TOO_MANY_REQUESTS,
        ));
    }
    let unreadable = || {
        CoreError::new(
            CoreErrorKind::Network,
            "The call service sent an unreadable reply.",
            true,
        )
    };
    // A grant is a URL and a token: a few kilobytes at most.
    let mut response = response;
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| unreadable())? {
        if bytes.len() + chunk.len() > MAX_GRANT_BYTES {
            return Err(unreadable());
        }
        bytes.extend_from_slice(&chunk);
    }
    let grant: SfuGrant = serde_json::from_slice(&bytes).map_err(|_| unreadable())?;
    let sfu = Url::parse(&grant.url).map_err(|_| {
        CoreError::new(
            CoreErrorKind::Network,
            "The call service named an unusable media server.",
            false,
        )
    })?;
    let secure = sfu.scheme() == "wss"
        || sfu.scheme() == "ws" && super::super::client_setup::is_loopback_url(&sfu);
    if !secure {
        return Err(CoreError::new(
            CoreErrorKind::Network,
            "The call service named an insecure media server.",
            false,
        ));
    }
    Ok(grant)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn service_urls_must_be_https_or_local() {
        assert!(service_url("https://lk.example.org/livekit/jwt").is_ok());
        assert!(service_url("http://127.0.0.1:8080").is_ok());
        assert!(service_url("http://[::1]:8080").is_ok());
        assert!(service_url("http://lk.example.org").is_err());
        assert!(service_url("https://user:pw@lk.example.org").is_err());
        assert!(service_url("mailto:x@example.org").is_err());
    }

    #[test]
    fn grants_do_not_print_their_token() {
        let grant = SfuGrant {
            url: "wss://sfu".to_owned(),
            jwt: "secret".to_owned(),
        };
        assert!(!format!("{grant:?}").contains("secret"));
    }
}
