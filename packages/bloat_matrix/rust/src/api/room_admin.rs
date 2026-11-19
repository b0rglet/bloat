//! Permission-aware room actions. The SDK remains the owner of account data.
use matrix_sdk::ruma::{
    EventId, Int,
    api::client::state::get_state_event_for_key,
    events::{
        StateEventType,
        ignored_user_list::{IgnoredUser, IgnoredUserListEventContent},
        room::power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent, UserPowerLevel},
    },
};

use super::{session::ChatSession, types::CoreError};
use crate::wire::Wire;

pub struct MemberActions {
    pub own: bool,
    pub ignored: bool,
    pub membership: String,
    pub power_level: String,
    pub own_power_level: String,
    pub can_kick: bool,
    pub can_ban: bool,
    pub can_unban: bool,
    pub can_set_power: bool,
}

impl Wire for MemberActions {
    fn write(&self, out: &mut Vec<u8>) {
        self.own.write(out);
        self.ignored.write(out);
        self.membership.write(out);
        self.power_level.write(out);
        self.own_power_level.write(out);
        self.can_kick.write(out);
        self.can_ban.write(out);
        self.can_unban.write(out);
        self.can_set_power.write(out);
    }
}

fn power_label(value: UserPowerLevel) -> String {
    match value {
        UserPowerLevel::Int(value) => value.to_string(),
        _ => "creator".to_owned(),
    }
}

fn reason(value: String) -> Result<Option<String>, CoreError> {
    if value.len() > 2000 {
        return Err(CoreError::invalid("Use a reason smaller than 2 KB."));
    }
    let value = value.trim();
    Ok((!value.is_empty()).then(|| value.to_owned()))
}

fn role_value(value: &str) -> Result<Int, CoreError> {
    let value = value
        .parse::<i64>()
        .ok()
        .filter(|value| (0..=100).contains(value))
        .ok_or_else(|| CoreError::invalid("Choose a power level between 0 and 100."))?;
    Int::try_from(value).map_err(|_| CoreError::invalid("Invalid power level."))
}

impl ChatSession {
    pub async fn ignored_users(&self) -> Result<Vec<String>, CoreError> {
        self.ensure_open()?;
        let content = self
            .client
            .account()
            .fetch_account_data_static::<IgnoredUserListEventContent>()
            .await
            .map_err(|error| super::rooms::action_error("load ignored users", &error))?
            .map(|raw| raw.deserialize())
            .transpose()
            .map_err(|_| {
                CoreError::invalid("The homeserver returned an invalid ignored-user list.")
            })?
            .unwrap_or_default();
        if content.ignored_users.len() > 10000 {
            return Err(CoreError::invalid(
                "The ignored-user list is too large to display.",
            ));
        }
        Ok(content
            .ignored_users
            .into_keys()
            .map(|id| id.to_string())
            .collect())
    }

    pub async fn set_user_ignored(&self, user: String, ignored: bool) -> Result<(), CoreError> {
        self.ensure_open()?;
        let user = super::rooms::user_target(&user)?;
        if self.client.user_id() == Some(user.as_ref()) {
            return Err(CoreError::invalid("You cannot ignore your own account."));
        }
        // Fetch current server account data before modifying it. The SDK's
        // convenience ignore_user reads the sync cache, which may lag behind a
        // previous completed change and overwrite another newly ignored user.
        let _guard = self.security_changes.lock().await;
        self.ensure_open()?;
        let account = self.client.account();
        let mut content = account
            .fetch_account_data_static::<IgnoredUserListEventContent>()
            .await
            .map_err(|error| super::rooms::action_error("load ignored users", &error))?
            .map(|raw| raw.deserialize())
            .transpose()
            .map_err(|_| {
                CoreError::invalid("The homeserver returned an invalid ignored-user list.")
            })?
            .unwrap_or_default();
        if ignored {
            if content.ignored_users.len() >= 10000 && !content.ignored_users.contains_key(&user) {
                return Err(CoreError::invalid(
                    "Remove an ignored user before adding another.",
                ));
            }
            content.ignored_users.insert(user, IgnoredUser::new());
        } else {
            content.ignored_users.remove(&user);
        }
        account
            .set_account_data(content)
            .await
            .map_err(|error| super::rooms::action_error("update ignored users", &error))?;
        self.room_changes.notify_one();
        Ok(())
    }

    pub async fn member_actions(
        &self,
        room_id: String,
        user: String,
    ) -> Result<MemberActions, CoreError> {
        self.ensure_open()?;
        let user = super::rooms::user_target(&user)?;
        let room = self.room(&room_id)?;
        let permissions = room
            .power_levels()
            .await
            .map_err(|error| super::rooms::action_error("load room permissions", &error.into()))?;
        let member = room
            .get_member(&user)
            .await
            .map_err(|error| super::rooms::action_error("load this member", &error))?;
        let membership = member
            .as_ref()
            .map(|member| member.membership().to_string())
            .unwrap_or_else(|| "leave".into());
        let ignored = self
            .ignored_users()
            .await?
            .iter()
            .any(|id| id == user.as_str());
        let own = room.own_user_id();
        let is_own = own == user;
        Ok(MemberActions {
            own: is_own,
            ignored,
            power_level: power_label(permissions.for_user(&user)),
            own_power_level: power_label(permissions.for_user(own)),
            can_kick: !is_own
                && matches!(membership.as_str(), "join" | "invite" | "knock")
                && permissions.user_can_kick_user(own, &user),
            can_ban: !is_own && membership != "ban" && permissions.user_can_ban_user(own, &user),
            can_unban: !is_own
                && membership == "ban"
                && permissions.user_can_unban_user(own, &user),
            can_set_power: !is_own
                && membership == "join"
                && permissions.user_can_change_user_power_level(own, &user),
            membership,
        })
    }

