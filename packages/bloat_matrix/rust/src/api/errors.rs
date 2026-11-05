//! Translate SDK failures without exposing response bodies, credentials or paths.
use matrix_sdk::{ClientBuildError, Error, HttpError, ruma::api::error::ErrorKind};

use super::types::{CoreError, CoreErrorKind};

pub(super) fn http_is_retryable(error: &HttpError) -> bool {
    match error {
        HttpError::Cached(error) => http_is_retryable(error),
        HttpError::Reqwest(error) => {
            !error.is_builder() && !error.is_redirect() && !error.is_decode()
        }
        HttpError::Api(_) => error.as_client_api_error().is_some_and(|error| {
            error.status_code.as_u16() == 429
                || error.status_code.is_server_error()
                || matches!(error.error_kind(), Some(ErrorKind::LimitExceeded(_)))
        }),
        _ => false,
    }
}

pub(super) fn password_login_error(error: &Error) -> CoreError {
    match error {
        Error::Http(error) => password_login_http_error(error),
        Error::Timeout => login_network_error(),
        // LoginBuilder::send also activates local state and crypto after a
        // successful HTTP response. This includes nested OlmError::Store and
        // local JSON/IO failures, not just direct StateStore/CryptoStore errors.
        // A failure here must not imply that the password was rejected.
        _ => CoreError::new(
            CoreErrorKind::Storage,
            "Could not initialize secure local account data. Check available disk space and permissions before trying again.",
            false,
        ),
    }
}

fn login_network_error() -> CoreError {
    CoreError::new(
        CoreErrorKind::Network,
        "The homeserver could not complete sign-in. Check your connection and try again.",
        true,
    )
}

fn password_login_http_error(error: &HttpError) -> CoreError {
    if let HttpError::Cached(error) = error {
        return password_login_http_error(error);
    }
    if let Some(response) = error.as_client_api_error() {
        if response.status_code.as_u16() == 429
            || matches!(response.error_kind(), Some(ErrorKind::LimitExceeded(_)))
        {
            return CoreError::new(
                CoreErrorKind::Network,
                "Too many sign-in attempts. Wait a moment before trying again.",
                true,
            );
        }
        // A temporary server failure must remain retryable even if its body
        // contains an authentication or input error code.
        if http_is_retryable(error) {
            return login_network_error();
        }
        if matches!(response.error_kind(), Some(ErrorKind::UserDeactivated)) {
            return CoreError::new(
                CoreErrorKind::Authentication,
                "This account is deactivated. Contact the homeserver administrator.",
                false,
            );
        }
        if matches!(
            response.error_kind(),
            Some(ErrorKind::Forbidden | ErrorKind::Unauthorized)
        ) || matches!(response.status_code.as_u16(), 401 | 403)
        {
            // This is an anonymous sign-in attempt, not evidence that an
            // existing saved session has expired.
            return CoreError::new(
                CoreErrorKind::Authentication,
                "The homeserver rejected password sign-in. Check your username and password, and whether password sign-in is allowed.",
                false,
            );
        }
        if matches!(
            response.error_kind(),
            Some(ErrorKind::InvalidParam | ErrorKind::BadJson | ErrorKind::NotJson)
        ) {
            return CoreError::new(
                CoreErrorKind::InvalidInput,
                "The homeserver rejected the sign-in request. Check your homeserver address and account details.",
                false,
            );
        }
    }
    if http_is_retryable(error) {
        return login_network_error();
    }
    CoreError::new(
        CoreErrorKind::Network,
        "The homeserver returned an invalid or unsupported sign-in response. Check the homeserver address or contact its administrator.",
        false,
    )
}

pub(super) fn client_build_error(error: ClientBuildError) -> CoreError {
    match error {
        ClientBuildError::Http(error) => client_discovery_error(&error),
        ClientBuildError::AutoDiscovery(error) => client_discovery_error(&HttpError::Api(error)),
        ClientBuildError::SqliteStore(_) => CoreError::new(
            CoreErrorKind::Storage,
            "Could not open secure local account storage. Check available disk space and permissions. Your existing local data has been preserved.",
            false,
        ),
        _ => CoreError::new(
            CoreErrorKind::InvalidInput,
            "Could not configure the homeserver. Check its address and supported sign-in methods.",
            false,
        ),
    }
}

fn client_discovery_error(error: &HttpError) -> CoreError {
    let retryable = http_is_retryable(error);
    CoreError::new(
        CoreErrorKind::Network,
        if retryable {
            "Could not discover the homeserver. Check your connection and try again."
        } else {
            "Could not discover a valid Matrix homeserver. Check its address or contact its administrator."
        },
        retryable,
    )
}
