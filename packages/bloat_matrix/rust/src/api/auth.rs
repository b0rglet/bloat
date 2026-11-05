use std::sync::atomic::{AtomicBool, Ordering};

use matrix_sdk::{
    Client,
    authentication::{
        AuthSession,
        matrix::MatrixSession,
        oauth::{ClientId, CsrfToken, OAuthSession, UserSession, error::OAuthDiscoveryError},
    },
    ruma::serde::Raw,
};
use serde::{Deserialize, Serialize};
use url::Url;
use zeroize::Zeroizing;

use super::runtime_value::RuntimeValue;
use super::{
    session::{ChatSession, build_client},
    types::*,
};

// Must match the app's registered URL scheme and native browser callback.
pub const AUTH_CALLBACK: &str = "dev.slopbot.bloat:/auth/callback";

// Only the resulting string crosses the bridge, exclusively for OS keychain storage.
#[derive(Serialize, Deserialize)]
#[serde(tag = "kind", content = "session")]
enum SavedAuth {
    Matrix(MatrixSession),
    OAuth {
        client_id: String,
        user: UserSession,
    },
}

pub(super) fn record(client: &Client) -> Result<SessionRecord, CoreError> {
    let session = client.session().ok_or_else(auth_error)?;
    let meta = session.meta().clone();
    let saved = match session {
        AuthSession::Matrix(session) => SavedAuth::Matrix(session),
        AuthSession::OAuth(session) => SavedAuth::OAuth {
            client_id: session.client_id.to_string(),
            user: session.user,
        },
        _ => return Err(auth_error()),
    };
    let session_json = serde_json::to_string(&saved).map_err(|_| auth_error())?;
    Ok(SessionRecord {
        homeserver: client.homeserver().to_string(),
        user_id: meta.user_id.to_string(),
        device_id: meta.device_id.to_string(),
        session_json,
    })
}

pub(super) fn decode_session(value: &str) -> Result<AuthSession, CoreError> {
    // Inspect field names without allocating another tree of credential values.
    // A tagged-but-invalid record must never fall back to the legacy format.
    let fields: std::collections::HashMap<String, serde::de::IgnoredAny> =
        serde_json::from_str(value).map_err(|_| auth_error())?;
    if !fields.contains_key("kind") {
        return serde_json::from_str::<MatrixSession>(value)
            .map(AuthSession::Matrix)
            .map_err(|_| auth_error());
    }
    let saved = serde_json::from_str::<SavedAuth>(value).map_err(|_| auth_error())?;
    match saved {
        SavedAuth::Matrix(session) => Ok(AuthSession::Matrix(session)),
        SavedAuth::OAuth { client_id, user } => Ok(AuthSession::OAuth(Box::new(OAuthSession {
            client_id: ClientId::new(client_id),
            user,
        }))),
    }
}

fn auth_error() -> CoreError {
    CoreError::new(
        CoreErrorKind::Authentication,
        "Could not read the account session. Your local data has been preserved.",
        false,
    )
}

fn discovery_http_is_retryable(error: &matrix_sdk::HttpError) -> bool {
    match error {
        matrix_sdk::HttpError::Cached(error) => discovery_http_is_retryable(error),
        matrix_sdk::HttpError::Reqwest(error) => {
            !error.is_builder() && !error.is_redirect() && !error.is_decode()
        }
        matrix_sdk::HttpError::Api(_) => error.as_client_api_error().is_some_and(|error| {
            error.status_code.as_u16() == 429
                || error.status_code.is_server_error()
                || matches!(
                    error.error_kind(),
                    Some(matrix_sdk::ruma::api::error::ErrorKind::LimitExceeded(_))
                )
        }),
        _ => false,
    }
}

fn discovery_error(error: &OAuthDiscoveryError) -> CoreError {
    if matches!(error, OAuthDiscoveryError::Http(error) if discovery_http_is_retryable(error)) {
        CoreError::new(
            CoreErrorKind::Network,
            "Could not load the homeserver's browser sign-in configuration. Check your connection and try again.",
            true,
        )
    } else {
        // Do not expose server response bodies or treat invalid/insecure
        // metadata as permission to use a different authentication flow.
        CoreError::new(
            CoreErrorKind::Authentication,
            "The homeserver's browser sign-in configuration could not be validated. Check the homeserver address or contact its administrator.",
            false,
        )
    }
}