    pub async fn moderate_member(
        &self,
        room_id: String,
        user: String,
        action: String,
        explanation: String,
        power: String,
    ) -> Result<(), CoreError> {
        let explanation = reason(explanation)?;
        let user = super::rooms::user_target(&user)?;
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        let own = room.own_user_id();
        if own == user {
            return Err(CoreError::invalid(
                "Use account and room controls to manage your own membership.",
            ));
        }
        // A previous completed role change may not have arrived through sync.
        // Fetch the whole state event under the room lock before modifying it,
        // otherwise promoting B can accidentally undo a just-completed edit to A.
        let response = self
            .client
            .send(get_state_event_for_key::v3::Request::new(
                room.room_id().to_owned(),
                StateEventType::RoomPowerLevels,
                String::new(),
            ))
            .await
            .map_err(|error| {
                super::rooms::action_error("refresh room permissions", &error.into())
            })?;
        let raw = response.into_content();
        let content = raw
            .deserialize_as_unchecked::<RoomPowerLevelsEventContent>()
            .map_err(|_| CoreError::invalid("The server returned invalid room permissions."))?;
        let creators = room
            .creators()
            .ok_or_else(|| CoreError::invalid("Room creator information is not available yet."))?;
        let rules = room.clone_info().room_version_rules_or_default();
        let mut permissions = RoomPowerLevels::new(content.into(), &rules.authorization, creators);
        let allowed = match action.as_str() {
            "kick" => permissions.user_can_kick_user(own, &user),
            "ban" => permissions.user_can_ban_user(own, &user),
            "unban" => permissions.user_can_unban_user(own, &user),
            "role" => permissions.user_can_change_user_power_level(own, &user),
            _ => return Err(CoreError::invalid("Unknown moderation action.")),
        };
        if !allowed {
            return Err(CoreError::invalid(
                "You no longer have permission to perform this action.",
            ));
        }
        match action.as_str() {
            "kick" => room.kick_user(&user, explanation.as_deref()).await,
            "ban" => room.ban_user(&user, explanation.as_deref()).await,
            "unban" => room.unban_user(&user, explanation.as_deref()).await,
            _ => {
                let level = role_value(&power)?;
                if permissions.for_user(own) < level {
                    return Err(CoreError::invalid(
                        "You cannot grant more power than your own role.",
                    ));
                }
                if level == permissions.users_default {
                    permissions.users.remove(&user);
                } else {
                    permissions.users.insert(user.clone(), level);
                }
                let content = RoomPowerLevelsEventContent::try_from(permissions).map_err(|_| {
                    CoreError::invalid("This room's creator roles cannot be changed.")
                })?;
                // Preserve extension fields and other users' original values.
                let mut original = raw
                    .deserialize_as_unchecked::<serde_json::Value>()
                    .map_err(|_| {
                        CoreError::invalid("The server returned invalid room permissions.")
                    })?;
                if let Some(level) = content.users.get(&user) {
                    original["users"][user.as_str()] = serde_json::json!(level);
                } else if let Some(users) =
                    original.get_mut("users").and_then(|v| v.as_object_mut())
                {
                    users.remove(user.as_str());
                }
                room.send_state_event_raw("m.room.power_levels", "", original)
                    .await
                    .map(|_| ())
            }
        }
        .map_err(|error| super::rooms::action_error("update this room member", &error))?;
        self.room_changes.notify_one();
        Ok(())
    }

    pub async fn report_message(
        &self,
        room_id: String,
        event_id: String,
        explanation: String,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let explanation = reason(explanation)?;
        let event =
            EventId::parse(event_id).map_err(|_| CoreError::invalid("Invalid message ID."))?;
        self.room(&room_id)?
            .report_content(event, explanation)
            .await
            .map_err(|error| super::rooms::action_error("report this message", &error))?;
        Ok(())
    }

    pub async fn set_room_favourite(
        &self,
        room_id: String,
        favourite: bool,
    ) -> Result<(), CoreError> {
        let _guard = self.lock_room(&room_id).await?;
        self.room(&room_id)?
            .set_is_favourite(favourite, None)
            .await
            .map_err(|error| super::rooms::action_error("update this favourite", &error))?;
        self.room_changes.notify_one();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn roles_and_reasons_are_bounded() {
        assert!(role_value("-1").is_err());
        assert!(role_value("101").is_err());
        assert!(role_value("creator").is_err());
        assert_eq!(role_value("50").unwrap(), Int::from(50));
        assert_eq!(reason("  abuse  ".into()).unwrap(), Some("abuse".into()));
        assert_eq!(reason(" ".into()).unwrap(), None);
        assert!(reason("x".repeat(2001)).is_err());
    }
}
