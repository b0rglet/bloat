use std::sync::atomic::Ordering;

use matrix_sdk::{
    Room, RoomMemberships, RoomState,
    ruma::{
        MatrixToUri, MatrixUri, OwnedRoomOrAliasId, OwnedServerName, OwnedUserId, RoomId,
        RoomOrAliasId, UserId, api::error::ErrorKind, matrix_uri::MatrixId,
    },
};

use super::{session::ChatSession, types::*};

/// Unread threads listed in a room summary; the totals still count them all.
const MAX_UNREAD_THREADS: usize = 1_000;
/// Children listed for a space. Anyone allowed to add children can add any
/// number of them, but only rooms the user joined appear in the space.
const MAX_SPACE_CHILDREN: usize = 4_096;

/// Up to [`MAX_UNREAD_THREADS`] threads, those with mentions and then other
/// notifications first, and totals over every thread.
fn bounded_unread_threads(
    mut threads: Vec<UnreadThread>,
) -> (Vec<UnreadThread>, UnreadThreadTotals) {
    let totals = UnreadThreadTotals {
        threads: threads.len() as u64,
        notifications: threads
            .iter()
            .fold(0u64, |sum, thread| sum.saturating_add(thread.notifications)),
        mentions: threads
            .iter()
            .fold(0u64, |sum, thread| sum.saturating_add(thread.mentions)),
    };
    if threads.len() > MAX_UNREAD_THREADS {
        // Stable, so the store's order holds within each group.
        threads.sort_by_key(|thread| (thread.mentions == 0, thread.notifications == 0));
        threads.truncate(MAX_UNREAD_THREADS);
    }
    (threads, totals)
}

/// Up to [`MAX_SPACE_CHILDREN`] children, the ones the user joined first.
fn bounded_space_children(children: Vec<String>, joined: impl Fn(&str) -> bool) -> Vec<String> {
    if children.len() <= MAX_SPACE_CHILDREN {
        return children;
    }
    let (mut kept, others): (Vec<_>, Vec<_>) =
        children.into_iter().partition(|child| joined(child));
    kept.extend(others);
    kept.truncate(MAX_SPACE_CHILDREN);
    kept
}

fn linked_id(value: &str) -> Option<(MatrixId, Vec<OwnedServerName>)> {
    if let Ok(uri) = value.parse::<MatrixToUri>() {
        return Some((uri.id().clone(), uri.via().to_vec()));
    }
    value
        .parse::<MatrixUri>()
        .ok()
        .map(|uri| (uri.id().clone(), uri.via().to_vec()))
}

pub(super) fn user_target(value: &str) -> Result<OwnedUserId, CoreError> {
    let value = value.trim();
    if value.len() <= 4096 {
        if let Ok(user) = UserId::parse(value) {
            return Ok(user);
        }
        if let Some((MatrixId::User(user), _)) = linked_id(value) {
            return Ok(user);
        }
    }
    Err(CoreError::invalid(
        "Enter a complete Matrix user ID, such as @name:example.org, or a Matrix user link.",
    ))
}

fn room_target(value: &str) -> Result<(OwnedRoomOrAliasId, Vec<OwnedServerName>), CoreError> {
    let value = value.trim();
    if value.len() > 4096 {
        return Err(CoreError::invalid("This room address is too long."));
    }
    if let Ok(room) = RoomOrAliasId::parse(value) {
        return Ok((room, vec![]));
    }
    if let Some((id, via)) = linked_id(value) {
        if via.len() > 10 {
            return Err(CoreError::invalid(
                "This Matrix link contains too many routing servers.",
            ));
        }
        let room = match id {
            MatrixId::Room(id) => Some(id.into()),
            MatrixId::RoomAlias(alias) => Some(alias.into()),
            MatrixId::Event(room, _) => Some(room),
            _ => None,
        };
        if let Some(room) = room {
            return Ok((room, via));
        }
    }
    Err(CoreError::invalid(
        "Enter a room alias (#room:example.org), a room ID, or a Matrix room link.",
    ))
}

