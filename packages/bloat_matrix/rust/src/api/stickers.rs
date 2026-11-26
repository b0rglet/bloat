//! MSC2545 image packs, read from SDK-synced account data and room state.
//!
//! Packs are parsed as JSON rather than through Ruma's typed structs because
//! deployed clients still write the unstable `im.ponies.*` events, which carry
//! per-image `usage` that the stable types omit. Dart only ever sees opaque pack
//! IDs and plain `mxc://` URIs; sends and thumbnails resolve the sticker again
//! from synced state, so a caller cannot choose arbitrary media or metadata.
use std::collections::HashSet;

use matrix_sdk::{
    Room,
    deserialized_responses::RawAnySyncOrStrippedState,
    media::{MediaFormat, MediaRequestParameters, MediaThumbnailSettings},
    ruma::{
        OwnedMxcUri, RoomId,
        events::{
            AnyMessageLikeEventContent, GlobalAccountDataEventType, StateEventType,
            room::{ImageInfo, MediaSource},
            sticker::StickerEventContent,
        },
    },
};
use serde_json::Value;

use super::{
    session::ChatSession,
    types::*,
    widget_stickers::{WidgetPack, sticker_widget_urls, widget_packs},
};

/// The user's personal pack, unstable name first.
const USER_PACK_TYPES: [&str; 2] = ["im.ponies.user_emotes", "m.image_pack"];
/// Packs stored as room state, keyed by state key.
const ROOM_PACK_TYPES: [&str; 2] = ["im.ponies.room_emotes", "m.room.image_pack"];
/// Account data naming other rooms whose packs the user enabled everywhere.
const ENABLED_ROOM_TYPES: [&str; 2] = ["im.ponies.emote_rooms", "m.image_pack.rooms"];

const MAX_PACKS: usize = 64;
const MAX_ENABLED_ROOMS: usize = 64;
const MAX_STICKERS_PER_PACK: usize = 500;
const MAX_SHORTCODE: usize = 100;
const MAX_BODY: usize = 500;
const MAX_NAME: usize = 100;
const MAX_THUMBNAIL_BYTES: usize = 1024 * 1024;

#[derive(Clone)]
struct ParsedSticker {
    item: StickerItem,
    url: OwnedMxcUri,
    info: Option<ImageInfo>,
}

struct ParsedPack {
    id: String,
    name: String,
    stickers: Vec<ParsedSticker>,
}

impl ParsedPack {
    fn public(&self) -> StickerPack {
        StickerPack {
            id: self.id.clone(),
            name: self.name.clone(),
            stickers: self.stickers.iter().map(|s| s.item.clone()).collect(),
        }
    }
}

fn bounded(value: &str, limit: usize) -> String {
    value
        .chars()
        .filter(|c| !c.is_control())
        .take(limit)
        .collect()
}

fn usage(value: Option<&Value>) -> Option<HashSet<&str>> {
    let set: HashSet<&str> = value?
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .collect();
    // An empty list is treated as absent, as other clients do.
    (!set.is_empty()).then_some(set)
}

/// MSC2545: an image's own usage wins; otherwise the pack's; otherwise both.
fn is_sticker(image: Option<&HashSet<&str>>, pack: Option<&HashSet<&str>>) -> bool {
    match (image, pack) {
        (Some(image), _) => image.contains("sticker"),
        (None, Some(pack)) => pack.contains("sticker"),
        (None, None) => true,
    }
}

/// Parse one pack's content. Returns `None` when it has no usable stickers.
fn parse_pack(id: String, fallback_name: &str, content: &Value) -> Option<ParsedPack> {
    let images = content.get("images")?.as_object()?;
    let meta = content.get("pack");
    let pack_usage = usage(meta.and_then(|m| m.get("usage")));
    let name = meta
        .and_then(|m| m.get("display_name"))
        .and_then(Value::as_str)
        .map(|v| bounded(v.trim(), MAX_NAME))
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| bounded(fallback_name, MAX_NAME));
    let mut stickers = Vec::new();
    for (shortcode, image) in images {
        if stickers.len() >= MAX_STICKERS_PER_PACK {
            break;
        }
        if shortcode.is_empty()
            || shortcode.len() > MAX_SHORTCODE
            || shortcode.chars().any(char::is_control)
        {
            continue;
        }
        if !is_sticker(usage(image.get("usage")).as_ref(), pack_usage.as_ref()) {
            continue;
        }
        stickers.extend(parse_image(shortcode, image));
    }
    (!stickers.is_empty()).then_some(ParsedPack { id, name, stickers })
}