fn parse_callback(value: &str) -> Result<Url, CoreError> {
    let invalid = || {
        CoreError::new(
            CoreErrorKind::Authentication,
            "The browser returned an invalid sign-in callback. Start a new sign-in attempt.",
            false,
        )
    };
    let mut callback = Url::parse(value).map_err(|_| invalid())?;
    // MAS can append an empty fragment to a native redirect. It carries no
    // response data; nonempty fragments must still fail the exact route check.
    if callback.fragment() == Some("") {
        callback.set_fragment(None);
    }
    let mut base = callback.clone();
    base.set_query(None);
    if base.as_str() != AUTH_CALLBACK {
        return Err(invalid());
    }
    Ok(callback)
}

fn validate_legacy_state(callback: &Url, expected: &CsrfToken) -> Result<(), CoreError> {
    let states: Vec<_> = callback
        .query_pairs()
        .filter(|(key, _)| key == "bloat_state")
        .collect();
    if states.len() != 1 || states[0].1.as_ref() != expected.secret() {
        return Err(CoreError::new(
            CoreErrorKind::Authentication,
            "This browser callback belongs to another sign-in attempt. Start a new attempt.",
            false,
        ));
    }
    Ok(())
}

pub struct BrowserSignIn {
    client: RuntimeValue<Client>,
    url: String,
    state: Option<CsrfToken>,
    legacy_state: Option<CsrfToken>,
    completed: AtomicBool,
}

impl BrowserSignIn {
    pub async fn begin(
        homeserver: String,
        data_path: String,
        store_secret: String,
        client_id: Option<String>,
    ) -> Result<Self, CoreError> {
        let store_secret = Zeroizing::new(store_secret);
        let client = build_client(&homeserver, &data_path, &store_secret, true).await?;
        let callback = Url::parse(AUTH_CALLBACK).expect("constant callback URL");
        let supports_oauth = match client.oauth().server_metadata().await {
            Ok(_) => true,
            Err(OAuthDiscoveryError::NotSupported) => false,
            Err(error) => return Err(discovery_error(&error)),
        };
        if supports_oauth {
            if let Some(id) = client_id.filter(|id| !id.trim().is_empty()) {
                client
                    .oauth()
                    .restore_registered_client(ClientId::new(id.trim().to_owned()));
            }
            // No fictitious public home page is supplied for this private app.
            // Servers requiring pre-registration can provide their client ID.
            let metadata = Raw::from_json_string(
                serde_json::json!({
                    "application_type": "native", "client_name": "Bloat",
                    "redirect_uris": [AUTH_CALLBACK], "response_types": ["code"],
                    "grant_types": ["authorization_code", "refresh_token"],
                    "token_endpoint_auth_method": "none"
                })
                .to_string(),
            )
            .map_err(|_| auth_error())?;
            let auth = client.oauth().login(callback, None, Some(metadata.into()), None)
                .build().await.map_err(|_| CoreError::new(CoreErrorKind::Authentication,
                    "Could not prepare browser sign-in. If your server requires a registered client, enter its client ID in Advanced settings.", true))?;
            Ok(Self {
                client: RuntimeValue::new(client),
                url: auth.url.to_string(),
                state: Some(auth.state),
                legacy_state: None,
                completed: AtomicBool::new(false),
            })
        } else {
            let flows = client
                .matrix_auth()
                .get_login_types()
                .await
                .map_err(|_| auth_error())?;
            let supports_sso = flows.flows.iter().any(|flow| {
                serde_json::to_value(flow)
                    .ok()
                    .is_some_and(|value| value["type"] == "m.login.sso")
            });
            if !supports_sso {
                return Err(CoreError::new(
                    CoreErrorKind::Authentication,
                    "This homeserver does not offer browser sign-in. Use password sign-in instead.",
                    false,
                ));
            }
            let legacy_state = CsrfToken::new_random();
            let mut callback = callback;
            callback
                .query_pairs_mut()
                .append_pair("bloat_state", legacy_state.secret());
            let url = client
                .matrix_auth()
                .get_sso_login_url(callback.as_str(), None)
                .await
                .map_err(|_| auth_error())?;
            Ok(Self {
                client: RuntimeValue::new(client),
                url,
                state: None,
                legacy_state: Some(legacy_state),
                completed: AtomicBool::new(false),
            })
        }
    }

    pub fn authorization_url(&self) -> String {
        self.url.clone()
    }