pub(super) fn action_error(action: &str, error: &matrix_sdk::Error) -> CoreError {
    if super::session::session_token_is_invalid(error) {
        return CoreError::new(
            CoreErrorKind::SessionExpired,
            "Your session has expired. Sign in again before managing rooms.",
            false,
        );
    }
    let (kind, message, retryable) = match error.client_api_error_kind() {
        Some(ErrorKind::Forbidden) => (CoreErrorKind::RoomUnavailable, "You do not have permission for this action. The room may be private or the invitation may have changed.".to_owned(), false),
        Some(ErrorKind::NotFound) => (CoreErrorKind::RoomUnavailable, "This room or user could not be found. Check the address and try again.".to_owned(), false),
        Some(ErrorKind::LimitExceeded { .. }) => (CoreErrorKind::Network, "The homeserver is rate limiting requests. Wait a moment and try again.".to_owned(), true),
        _ => (CoreErrorKind::Network, format!("Could not {action}. Check your connection and try again."), true),
    };
    CoreError::new(kind, &message, retryable)
}

/// The picture shown for a room: its own `m.room.avatar`, or for a one-to-one
/// direct chat without one, the other person's avatar in that room, as other
/// clients show it. The profile comes from the local state store, so building
/// room summaries never waits on the network.
pub(super) async fn room_avatar(room: &Room) -> Option<matrix_sdk::ruma::OwnedMxcUri> {
    if let Some(url) = room.avatar_url() {
        return Some(url);
    }
    if room.is_space() || room.active_members_count() > 2 {
        return None;
    }
    let targets = room.direct_targets();
    let mut targets = targets.iter();
    let (Some(target), None) = (targets.next(), targets.next()) else {
        return None;
    };
    let peer = target.as_user_id()?;
    let me = room.own_user_id();
    if peer == me {
        return None;
    }
    // m.direct can outlive a membership change. Use only the synced local
    // member index here; a room-list update must never fetch /members.
    let client = room.client();
    let store = client.state_store();
    let active = store
        .get_user_ids(room.room_id(), RoomMemberships::ACTIVE)
        .await
        .ok()?;
    if active.len() != 2 || !active.iter().any(|id| id == me) || !active.iter().any(|id| id == peer)
    {
        return None;
    }
    store
        .get_profile(room.room_id(), peer)
        .await
        .ok()??
        .content
        .avatar_url
}

pub(super) async fn summary(
    room: &Room,
    notification_mode: Option<RoomNotificationMode>,
) -> RoomSummary {
    // LatestEvents is lazy; register joined rooms so cached summaries have a
    // real event fence and react to new arrivals before receipt echoes.
    let _ = room
        .client()
        .latest_events()
        .await
        .listen_to_room(room.room_id())
        .await;
    let receipts = room.read_receipts();
    let space_children = if room.is_space() {
        let children = room.get_state_events_static::<matrix_sdk::ruma::events::space::child::SpaceChildEventContent>()
            .await.unwrap_or_default().into_iter().filter_map(|raw| raw.deserialize().ok())
            .filter(|event| event.as_sync().and_then(|event| event.as_original()).is_some_and(|event| !event.content.via.is_empty()))
            .map(|event| event.state_key().to_string()).collect();
        let client = room.client();
        bounded_space_children(children, |child| {
            RoomId::parse(child)
                .ok()
                .and_then(|id| client.get_room(&id))
                .is_some_and(|room| room.state() == RoomState::Joined)
        })
    } else {
        Vec::new()
    };
    let (unread_threads, unread_thread_totals) =
        bounded_unread_threads(match room.client().local_thread_store() {
            Some(store) => store
                .unread_threads(room.room_id())
                .await
                .unwrap_or_default()
                .into_iter()
                .map(|(root, counts)| UnreadThread {
                    root: root.to_string(),
                    unread: counts.unread,
                    notifications: counts.notifications,
                    mentions: counts.mentions,
                })
                .collect(),
            None => Vec::new(),
        });
    let latest = room.latest_event();
    RoomSummary {
        favourite: room.is_favourite(),
        notification_mode,
        is_space: room.is_space(),
        space_children,
        id: room.room_id().to_string(),
        name: room
            .display_name()
            .await
            .map(|name| name.to_string())
            .unwrap_or_else(|_| room.room_id().to_string()),
        topic: room.topic().unwrap_or_default(),
        encrypted: room.encryption_state().is_encrypted(),
        unread_count: receipts.num_unread.min(u32::MAX as u64) as u32,
        notification_count: receipts.num_notifications.min(u32::MAX as u64) as u32,
        mention_count: receipts.num_mentions.min(u32::MAX as u64) as u32,
        unread_threads,
        unread_thread_totals,
        marked_unread: room.is_marked_unread(),
        latest_event_id: latest.event_id().map(|id| id.to_string()),
        latest_activity_ms: latest.timestamp().map(|ts| u64::from(ts.0)),
        avatar: room_avatar(room).await.map(|url| url.to_string()),
        read_event_id: receipts
            .latest_active
            .map(|receipt| receipt.event_id.to_string()),
        fully_read_event_id: room.fully_read_event_id().map(|id| id.to_string()),
    }
}