/// One image entry with an `mxc://` `url`, optional `body` and `info`.
fn parse_image(shortcode: &str, image: &Value) -> Option<ParsedSticker> {
    let url = OwnedMxcUri::from(image.get("url")?.as_str()?);
    if !url.is_valid() {
        return None;
    }
    let body = image
        .get("body")
        .and_then(Value::as_str)
        .map(|v| bounded(v.trim(), MAX_BODY))
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| shortcode.to_owned());
    let info = image
        .get("info")
        .cloned()
        .and_then(|v| serde_json::from_value::<ImageInfo>(v).ok());
    Some(ParsedSticker {
        item: StickerItem {
            shortcode: shortcode.to_owned(),
            body,
            url: url.to_string(),
        },
        url,
        info,
    })
}

/// Convert a sticker-widget pack. Widget stickers have no shortcodes, so each
/// gets a stable key from its position, kept unique within the pack.
fn convert_widget_pack(widget: &str, pack: &WidgetPack) -> Option<ParsedPack> {
    let mut stickers = Vec::new();
    for (index, sticker) in pack.stickers.iter().enumerate() {
        if stickers.len() >= MAX_STICKERS_PER_PACK {
            break;
        }
        stickers.extend(parse_image(&format!("#{index}"), sticker));
    }
    let name = bounded(pack.title.trim(), MAX_NAME);
    (!stickers.is_empty()).then(|| ParsedPack {
        id: pack_id(&["widget", widget, &pack.key]),
        name: if name.is_empty() {
            "Stickers".to_owned()
        } else {
            name
        },
        stickers,
    })
}

fn pack_id(parts: &[&str]) -> String {
    // JSON keeps arbitrary state keys and room IDs unambiguous.
    serde_json::to_string(parts).unwrap_or_default()
}

/// Synced room-pack state events, as `(state_key, content)`.
async fn room_pack_events(room: &Room, event_type: &str) -> Vec<(String, Value)> {
    let Ok(events) = room
        .get_state_events(StateEventType::from(event_type))
        .await
    else {
        return Vec::new();
    };
    events
        .into_iter()
        .filter_map(|event| {
            let RawAnySyncOrStrippedState::Sync(raw) = event else {
                return None;
            };
            let value: Value = serde_json::from_str(raw.json().get()).ok()?;
            let key = value.get("state_key")?.as_str()?.to_owned();
            let content = value.get("content")?.clone();
            Some((key, content))
        })
        .collect()
}

fn room_label(room: &Room, state_key: &str) -> String {
    let room_name = room.name().filter(|n| !n.trim().is_empty());
    match (room_name, state_key.is_empty()) {
        (Some(name), true) => name,
        (Some(name), false) => format!("{name} · {state_key}"),
        (None, true) => "Room stickers".to_owned(),
        (None, false) => state_key.to_owned(),
    }
}

impl ChatSession {
    async fn account_json(&self, event_type: &str) -> Option<Value> {
        let raw = self
            .client
            .account()
            .account_data_raw(GlobalAccountDataEventType::from(event_type))
            .await
            .ok()??;
        serde_json::from_str(raw.json().get()).ok()
    }