    pub async fn finish(&self, callback_url: String) -> Result<ChatSession, CoreError> {
        let callback_url = Zeroizing::new(callback_url);
        let callback = parse_callback(&callback_url)?;
        if let Some(expected) = &self.legacy_state {
            validate_legacy_state(&callback, expected)?;
        }
        if self.completed.swap(true, Ordering::SeqCst) {
            return Err(CoreError::new(
                CoreErrorKind::Authentication,
                "This sign-in callback is invalid or has already been used.",
                false,
            ));
        }
        if self.state.is_some() {
            self.client
                .oauth()
                .finish_login(callback.into())
                .await
                .map_err(|_| {
                    CoreError::new(
                        CoreErrorKind::Authentication,
                        "Browser sign-in could not be completed. Start a new sign-in attempt.",
                        false,
                    )
                })?;
        } else {
            self.client
                .matrix_auth()
                .login_with_sso_callback(callback.into())
                .map_err(|_| auth_error())?
                .initial_device_display_name("Bloat desktop")
                .request_refresh_token()
                .send()
                .await
                .map_err(|_| auth_error())?;
        }
        ChatSession::from_client(self.client.clone()).await
    }

    pub async fn cancel(&self) {
        if !self.completed.swap(true, Ordering::SeqCst)
            && let Some(state) = &self.state
        {
            self.client.oauth().abort_login(state).await;
        }
    }
}

#[cfg(test)]
mod discovery_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn callback_requires_the_exact_application_path() {
        assert!(
            parse_callback("dev.slopbot.bloat:/auth/callback?code=disposable&state=test").is_ok()
        );
        for invalid in [
            "https://example.test/auth/callback?code=test",
            "dev.slopbot.bloat://auth/callback",
            "dev.slopbot.bloat:/auth/other",
            "dev.slopbot.bloat:/auth/callback#code=test",
        ] {
            assert!(parse_callback(invalid).is_err());
        }
    }

    #[test]
    fn oauth_callback_accepts_an_empty_fragment_without_weakening_the_route() {
        let callback =
            parse_callback("dev.slopbot.bloat:/auth/callback?code=disposable&state=test#")
                .expect("authorization servers may append an empty fragment");
        assert_eq!(callback.fragment(), None);
        assert_eq!(callback.query(), Some("code=disposable&state=test"));
        assert!(
            parse_callback("dev.slopbot.bloat:/auth/callback?state=test#code=disposable").is_err()
        );
    }

    #[test]
    fn oauth_records_keep_registration_and_rotated_tokens() {
        let value = serde_json::json!({"kind": "OAuth", "session": {
            "client_id": "private-local-client", "user": {
                "user_id": "@a:localhost", "device_id": "DEVICE",
                "access_token": "disposable-access", "refresh_token": "disposable-refresh"
            }
        }});
        let AuthSession::OAuth(session) = decode_session(&value.to_string()).unwrap() else {
            panic!("wrong auth type")
        };
        assert_eq!(session.client_id.as_str(), "private-local-client");
        assert!(session.user.tokens.refresh_token.is_some());
        assert!(decode_session(r#"{"kind":"unknown","session":{}}"#).is_err());
    }

    #[test]
    fn legacy_sso_callbacks_require_exactly_one_matching_attempt() {
        let state = CsrfToken::new_random();
        let mut good = Url::parse(AUTH_CALLBACK).unwrap();
        good.query_pairs_mut()
            .append_pair("loginToken", "disposable")
            .append_pair("bloat_state", state.secret());
        assert!(validate_legacy_state(&good, &state).is_ok());
        assert!(validate_legacy_state(&good, &CsrfToken::new_random()).is_err());
        good.query_pairs_mut()
            .append_pair("bloat_state", state.secret());
        assert!(validate_legacy_state(&good, &state).is_err());
        assert!(validate_legacy_state(&Url::parse(AUTH_CALLBACK).unwrap(), &state).is_err());
    }

    #[test]
    fn invalid_tagged_sessions_cannot_fall_back_to_legacy_auth() {
        for kind in [serde_json::Value::Null, serde_json::json!("unknown")] {
            let value = serde_json::json!({"kind":kind,"user_id":"@a:localhost", "device_id":"DEVICE", "access_token":"disposable"});
            assert!(decode_session(&value.to_string()).is_err());
        }
    }

    #[test]
    fn old_password_sessions_remain_readable() {
        let old = serde_json::json!({ "user_id": "@a:localhost", "device_id": "DEVICE",
            "access_token": "disposable-test-token" });
        assert!(matches!(
            decode_session(&old.to_string()),
            Ok(AuthSession::Matrix(_))
        ));
    }
}