impl ChatSession {
    /// A small preview of the room's current picture (see [`room_avatar`]).
    /// A stale `expected` URI returns `None` so callers never show an old image.
    pub async fn room_thumbnail(
        &self,
        room_id: String,
        expected: String,
    ) -> Result<Option<Vec<u8>>, CoreError> {
        use matrix_sdk::{
            media::{MediaFormat, MediaRequestParameters, MediaThumbnailSettings},
            ruma::events::room::MediaSource,
        };
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let Some(avatar) = room_avatar(&room)
            .await
            .filter(|uri| uri.as_str() == expected)
        else {
            return Ok(None);
        };
        let request = MediaRequestParameters {
            source: MediaSource::Plain(avatar),
            format: MediaFormat::Thumbnail(MediaThumbnailSettings::new(96u32.into(), 96u32.into())),
        };
        let bytes = self
            .client
            .media()
            .get_media_content(&request, true)
            .await
            .map_err(|err| action_error("load the room picture", &err))?;
        Ok((!bytes.is_empty() && bytes.len() <= 1024 * 1024).then_some(bytes))
    }

    pub async fn member_profile(
        &self,
        room: String,
        user: String,
    ) -> Result<MemberProfile, CoreError> {
        self.ensure_open()?;
        let id = user_target(&user)?;
        let member = self
            .room(&room)?
            .get_member_no_sync(&id)
            .await
            .map_err(|err| action_error("read the room member profile", &err))?;
        Ok(MemberProfile {
            name: member
                .as_ref()
                .map(|m| {
                    super::presentation::format_sender_name(
                        &id,
                        m.display_name(),
                        m.name_ambiguous(),
                    )
                })
                .unwrap_or_else(|| id.to_string()),
            avatar_key: member.and_then(|m| m.avatar_url().map(ToString::to_string)),
        })
    }

    pub async fn member_thumbnail(
        &self,
        room: String,
        user: String,
        expected: String,
    ) -> Result<Option<Vec<u8>>, CoreError> {
        use matrix_sdk::media::{MediaFormat, MediaThumbnailSettings};
        self.ensure_open()?;
        let id = user_target(&user)?;
        let member = self
            .room(&room)?
            .get_member_no_sync(&id)
            .await
            .map_err(|err| action_error("read the room member profile", &err))?;
        let Some(member) =
            member.filter(|m| m.avatar_url().is_some_and(|uri| uri.as_str() == expected))
        else {
            return Ok(None);
        };
        let size = MediaThumbnailSettings::new(96u32.into(), 96u32.into());
        let bytes = member
            .avatar(MediaFormat::Thumbnail(size))
            .await
            .map_err(|err| action_error("load the member avatar", &err))?;
        Ok(bytes.filter(|bytes| !bytes.is_empty() && bytes.len() <= 1024 * 1024))
    }

    /// Resolve a permalink without joining a room or moving read markers.
    pub async fn resolve_message_link(&self, value: String) -> Result<MessageLocation, CoreError> {
        self.ensure_open()?;
        if value.len() > 4096 {
            return Err(CoreError::invalid("This Matrix link is too long."));
        }
        let Some((id, via)) = linked_id(value.trim()) else {
            return Err(CoreError::invalid("Enter a Matrix room or message link."));
        };
        let (room, event_id) = match id {
            MatrixId::Room(room) => (room.into(), None),
            MatrixId::RoomAlias(alias) => (alias.into(), None),
            MatrixId::Event(room, event) => (room, Some(event.to_string())),
            _ => return Err(CoreError::invalid("Enter a Matrix room or message link.")),
        };
        if via.len() > 10 {
            return Err(CoreError::invalid("Too many routing servers."));
        }
        let room_id = if room.is_room_id() {
            RoomId::parse(room.as_str()).map_err(|_| CoreError::invalid("Invalid room ID."))?
        } else {
            let alias = matrix_sdk::ruma::RoomAliasId::parse(room.as_str())
                .map_err(|_| CoreError::invalid("Invalid room alias."))?;
            self.client
                .resolve_room_alias(&alias)
                .await
                .map_err(|error| action_error("resolve this room", &error.into()))?
                .room_id
        };
        Ok(MessageLocation {
            room_id: room_id.to_string(),
            event_id,
        })
    }