    async fn collect_packs(&self, room: &Room) -> (Vec<ParsedPack>, Vec<String>) {
        let mut packs = Vec::new();
        let mut notices = Vec::new();
        let mut seen = HashSet::new();
        let mut push = |pack: Option<ParsedPack>, packs: &mut Vec<ParsedPack>| {
            if let Some(pack) = pack
                && packs.len() < MAX_PACKS
                && seen.insert(pack.id.clone())
            {
                packs.push(pack);
            }
        };
        for event_type in USER_PACK_TYPES {
            if let Some(content) = self.account_json(event_type).await {
                push(
                    parse_pack(pack_id(&["user", event_type]), "Your stickers", &content),
                    &mut packs,
                );
            }
        }
        let widgets = self
            // Element keeps user widgets in `m.widgets` account data; each
            // entry is an `m.widget` event.
            .account_json("m.widgets")
            .await
            .map(|content| sticker_widget_urls(&content))
            .unwrap_or_default();
        for widget in widgets {
            match widget_packs(&widget).await {
                Ok(widget_packs) => {
                    for pack in &widget_packs {
                        push(convert_widget_pack(widget.as_str(), pack), &mut packs);
                    }
                }
                Err(notice) => notices.push(notice),
            }
        }
        for event_type in ROOM_PACK_TYPES {
            for (key, content) in room_pack_events(room, event_type).await {
                let id = pack_id(&["room", event_type, room.room_id().as_str(), &key]);
                push(
                    parse_pack(id, &room_label(room, &key), &content),
                    &mut packs,
                );
            }
        }
        let mut enabled = Vec::new();
        for event_type in ENABLED_ROOM_TYPES {
            let Some(rooms) = self
                .account_json(event_type)
                .await
                .and_then(|v| v.get("rooms").and_then(Value::as_object).cloned())
            else {
                continue;
            };
            for (room_id, keys) in rooms.into_iter().take(MAX_ENABLED_ROOMS) {
                let keys: HashSet<String> = keys
                    .as_object()
                    .map(|m| m.keys().cloned().collect())
                    .unwrap_or_default();
                enabled.push((room_id, keys));
            }
        }
        for (room_id, keys) in enabled.into_iter().take(MAX_ENABLED_ROOMS) {
            let Ok(id) = RoomId::parse(&room_id) else {
                continue;
            };
            if id == room.room_id() {
                continue;
            }
            let Some(source) = self.client.get_room(&id) else {
                continue;
            };
            for event_type in ROOM_PACK_TYPES {
                for (key, content) in room_pack_events(&source, event_type).await {
                    if !keys.contains(&key) {
                        continue;
                    }
                    let pack = pack_id(&["room", event_type, id.as_str(), &key]);
                    push(
                        parse_pack(pack, &room_label(&source, &key), &content),
                        &mut packs,
                    );
                }
            }
        }
        (packs, notices)
    }

