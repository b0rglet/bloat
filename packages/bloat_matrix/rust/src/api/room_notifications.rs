//! SDK-owned room notification settings shared by the account and its views.
use matrix_sdk::{
    Client, Room,
    notification_settings::{NotificationSettings, RoomNotificationMode as SdkMode},
};
use tokio::sync::Mutex;

use super::{session::ChatSession, types::*};

#[derive(Default)]
pub(super) struct RoomNotifications {
    settings: Mutex<Option<NotificationSettings>>,
    mutation: Mutex<()>,
}

impl RoomNotifications {
    /// Initialize only while the root sync task is publishing a room snapshot.
    /// Its sync future is suspended then, so no push-rule handler can run
    /// between reading the cached rules and registering the settings handler.
    pub(super) async fn load(
        &self,
        client: &Client,
    ) -> Result<Option<NotificationSettings>, CoreError> {
        let mut settings = self.settings.lock().await;
        if settings.is_none() {
            *settings = client.cached_notification_settings().await.map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not read notification settings from local storage. Try again after syncing.",
                    true,
                )
            })?;
        }
        Ok(settings.clone())
    }

    pub(super) async fn current(&self) -> Option<NotificationSettings> {
        self.settings.lock().await.clone()
    }
}

pub(super) async fn mode(
    room: &Room,
    settings: Option<&NotificationSettings>,
) -> Option<RoomNotificationMode> {
    let settings = settings?;
    let value = if let Some(mode) = settings
        .get_user_defined_room_notification_mode(room.room_id())
        .await
    {
        mode
    } else {
        let encryption = room.encryption_state();
        if encryption.is_unknown() {
            return None;
        }
        settings
            .get_default_room_notification_mode(
                encryption.is_encrypted().into(),
                (room.active_members_count() == 2).into(),
            )
            .await
    };
    Some(match value {
        SdkMode::AllMessages => RoomNotificationMode::AllMessages,
        SdkMode::MentionsAndKeywordsOnly => RoomNotificationMode::MentionsAndKeywords,
        SdkMode::Mute => RoomNotificationMode::Muted,
    })
}

fn not_loaded() -> CoreError {
    CoreError::new(
        CoreErrorKind::Network,
        "Notification settings are still loading. Wait for sync and try again.",
        true,
    )
}

impl ChatSession {
    pub async fn set_room_muted(
        &self,
        room_id: String,
        muted: bool,
    ) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        if self.view_only {
            return Err(CoreError::invalid(
                "Manage room notifications through the account session.",
            ));
        }
        // SDK rule commands share one account cache. Serialize those writes
        // without holding the room lock used by the durable send queue.
        let _mutation = self.room_notifications.mutation.lock().await;
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let settings = self
            .room_notifications
            .current()
            .await
            .ok_or_else(not_loaded)?;
        let current = mode(&room, Some(&settings)).await;
        if current.is_some_and(|mode| (mode == RoomNotificationMode::Muted) == muted) {
            return Ok(self.changed(Some(&room)).await);
        }
        let result = if muted {
            settings
                .set_room_notification_mode(room.room_id(), SdkMode::Mute)
                .await
        } else {
            let encryption = room.encryption_state();
            if current.is_none() || encryption.is_unknown() {
                return Err(not_loaded());
            }
            settings
                .unmute_room(
                    room.room_id(),
                    encryption.is_encrypted().into(),
                    (room.active_members_count() == 2).into(),
                )
                .await
        };
        result.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not update room notifications. Check your connection and try again.",
                true,
            )
        })?;
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        // SDK setters update their retained cache but do not broadcast a change.
        // Publish the confirmed SDK mode without waiting for the sync echo.
        Ok(self.changed(Some(&room)).await)
    }
}
