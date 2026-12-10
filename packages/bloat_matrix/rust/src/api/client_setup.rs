//! Secure SDK client construction and validation of existing encrypted stores.
use std::{path::Path, time::Duration};

use matrix_sdk::{Client, config::RequestConfig};
use url::Url;

use super::types::{CoreError, CoreErrorKind};

/// Restore must not let SQLite silently create replacement crypto keys for an
/// existing device. These are the pinned SDK's durable store names; disposable
/// event/media caches can be rebuilt, but the state and crypto stores cannot.
pub(super) fn validate_restore_store(path: &Path) -> Result<(), CoreError> {
    use std::io::Read;
    let missing = || {
        CoreError::new(
            CoreErrorKind::Storage,
            "This account's local encryption store is missing or incomplete. Restore its backup or sign in as a new device; the saved device has not been recreated.",
            false,
        )
    };
    for name in ["matrix-sdk-state.sqlite3", "matrix-sdk-crypto.sqlite3"] {
        let file = path.join(name);
        let metadata = std::fs::symlink_metadata(&file).map_err(|_| missing())?;
        if !metadata.is_file() || metadata.len() < 100 {
            return Err(missing());
        }
        let mut header = [0u8; 16];
        std::fs::File::open(file)
            .and_then(|mut f| f.read_exact(&mut header))
            .map_err(|_| missing())?;
        if &header != b"SQLite format 3\0" {
            return Err(missing());
        }
    }
    Ok(())
}

/// Opening the store does not initialize an Olm machine or create an account.
/// A SQLite header alone cannot distinguish a complete backup from an empty
/// database. Check the encrypted SDK account before restore can generate keys.
pub(super) async fn validate_restore_account(
    path: &Path,
    secret: &str,
    expected: &matrix_sdk::SessionMeta,
) -> Result<(), CoreError> {
    use matrix_sdk_crypto::store::CryptoStore;

    let invalid = || {
        CoreError::new(
            CoreErrorKind::Storage,
            "This account's local encryption identity is missing, unreadable, or does not match the saved device. Restore its backup or sign in as a new device; the saved device has not been recreated.",
            false,
        )
    };
    let store = matrix_sdk::SqliteCryptoStore::open(path, Some(secret))
        .await
        .map_err(|_| invalid())?;
    let account = store.load_account().await;
    let closed = store.close().await;
    let account = account.map_err(|_| invalid())?.ok_or_else(invalid)?;
    closed.map_err(|_| invalid())?;
    if account.user_id() != expected.user_id || account.device_id() != expected.device_id {
        return Err(invalid());
    }
    Ok(())
}

pub(super) fn normalize_homeserver(input: &str) -> Result<Url, CoreError> {
    let trimmed = input.trim();
    let value = if trimmed.contains("://") {
        trimmed.to_owned()
    } else {
        format!("https://{trimmed}")
    };
    let url = Url::parse(&value).map_err(|_| {
        CoreError::new(
            CoreErrorKind::InvalidInput,
            "Enter a valid homeserver URL.",
            false,
        )
    })?;
    let loopback = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    if url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || !(url.scheme() == "https" || (url.scheme() == "http" && loopback))
    {
        return Err(CoreError::new(
            CoreErrorKind::InvalidInput,
            "Use an HTTPS homeserver URL. HTTP is supported only for a local test server.",
            false,
        ));
    }
    Ok(url)
}

pub(super) fn is_loopback_url(url: &Url) -> bool {
    match url.host() {
        Some(url::Host::Domain("localhost")) => true,
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        _ => false,
    }
}

pub(super) fn permits_redirect(first: &Url, next: &Url) -> bool {
    first.origin() == next.origin()
        && (first.scheme() == "https" || first.scheme() == "http" && is_loopback_url(first))
}

/// Account and media transports share trust and transport requirements. Their
/// redirect policies and request budgets remain specific to each operation.
pub(super) fn transport_client_builder(
    homeserver: &Url,
    certificates: Option<Vec<reqwest::Certificate>>,
) -> reqwest::ClientBuilder {
    let mut builder = reqwest::Client::builder()
        .user_agent("matrix-rust-sdk")
        .min_tls_version(reqwest::tls::Version::TLS_1_2)
        .https_only(!is_loopback_url(homeserver));
    if let Some(certificates) = certificates {
        builder = builder.tls_certs_merge(certificates);
    }
    builder
}

pub(super) fn authentication_http_client(
    homeserver: &Url,
    certificates: Option<Vec<reqwest::Certificate>>,
) -> Result<reqwest::Client, CoreError> {
    let policy = reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 10 {
            return attempt.error("Too many redirects");
        }
        if attempt
            .previous()
            .first()
            .is_some_and(|first| permits_redirect(first, attempt.url()))
        {
            attempt.follow()
        } else {
            // Header stripping alone does not protect a replayed password or
            // refresh-token body on 307/308. Discovery may advertise another
            // HTTPS server explicitly, but an HTTP redirect cannot move secrets.
            attempt.error("A redirect changed the request origin or transport")
        }
    });
    transport_client_builder(homeserver, certificates)
        .timeout(Duration::from_secs(30))
        .redirect(policy)
        .build()
        .map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not configure secure account transport.",
                false,
            )
        })
}