    /// Sticker packs available in `room_id`: the user's own, their Element
    /// sticker widget's, the room's, then packs from other rooms the user
    /// enabled globally. Notices explain sources that could not be read.
    pub async fn sticker_packs(&self, room_id: String) -> Result<StickerCatalog, CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let (packs, notices) = self.collect_packs(&room).await;
        Ok(StickerCatalog {
            packs: packs.iter().map(ParsedPack::public).collect(),
            notices,
        })
    }

    async fn find_sticker(
        &self,
        room: &Room,
        pack: Option<&str>,
        matches: impl Fn(&ParsedSticker) -> bool,
    ) -> Option<ParsedSticker> {
        self.collect_packs(room)
            .await
            .0
            .into_iter()
            .filter(|p| pack.is_none_or(|id| p.id == id))
            .flat_map(|p| p.stickers)
            .find(matches)
    }

    /// A small preview of a sticker offered in this room. Only URIs from the
    /// room's current packs are fetched.
    pub async fn sticker_thumbnail(
        &self,
        room_id: String,
        url: String,
    ) -> Result<Option<Vec<u8>>, CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let Some(sticker) = self
            .find_sticker(&room, None, |s| s.url.as_str() == url)
            .await
        else {
            return Ok(None);
        };
        let media = self.client.media();
        let source = MediaSource::Plain(sticker.url);
        let thumbnail = MediaRequestParameters {
            source: source.clone(),
            format: MediaFormat::Thumbnail(MediaThumbnailSettings::new(
                128u32.into(),
                128u32.into(),
            )),
        };
        let bytes = match media.get_media_content(&thumbnail, true).await {
            Ok(bytes) => bytes,
            // Some servers cannot thumbnail animated or vector images.
            Err(_) => media
                .get_media_content(
                    &MediaRequestParameters {
                        source,
                        format: MediaFormat::File,
                    },
                    true,
                )
                .await
                .map_err(|_| {
                    CoreError::new(
                        CoreErrorKind::Network,
                        "Could not load this sticker preview.",
                        true,
                    )
                })?,
        };
        Ok((!bytes.is_empty() && bytes.len() <= MAX_THUMBNAIL_BYTES).then_some(bytes))
    }

    /// Queue an `m.sticker` event, in a thread when `thread_root` is set.
    pub async fn send_sticker(
        &self,
        room_id: String,
        pack_id: String,
        shortcode: String,
        thread_root: Option<String>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let sticker = self
            .find_sticker(&room, Some(&pack_id), |s| s.item.shortcode == shortcode)
            .await
            .ok_or_else(|| {
                CoreError::invalid(
                    "This sticker is no longer available. Reopen the sticker picker.",
                )
            })?;
        let content = AnyMessageLikeEventContent::Sticker(StickerEventContent::new(
            sticker.item.body,
            sticker.info.unwrap_or_default(),
            sticker.url,
        ));
        let _guard = self.lock_room(&room_id).await?;
        let result = if let Some(root) = thread_root {
            self.selected_thread(&room_id, &root)
                .await?
                .send(content)
                .await
                .map(|_| ())
                .map_err(|_| ())
        } else {
            room.send_queue()
                .send(content)
                .await
                .map(|_| ())
                .map_err(|_| ())
        };
        result.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not queue the sticker. Try again.",
                true,
            )
        })
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn usage_rules_follow_msc2545() {
        let content = json!({
            "pack": { "display_name": "Cats", "usage": ["emoticon"] },
            "images": {
                "wave": { "url": "mxc://example.org/wave", "usage": ["sticker"] },
                "smile": { "url": "mxc://example.org/smile" },
                "both": { "url": "mxc://example.org/both", "usage": ["sticker", "emoticon"] },
            }
        });
        let pack = parse_pack("p".into(), "fallback", &content).unwrap();
        assert_eq!(pack.name, "Cats");
        let codes: Vec<_> = pack
            .stickers
            .iter()
            .map(|s| s.item.shortcode.as_str())
            .collect();
        assert_eq!(codes, ["both", "wave"]);
    }

    #[test]
    fn packs_without_usage_offer_every_image() {
        let content = json!({
            "images": {
                "a": { "url": "mxc://example.org/a", "body": "A cat", "info": { "w": 256, "h": 256, "mimetype": "image/png" } },
                "b": { "url": "mxc://example.org/b", "usage": [] },
            }
        });
        let pack = parse_pack("p".into(), "Your stickers", &content).unwrap();
        assert_eq!(pack.name, "Your stickers");
        assert_eq!(pack.stickers.len(), 2);
        assert_eq!(pack.stickers[0].item.body, "A cat");
        assert_eq!(pack.stickers[1].item.body, "b");
        let info = pack.stickers[0].info.as_ref().unwrap();
        assert_eq!(info.mimetype.as_deref(), Some("image/png"));
    }

    #[test]
    fn invalid_entries_are_skipped() {
        let content = json!({
            "pack": { "usage": ["sticker"] },
            "images": {
                "nourl": {},
                "bad": { "url": "https://example.org/x.png" },
                "": { "url": "mxc://example.org/empty" },
                "ok": { "url": "mxc://example.org/ok" },
            }
        });
        let pack = parse_pack("p".into(), "x", &content).unwrap();
        assert_eq!(pack.stickers.len(), 1);
        assert_eq!(pack.stickers[0].item.url, "mxc://example.org/ok");
        assert!(parse_pack("p".into(), "x", &json!({ "images": {} })).is_none());
        assert!(
            parse_pack(
                "p".into(),
                "x",
                &json!({ "pack": { "usage": ["emoticon"] }, "images": { "a": { "url": "mxc://e/a" } } })
            )
            .is_none()
        );
    }

    #[test]
    fn widget_packs_keep_order_and_skip_invalid_media() {
        let pack = WidgetPack {
            key: "tg_cats".into(),
            title: " Cats ".into(),
            stickers: vec![
                json!({"body": "first", "url": "mxc://h.example/1", "info": {"mimetype": "image/png"}}),
                json!({"body": "web", "url": "https://h.example/2.png"}),
                json!({"url": "mxc://h.example/3"}),
            ],
        };
        let parsed = convert_widget_pack("https://h.example/web/", &pack).unwrap();
        assert_eq!(parsed.name, "Cats");
        assert_eq!(
            parsed.id,
            pack_id(&["widget", "https://h.example/web/", "tg_cats"])
        );
        let items: Vec<_> = parsed
            .stickers
            .iter()
            .map(|s| (s.item.shortcode.as_str(), s.item.body.as_str()))
            .collect();
        assert_eq!(items, [("#0", "first"), ("#2", "#2")]);
        assert!(parsed.stickers[0].info.is_some());
    }

    #[test]
    fn pack_ids_are_unambiguous() {
        assert_ne!(
            pack_id(&["room", "t", "!a:b", "c\",\"d"]),
            pack_id(&["room", "t", "!a:b\",\"c", "d"])
        );
    }
}