    pub(super) async fn lock_room(
        &self,
        room_id: &str,
    ) -> Result<tokio::sync::OwnedMutexGuard<()>, CoreError> {
        let id = RoomId::parse(room_id).map_err(|_| CoreError::invalid("Invalid room ID."))?;
        let lock = self
            .room_locks
            .lock()
            .await
            .entry(id.to_string())
            .or_default()
            .clone();
        let guard = lock.lock_owned().await;
        self.ensure_open()?;
        Ok(guard)
    }

    pub(super) async fn changed(&self, room: Option<&Room>) -> RoomChange {
        let room = if let Some(room) = room {
            let settings = self.room_notifications.current().await;
            let mode = super::room_notifications::mode(room, settings.as_ref()).await;
            Some(summary(room, mode).await)
        } else {
            None
        };
        let revision = self.action_revision.fetch_add(1, Ordering::SeqCst) + 1;
        self.room_changes.notify_one();
        RoomChange { revision, room }
    }

    async fn encrypted_dm(&self, room: &Room, other: &UserId) -> Result<bool, CoreError> {
        if room.state() != RoomState::Joined || room.active_members_count() > 2 {
            return Ok(false);
        }
        let members = room
            .members(RoomMemberships::ACTIVE)
            .await
            .map_err(|error| action_error("check this conversation", &error))?;
        if !members.iter().any(|member| member.user_id() == other)
            || members
                .iter()
                .any(|member| member.user_id() != other && member.user_id() != room.own_user_id())
        {
            return Ok(false);
        }
        Ok(room
            .latest_encryption_state()
            .await
            .map_err(|error| action_error("check conversation encryption", &error))?
            .is_encrypted())
    }