// Opt-in root for the disposable loopback OAuth TLS fixture. This does not
// change OS trust or disable certificate/hostname verification.
#[cfg(not(any(test, feature = "fixture-diagnostics")))]
pub(super) fn configured_test_certificates(
    _homeserver: &Url,
) -> Result<Option<Vec<reqwest::Certificate>>, CoreError> {
    Ok(None)
}

#[cfg(any(test, feature = "fixture-diagnostics"))]
pub(super) fn configured_test_certificates(
    homeserver: &Url,
) -> Result<Option<Vec<reqwest::Certificate>>, CoreError> {
    if !is_loopback_url(homeserver) {
        return Ok(None);
    }
    let path = std::env::var_os("BLOAT_MATRIX_TEST_CA");
    local_test_certificates(homeserver, path.as_deref().map(Path::new))
}

#[cfg(any(test, feature = "fixture-diagnostics"))]
pub(super) fn local_test_certificates(
    homeserver: &Url,
    path: Option<&Path>,
) -> Result<Option<Vec<reqwest::Certificate>>, CoreError> {
    use std::io::Read;
    let Some(path) = path else { return Ok(None) };
    if !is_loopback_url(homeserver) {
        return Err(CoreError::new(
            CoreErrorKind::InvalidInput,
            "The local test CA is supported only with a loopback homeserver.",
            false,
        ));
    }
    let invalid = || {
        CoreError::new(
            CoreErrorKind::Storage,
            "Could not read a valid local test CA certificate.",
            false,
        )
    };
    let mut bytes = Vec::new();
    std::fs::File::open(path)
        .map_err(|_| invalid())?
        .take(1_048_577)
        .read_to_end(&mut bytes)
        .map_err(|_| invalid())?;
    if bytes.len() > 1_048_576 {
        return Err(invalid());
    }
    let certificates = reqwest::Certificate::from_pem_bundle(&bytes).map_err(|_| invalid())?;
    if certificates.is_empty() {
        return Err(invalid());
    }
    Ok(Some(certificates))
}

pub(super) async fn build_client(
    homeserver: &str,
    data_path: &str,
    store_secret: &str,
    discover: bool,
) -> Result<Client, CoreError> {
    let url = normalize_homeserver(homeserver)?;
    if store_secret.len() < 32 {
        return Err(CoreError::new(
            CoreErrorKind::Storage,
            "A secure local store key is required.",
            false,
        ));
    }
    let path = Path::new(data_path);
    std::fs::create_dir_all(path).map_err(|_| {
        CoreError::new(
            CoreErrorKind::Storage,
            "Could not create the local account store.",
            false,
        )
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not protect the local account store.",
                false,
            )
        })?;
    }
    let test_roots = configured_test_certificates(&url)?;
    let loopback_trust = test_roots.is_some();
    let http_client = authentication_http_client(&url, test_roots.clone())?;
    let media_fetcher = super::media::BoundedMediaFetcher::new(&url, test_roots)?;
    let builder = if discover {
        Client::builder().server_name_or_homeserver_url(url.as_str())
    } else {
        Client::builder().homeserver_url(url)
    };
    let client = builder
        .http_client(http_client)
        // Keep the validated discovery destination. A login response must not
        // replace it before SDK initialization sends authenticated requests.
        .respect_login_well_known(false)
        // Do not share with unsigned devices, including devices added by an
        // account's homeserver. Compatibility never silently downgrades trust.
        .with_room_key_recipient_strategy(matrix_sdk_crypto::CollectStrategy::IdentityBasedStrategy)
        // Thread caches must ingest sync/decryption updates as well as local
        // echoes. Classic sync does not use experimental thread subscriptions.
        .with_threading_support(matrix_sdk::ThreadingSupport::Enabled {
            with_subscriptions: false,
        })
        .media_fetcher(media_fetcher)
        .handle_refresh_tokens()
        // Return persistent failures to the sync owner/send queue. The SDK's
        // default unlimited HTTP retries can otherwise hide offline state forever.
        .request_config(RequestConfig::short_retry().max_retry_time(Duration::from_secs(8)))
        .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
            auto_enable_cross_signing: false,
            auto_enable_backups: false,
            backup_download_strategy:
                matrix_sdk::encryption::BackupDownloadStrategy::AfterDecryptionFailure,
        })
        .sqlite_store(path, Some(store_secret))
        .build()
        .await
        .map_err(super::errors::client_build_error)?;
    // Syncs do not mark the account online unless the user chooses to share
    // that (`ChatSession::set_share_presence`). Only set, not sent, so this
    // cannot fail.
    let _ = client
        .set_presence(
            matrix_sdk::ruma::presence::PresenceState::Offline,
            None,
            false,
        )
        .await;
    // Restore the normal policy on every process start, including after an
    // explicit cleanup was interrupted while using a temporary zero quota.
    client
        .media()
        .set_media_retention_policy(
            matrix_sdk::media::MediaRetentionPolicy::new()
                .with_max_cache_size(Some(256 * 1024 * 1024))
                .with_cleanup_frequency(Some(Duration::from_secs(3600))),
        )
        .await
        .map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not configure encrypted media storage.",
                true,
            )
        })?;
    normalize_homeserver(client.homeserver().as_str())?;
    if loopback_trust && !is_loopback_url(&client.homeserver()) {
        return Err(CoreError::invalid(
            "A fixture CA requires a loopback homeserver after discovery.",
        ));
    }
    Ok(client)
}
