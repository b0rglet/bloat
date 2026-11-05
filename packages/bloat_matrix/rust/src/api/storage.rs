//! Media cache maintenance delegates retention and upload protection to the SDK.
use super::{session::ChatSession, types::*};

fn storage_error() -> CoreError {
    CoreError::new(
        CoreErrorKind::Storage,
        "Could not maintain cached media. Your messages, keys and queued uploads have been kept.",
        true,
    )
}
impl ChatSession {
    pub async fn media_storage_usage(&self) -> Result<MediaStorageUsage, CoreError> {
        self.ensure_open()?;
        let size = self
            .client
            .media_store()
            .lock()
            .await
            .map_err(|_| storage_error())?
            .get_size()
            .await
            .map_err(|_| storage_error())?;
        Ok(MediaStorageUsage {
            bytes: size.unwrap_or(0) as u64,
            known: size.is_some(),
        })
    }
    pub async fn clear_downloaded_media(&self) -> Result<MediaStorageUsage, CoreError> {
        self.ensure_open()?;
        let client = (*self.client).clone();
        // Once cleanup starts it must restore the retention policy even if its
        // FFI caller cancels or the view closes. The SDK's exclusive media lock
        // serializes uploads/downloads, and its Yes retention flag protects
        // files owned by pending send-queue operations.
        tokio::spawn(async move {
            let store = client
                .media_store()
                .lock()
                .await
                .map_err(|_| storage_error())?;
            let original = store.media_retention_policy();
            store
                .set_media_retention_policy(original.with_max_cache_size(Some(0)))
                .await
                .map_err(|_| storage_error())?;
            let result = store.clean().await;
            let restored = store.set_media_retention_policy(original).await;
            restored.map_err(|_| storage_error())?;
            result.map_err(|_| storage_error())?;
            let size = store.get_size().await.map_err(|_| storage_error())?;
            Ok(MediaStorageUsage {
                bytes: size.unwrap_or(0) as u64,
                known: size.is_some(),
            })
        })
        .await
        .map_err(|_| storage_error())?
    }
}