    pub async fn start_direct_message(&self, user: String) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        let user = user_target(&user)?;
        if self.client.user_id() == Some(&user) {
            return Err(CoreError::invalid(
                "Choose another Matrix user for this conversation.",
            ));
        }
        // Serialize creation within this session, including double-clicks and
        // a retry after room creation succeeded but its encryption check failed.
        let mut created = self.dm_creations.lock().await;
        self.ensure_open()?;
        let cached = created
            .get(user.as_str())
            .and_then(|id| self.client.get_room(id));
        let mut candidates = cached.into_iter().collect::<Vec<_>>();
        candidates.extend(self.client.get_dm_rooms(&user));
        for room in candidates {
            if self.encrypted_dm(&room, &user).await? {
                return Ok(self.changed(Some(&room)).await);
            }
        }
        let room = self.client.create_dm(&user).await.map_err(|error| {
            action_error(
                "start the conversation; check your room list before retrying",
                &error,
            )
        })?;
        created.insert(user.to_string(), room.room_id().to_owned());
        self.room_changes.notify_one();
        if !room
            .latest_encryption_state()
            .await
            .map_err(|error| {
                action_error(
                    "confirm the new conversation's encryption; wait for sync before retrying",
                    &error,
                )
            })?
            .is_encrypted()
        {
            return Err(CoreError::new(
                CoreErrorKind::RoomUnavailable,
                "Encryption could not be confirmed. This conversation has not been opened.",
                true,
            ));
        }
        Ok(self.changed(Some(&room)).await)
    }

    pub async fn join_room(&self, target: String) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        let (target, via) = room_target(&target)?;
        let room = self
            .client
            .join_room_by_id_or_alias(&target, &via)
            .await
            .map_err(|error| action_error("join this room", &error))?;
        room.request_encryption_state().await.map_err(|error| {
            action_error(
                "check the joined room; it may already appear in your room list",
                &error,
            )
        })?;
        Ok(self.changed(Some(&room)).await)
    }

    pub async fn accept_invitation(&self, room_id: String) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        let _guard = self.lock_room(&room_id).await?;
        let id = RoomId::parse(room_id).map_err(|_| CoreError::invalid("Invalid room ID."))?;
        let room = self
            .client
            .get_room(&id)
            .ok_or_else(|| CoreError::invalid("This invitation is no longer available."))?;
        // Preserve direct-invite intent before /join races with sync changing
        // the room to Joined. The SDK's post-join DM check can otherwise miss it.
        let direct_inviter = if room.state() == RoomState::Invited
            && room
                .is_direct()
                .await
                .map_err(|error| action_error("check this invitation", &error.into()))?
        {
            room.invite_details()
                .await
                .ok()
                .map(|details| details.inviter_id)
        } else {
            None
        };
        if room.state() == RoomState::Invited {
            room.join()
                .await
                .map_err(|error| action_error("accept this invitation", &error))?;
        } else if room.state() != RoomState::Joined {
            return Err(CoreError::invalid(
                "This invitation is no longer available.",
            ));
        }
        room.request_encryption_state().await.map_err(|error| {
            action_error(
                "check the joined room; it may already appear in your room list",
                &error,
            )
        })?;
        if let Some(inviter) = direct_inviter {
            room.set_is_direct(true)
                .await
                .map_err(|error| action_error("remember the direct conversation", &error))?;
            self.dm_creations
                .lock()
                .await
                .insert(inviter.to_string(), id);
        }
        Ok(self.changed(Some(&room)).await)
    }

    pub async fn decline_invitation(&self, room_id: String) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        let _guard = self.lock_room(&room_id).await?;
        let id = RoomId::parse(room_id).map_err(|_| CoreError::invalid("Invalid room ID."))?;
        if let Some(room) = self.client.get_room(&id) {
            match room.state() {
                RoomState::Invited => room
                    .leave()
                    .await
                    .map_err(|error| action_error("decline this invitation", &error))?,
                RoomState::Joined => {
                    return Err(CoreError::invalid(
                        "This invitation has already been accepted. Open the conversation to leave it.",
                    ));
                }
                _ => {}
            }
        }
        Ok(self.changed(None).await)
    }

    pub async fn leave_room(&self, room_id: String) -> Result<RoomChange, CoreError> {
        self.ensure_open()?;
        let _guard = self.lock_room(&room_id).await?;
        let id = RoomId::parse(room_id).map_err(|_| CoreError::invalid("Invalid room ID."))?;
        if let Some(room) = self.client.get_room(&id) {
            match room.state() {
                RoomState::Joined => {
                    // The shared room lock prevents new app queue intake until
                    // leave finishes. SDK pending work also includes cancelled
                    // sends' dependent redactions, which have no visible echo.
                    let pending = room
                        .send_queue()
                        .has_pending_requests()
                        .await
                        .map_err(|_| {
                            CoreError::new(
                                CoreErrorKind::Storage,
                                "Could not check queued messages. Try again before leaving.",
                                true,
                            )
                        })?;
                    if pending {
                        return Err(CoreError::invalid(
                            "This room has queued messages or message changes. Reconnect and let them finish before leaving.",
                        ));
                    }
                    room.leave()
                        .await
                        .map_err(|error| action_error("leave this room", &error))?;
                }
                RoomState::Invited => {
                    return Err(CoreError::invalid(
                        "Accept or decline this invitation first.",
                    ));
                }
                _ => {}
            }
        }
        self.client.latest_events().await.forget_room(&id).await;
        Ok(self.changed(None).await)
    }

    pub(super) async fn invitation_summaries(&self) -> Vec<RoomInvitation> {
        let mut invitations = Vec::new();
        for room in self.client.invited_rooms() {
            let details = room.invite_details().await.ok();
            let inviter_id = details
                .as_ref()
                .map(|invite| invite.inviter_id.to_string())
                .unwrap_or_default();
            let inviter_name = details
                .as_ref()
                .and_then(|invite| invite.inviter.as_ref())
                .and_then(|member| member.display_name())
                .unwrap_or(&inviter_id)
                .to_owned();
            invitations.push(RoomInvitation {
                id: room.room_id().to_string(),
                name: room
                    .display_name()
                    .await
                    .map(|name| name.to_string())
                    .unwrap_or_else(|_| room.room_id().to_string()),
                inviter_id,
                inviter_name,
                encrypted: room.encryption_state().is_encrypted(),
                is_direct: room.is_direct().await.unwrap_or(false),
            });
        }
        invitations.sort_by_cached_key(|invite| invite.name.to_lowercase());
        invitations
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unread_threads_are_bounded_with_notifying_threads_first_and_counted_in_full() {
        let thread = |index: usize, notifications, mentions| UnreadThread {
            root: format!("$thread-{index}"),
            unread: 1,
            notifications,
            mentions,
        };
        // Just over the cap, with the threads that notify last.
        let mut threads: Vec<_> = (0..MAX_UNREAD_THREADS)
            .map(|index| thread(index, 0, 0))
            .collect();
        threads.push(thread(MAX_UNREAD_THREADS, 2, 0));
        threads.push(thread(MAX_UNREAD_THREADS + 1, 3, 1));
        let (kept, totals) = bounded_unread_threads(threads);
        assert_eq!(kept.len(), MAX_UNREAD_THREADS);
        assert_eq!(
            totals,
            UnreadThreadTotals {
                threads: MAX_UNREAD_THREADS as u64 + 2,
                notifications: 5,
                mentions: 1,
            }
        );
        let roots: Vec<_> = kept
            .iter()
            .take(3)
            .map(|thread| thread.root.as_str())
            .collect();
        assert_eq!(roots, ["$thread-1001", "$thread-1000", "$thread-0"]);
        // A list within the cap keeps its order.
        let (kept, totals) = bounded_unread_threads(vec![thread(1, 0, 0), thread(2, 4, 2)]);
        let roots: Vec<_> = kept.iter().map(|thread| thread.root.as_str()).collect();
        assert_eq!(roots, ["$thread-1", "$thread-2"]);
        assert_eq!(
            (totals.threads, totals.notifications, totals.mentions),
            (2, 4, 2)
        );
    }

    #[test]
    fn space_children_are_bounded_with_joined_rooms_first() {
        // Just over the Dart reader's 100,000-item list limit, with the joined
        // rooms last.
        let children: Vec<String> = (0..100_001)
            .map(|index| format!("!child-{index}:test"))
            .collect();
        let joined = |child: &str| child == "!child-100000:test" || child == "!child-7:test";
        let kept = bounded_space_children(children.clone(), joined);
        assert_eq!(kept.len(), MAX_SPACE_CHILDREN);
        assert_eq!(kept[..2], ["!child-7:test", "!child-100000:test"]);
        assert_eq!(kept[2], "!child-0:test");
        let within = children[..MAX_SPACE_CHILDREN].to_vec();
        assert_eq!(bounded_space_children(within.clone(), joined), within);
    }
    #[test]
    fn room_addresses_are_parsed_as_matrix_identifiers_only() {
        assert_eq!(
            room_target(" #chat:example.org ").unwrap().0.as_str(),
            "#chat:example.org"
        );
        let (id, via) =
            room_target("https://matrix.to/#/!room:example.org?via=example.org").unwrap();
        assert_eq!(id.as_str(), "!room:example.org");
        assert_eq!(via[0].as_str(), "example.org");
        assert_eq!(
            room_target("matrix:r/chat:example.org?action=join")
                .unwrap()
                .0
                .as_str(),
            "#chat:example.org"
        );
        assert_eq!(
            room_target("https://matrix.to/#/%23bloat-public%3Abloat.local?via=bloat.local")
                .unwrap()
                .0
                .as_str(),
            "#bloat-public:bloat.local"
        );
        assert_eq!(
            room_target("https://matrix.to/#/!room:example.org/$event")
                .unwrap()
                .0
                .as_str(),
            "!room:example.org"
        );
        for input in [
            "@bob:example.org",
            "https://untrusted.invalid/#/#chat:example.org",
            "chat",
            "",
        ] {
            assert!(room_target(input).is_err());
        }
    }
    #[test]
    fn direct_message_targets_require_a_complete_user_id() {
        assert_eq!(
            user_target(" @bob:example.org ").unwrap().as_str(),
            "@bob:example.org"
        );
        assert_eq!(
            user_target("https://matrix.to/#/@bob:example.org")
                .unwrap()
                .as_str(),
            "@bob:example.org"
        );
        for input in [
            "bob",
            "#room:example.org",
            "https://untrusted.invalid/@bob:example.org",
            "",
        ] {
            assert!(user_target(input).is_err());
        }
    }
}
