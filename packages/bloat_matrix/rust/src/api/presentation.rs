//! SDK-derived presentation facts. Never infer identity from a display name.
use super::types::Authenticity;
use matrix_sdk::{
    Room,
    deserialized_responses::{ShieldState, TimelineEvent},
};
use matrix_sdk_ui::timeline::{
    EventTimelineItem, TimelineEventShieldState, TimelineEventShieldStateCode,
};

fn code(code: TimelineEventShieldStateCode) -> Authenticity {
    use TimelineEventShieldStateCode as C;
    match code {
        C::SentInClear => Authenticity::SentInClear,
        C::AuthenticityNotGuaranteed => Authenticity::AuthenticityNotGuaranteed,
        C::UnknownDevice => Authenticity::UnknownDevice,
        C::UnsignedDevice => Authenticity::UnsignedDevice,
        C::UnverifiedIdentity => Authenticity::UnverifiedIdentity,
        C::VerificationViolation => Authenticity::VerificationViolation,
        C::MismatchedSender => Authenticity::MismatchedSender,
    }
}
fn verification(info: &matrix_sdk::deserialized_responses::EncryptionInfo) -> Authenticity {
    // Lax preserves the SDK's specific identity-change reason. Strict supplies
    // the unverified-identity warning that lax deliberately omits.
    let shield = match info.verification_state.to_shield_state_lax() {
        ShieldState::None => info.verification_state.to_shield_state_strict(),
        other => other,
    };
    match shield {
        ShieldState::None => Authenticity::Verified,
        ShieldState::Red { code: reason, .. } | ShieldState::Grey { code: reason, .. } => {
            let reason: TimelineEventShieldStateCode = reason.into();
            code(reason)
        }
    }
}
pub(super) fn timeline_authenticity(event: &EventTimelineItem) -> Authenticity {
    match event.get_shield(false) {
        TimelineEventShieldState::Red { code: reason }
        | TimelineEventShieldState::Grey { code: reason } => code(reason),
        TimelineEventShieldState::None => event
            .encryption_info()
            .map(verification)
            .unwrap_or(Authenticity::Unknown),
    }
}
pub(super) fn event_authenticity(event: &TimelineEvent, room: &Room) -> Authenticity {
    if let Some(info) = event.encryption_info() {
        return verification(info);
    }
    // An encrypted event awaiting keys has no verified plaintext to decorate.
    let kind = event.raw().get_field::<String>("type").ok().flatten();
    if room.encryption_state().is_encrypted() && kind.as_deref() == Some("m.room.message") {
        Authenticity::SentInClear
    } else {
        Authenticity::Unknown
    }
}
pub(super) fn format_sender_name(
    user: &matrix_sdk::ruma::UserId,
    name: Option<impl std::fmt::Display + Into<String>>,
    ambiguous: bool,
) -> String {
    match name {
        Some(name) if ambiguous => format!("{name} ({user})"),
        Some(name) => name.into(),
        None => user.to_string(),
    }
}
pub(super) async fn sender_name(room: &Room, user: &matrix_sdk::ruma::UserId) -> String {
    match room.get_member_no_sync(user).await.ok().flatten() {
        Some(member) => format_sender_name(user, member.display_name(), member.name_ambiguous()),
        None => user.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn sdk_verification_warnings_cannot_be_projected_as_verified() {
        use matrix_sdk::deserialized_responses::{
            AlgorithmInfo, DeviceLinkProblem, EncryptionInfo, VerificationLevel, VerificationState,
        };
        let mut info = EncryptionInfo {
            sender: matrix_sdk::ruma::UserId::parse("@peer:test").unwrap(),
            sender_device: None,
            forwarder: None,
            algorithm_info: AlgorithmInfo::MegolmV1AesSha2 {
                curve25519_key: "fixture".into(),
                sender_claimed_keys: Default::default(),
                session_id: None,
            },
            verification_state: VerificationState::Verified,
        };
        assert_eq!(verification(&info), Authenticity::Verified);
        for (level, expected) in [
            (
                VerificationLevel::VerificationViolation,
                Authenticity::VerificationViolation,
            ),
            (
                VerificationLevel::MismatchedSender,
                Authenticity::MismatchedSender,
            ),
            (
                VerificationLevel::UnverifiedIdentity,
                Authenticity::UnverifiedIdentity,
            ),
            (
                VerificationLevel::UnsignedDevice,
                Authenticity::UnsignedDevice,
            ),
            (
                VerificationLevel::None(DeviceLinkProblem::MissingDevice),
                Authenticity::UnknownDevice,
            ),
            (
                VerificationLevel::None(DeviceLinkProblem::InsecureSource),
                Authenticity::AuthenticityNotGuaranteed,
            ),
        ] {
            info.verification_state = VerificationState::Unverified(level);
            assert_eq!(verification(&info), expected);
        }
    }
}
