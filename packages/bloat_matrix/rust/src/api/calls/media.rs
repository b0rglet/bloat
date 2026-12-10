//! The call's media: a LiveKit room, end-to-end encrypted with the MatrixRTC
//! keys `RtcCall` exchanges. Only Apple targets have a source-built WebRTC so
//! far; other platforms report calls as unavailable.
//!
//! Encryption matches Element Call (`MatrixKeyProvider`): one key per
//! participant, up to 256 indexes, each 16-byte key used as HKDF material
//! with LiveKit's default salt, and a ratchet window of 10.

use livekit::{
    Room, RoomEvent, RoomOptions,
    e2ee::{
        E2eeOptions, EncryptionType,
        key_provider::{KeyDerivationAlgorithm, KeyProvider, KeyProviderOptions},
    },
    id::ParticipantIdentity,
    options::TrackPublishOptions,
    track::{LocalAudioTrack, LocalTrack, TrackSource},
    webrtc::{
        audio_source::{AudioSourceOptions, RtcAudioSource, native::NativeAudioSource},
        prelude::AudioFrame,
    },
};
use tokio::sync::mpsc;

use super::{CallUpdate, MediaKey};
use crate::api::types::{CoreError, CoreErrorKind};

/// 48 kHz mono, 10 ms frames: WebRTC's native audio frame.
pub const SAMPLE_RATE: u32 = 48_000;
pub const SAMPLES_PER_FRAME: u32 = SAMPLE_RATE / 100;

/// LiveKit's transports leave the rustls provider to the process; make it
/// aws-lc-rs, Bloat's only one.
fn install_tls_provider() {
    static INSTALL: std::sync::Once = std::sync::Once::new();
    INSTALL.call_once(|| {
        // Fails only when a provider is already installed.
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    });
}

fn key_provider() -> KeyProvider {
    KeyProvider::new(KeyProviderOptions {
        ratchet_window_size: 10,
        key_ring_size: 256,
        key_derivation_algorithm: KeyDerivationAlgorithm::HKDF,
        ..KeyProviderOptions::default()
    })
}

/// This device's connection to the call's LiveKit room.
pub struct CallMedia {
    room: Room,
    keys: KeyProvider,
    identity: ParticipantIdentity,
    own_index: Option<u8>,
}

impl CallMedia {
    /// Connects to the SFU with the call's grant. Media is encrypted from the
    /// first frame; keys arrive through [`CallMedia::apply`].
    pub async fn connect(
        url: &str,
        jwt: &str,
        identity: &str,
    ) -> Result<(Self, mpsc::UnboundedReceiver<RoomEvent>), CoreError> {
        install_tls_provider();
        let keys = key_provider();
        let mut options = RoomOptions::default();
        options.encryption = Some(E2eeOptions {
            encryption_type: EncryptionType::Gcm,
            key_provider: keys.clone(),
        });
        let (room, events) = Room::connect(url, jwt, options).await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not connect to the call's media server.",
                true,
            )
        })?;
        Ok((
            Self {
                room,
                keys,
                identity: ParticipantIdentity(identity.to_owned()),
                own_index: None,
            },
            events,
        ))
    }

    /// Follows a key change from the call's signalling.
    pub fn apply(&mut self, update: &CallUpdate) {
        match update {
            CallUpdate::RemoteKey { identity, key } => {
                self.keys.set_key(
                    &ParticipantIdentity(identity.clone()),
                    i32::from(key.index),
                    key.key.to_vec(),
                );
            }
            CallUpdate::OwnKey(key) => self.use_own_key(key),
            CallUpdate::Participants(_) | CallUpdate::Ended(_) => {}
        }
    }

    fn use_own_key(&mut self, key: &MediaKey) {
        self.keys
            .set_key(&self.identity, i32::from(key.index), key.key.to_vec());
        self.own_index = Some(key.index);
        self.encrypt_local_tracks();
    }

    /// Points this device's encryptors at its current key. Call after
    /// publishing a track too.
    pub fn encrypt_local_tracks(&self) {
        let Some(index) = self.own_index else { return };
        for ((identity, _), cryptor) in self.room.e2ee_manager().frame_cryptors() {
            if identity == self.identity {
                cryptor.set_key_index(i32::from(index));
            }
        }
    }

    /// Publishes an audio track fed by `source`, encrypted with the current
    /// key.
    pub async fn publish_audio(&self, source: &NativeAudioSource) -> Result<(), CoreError> {
        self.publish_microphone(RtcAudioSource::Native(source.clone()))
            .await
            .map(drop)
    }

    /// Publishes this device's microphone track, encrypted with the current
    /// key, with discontinuous transmission and redundant audio.
    pub async fn publish_microphone(
        &self,
        source: RtcAudioSource,
    ) -> Result<LocalAudioTrack, CoreError> {
        let track = LocalAudioTrack::create_audio_track("microphone", source);
        let options = TrackPublishOptions {
            source: TrackSource::Microphone,
            dtx: true,
            red: true,
            ..TrackPublishOptions::default()
        };
        self.room
            .local_participant()
            .publish_track(LocalTrack::Audio(track.clone()), options)
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Network,
                    "Could not send your audio to the call.",
                    true,
                )
            })?;
        self.encrypt_local_tracks();
        Ok(track)
    }

    pub fn room(&self) -> &Room {
        &self.room
    }

    pub async fn close(self) {
        let _ = self.room.close().await;
    }
}

/// An audio source frames are pushed into (synthetic in tests; the platform
/// microphone feeds it in the app).
pub fn audio_source() -> NativeAudioSource {
    NativeAudioSource::new(
        AudioSourceOptions {
            echo_cancellation: true,
            noise_suppression: true,
            auto_gain_control: true,
        },
        SAMPLE_RATE,
        1,
        100,
    )
}

/// One 10 ms frame of a sine tone, for tests and probes.
pub fn tone(frequency: f32, frame: u64) -> AudioFrame<'static> {
    let start = frame * u64::from(SAMPLES_PER_FRAME);
    let data: Vec<i16> = (0..u64::from(SAMPLES_PER_FRAME))
        .map(|i| {
            let t = (start + i) as f32 / SAMPLE_RATE as f32;
            ((t * frequency * std::f32::consts::TAU).sin() * 8_000.0) as i16
        })
        .collect();
    AudioFrame {
        data: data.into(),
        sample_rate: SAMPLE_RATE,
        num_channels: 1,
        samples_per_channel: SAMPLES_PER_FRAME,
    }
}
