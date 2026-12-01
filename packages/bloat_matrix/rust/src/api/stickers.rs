//! MSC2545 image packs, read from SDK-synced account data and room state.
//!
//! Packs are parsed as JSON rather than through Ruma's typed structs because
//! deployed clients still write the unstable `im.ponies.*` events, which carry
//! per-image `usage` that the stable types omit. Dart only ever sees opaque pack
//! IDs and plain `mxc://` URIs. Thumbnails use the room catalog's preview
//! index. Sends resolve the chosen sticker again from its pack.
use std::{
    collections::{HashMap, HashSet, VecDeque},
    time::{Duration, Instant},
};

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
use serde::Deserialize;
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
pub(super) const MAX_STICKERS_PER_PACK: usize = 500;
const MAX_SHORTCODE: usize = 100;
const MAX_BODY: usize = 500;
pub(super) const MAX_NAME: usize = 100;
const MAX_THUMBNAIL_BYTES: usize = 1024 * 1024;

#[derive(Clone, Debug)]
pub(super) struct ParsedSticker {
    pub(super) item: StickerItem,
    pub(super) url: OwnedMxcUri,
    /// The entry's `info`, when it is a valid `ImageInfo`, as JSON text. Kept
    /// typed, a pack's nested maps and lists would take many times its size.
    info: Option<String>,
    /// The byte size that `info` declares.
    declared_size: Option<u64>,
}

impl ParsedSticker {
    fn image_info(&self) -> Option<ImageInfo> {
        serde_json::from_str(self.info.as_deref()?).ok()
    }
}

struct ParsedPack {
    id: String,
    name: String,
    stickers: Vec<ParsedSticker>,
}

/// A media URI offered by a room's current packs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Offer {
    /// The byte size the pack entries declare, known only when every entry
    /// offering this URI states one. Differing declarations keep the largest.
    declared_size: Option<u64>,
}

impl Offer {
    /// The SDK cannot bound a download, so a whole-file preview is fetched
    /// only when the pack declares that the file fits the preview limit.
    fn whole_file_fits(self) -> bool {
        self.declared_size
            .is_some_and(|size| size > 0 && size <= MAX_THUMBNAIL_BYTES as u64)
    }
}

/// Media offered by recently opened pickers on this timeline view. The cache
/// contains only validated MXC identifiers and their declared sizes, never
/// thumbnail bytes or send data.
#[derive(Default)]
pub(super) struct StickerPreviewIndex {
    rooms: VecDeque<(String, Instant, HashMap<String, Offer>)>,
}

impl StickerPreviewIndex {
    fn replace(&mut self, room: &str, packs: &[ParsedPack]) {
        self.rooms.retain(|(id, _, _)| id != room);
        self.rooms.truncate(1);
        let mut offers = HashMap::new();
        for sticker in packs.iter().flat_map(|p| &p.stickers) {
            let declared_size = sticker.declared_size;
            offers
                .entry(sticker.item.url.clone())
                .and_modify(|offer: &mut Offer| {
                    offer.declared_size = offer
                        .declared_size
                        .zip(declared_size)
                        .map(|(known, other)| known.max(other));
                })
                .or_insert(Offer { declared_size });
        }
        self.rooms
            .push_front((room.to_owned(), Instant::now(), offers));
    }

    /// `None` when this room has no recent catalog; otherwise its offer for
    /// `url`, if any.
    fn lookup(&self, room: &str, url: &str) -> Option<Option<Offer>> {
        let (_, _, offers) = self
            .rooms
            .iter()
            .find(|(id, loaded, _)| id == room && loaded.elapsed() < Duration::from_secs(600))?;
        Some(offers.get(url).copied())
    }

    async fn offers(
        &mut self,
        room: &str,
        url: &str,
        load: impl Future<Output = (Vec<ParsedPack>, Vec<String>)>,
    ) -> Option<Offer> {
        if let Some(offer) = self.lookup(room, url) {
            return offer;
        }
        self.replace(room, &load.await.0);
        self.lookup(room, url).flatten()
    }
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

pub(super) fn bounded(value: &str, limit: usize) -> String {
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
pub(super) fn parse_image(shortcode: &str, image: &Value) -> Option<ParsedSticker> {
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
    let (info, declared_size) = image
        .get("info")
        .and_then(|value| {
            let info = ImageInfo::deserialize(value).ok()?;
            Some((Some(value.to_string()), info.size.map(u64::from)))
        })
        .unwrap_or_default();
    Some(ParsedSticker {
        item: StickerItem {
            shortcode: shortcode.to_owned(),
            body,
            url: url.to_string(),
        },
        url,
        info,
        declared_size,
    })
}

fn convert_widget_pack(widget: &str, pack: &WidgetPack) -> Option<ParsedPack> {
    (!pack.stickers.is_empty()).then(|| ParsedPack {
        id: pack_id(&["widget", widget, &pack.key]),
        name: if pack.title.is_empty() {
            "Stickers".to_owned()
        } else {
            pack.title.clone()
        },
        stickers: pack.stickers.clone(),
    })
}

/// The widget that a chosen pack ID names, if it names one.
fn widget_of_pack(pack: &str) -> Option<String> {
    match serde_json::from_str::<Vec<String>>(pack).ok()?.as_slice() {
        [kind, widget, _] if kind == "widget" => Some(widget.clone()),
        _ => None,
    }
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

    /// Every pack for the picker, or for a send only the packs that can hold
    /// `chosen`: a send never waits on a sticker widget it does not use.
    async fn collect_packs(
        &self,
        room: &Room,
        chosen: Option<&str>,
    ) -> (Vec<ParsedPack>, Vec<String>) {
        let chosen_widget = chosen.map(widget_of_pack);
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
            if chosen_widget
                .as_ref()
                .is_some_and(|chosen| chosen.as_deref() != Some(widget.as_str()))
            {
                continue;
            }
            // A send accepts the packs the picker showed, even once expired.
            match widget_packs(&widget, chosen.is_some()).await {
                Ok(widget_packs) => {
                    for pack in widget_packs.iter() {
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
        let mut previews = self.sticker_previews.lock().await;
        let (packs, notices) = self.collect_packs(&room, None).await;
        previews.replace(&room_id, &packs);
        drop(previews);
        Ok(StickerCatalog {
            packs: packs.iter().map(ParsedPack::public).collect(),
            notices,
        })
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
        // A standalone request can populate a cold index. Concurrent tiles share
        // that refresh, and hold no catalog lock while downloading their media.
        let Some(offer) = self
            .sticker_previews
            .lock()
            .await
            .offers(&room_id, &url, self.collect_packs(&room, None))
            .await
        else {
            return Ok(None);
        };
        let media = self.client.media();
        let source = MediaSource::Plain(OwnedMxcUri::from(url));
        let thumbnail = MediaRequestParameters {
            source: source.clone(),
            format: MediaFormat::Thumbnail(MediaThumbnailSettings::new(
                128u32.into(),
                128u32.into(),
            )),
        };
        let preview = |bytes: Vec<u8>| {
            (!bytes.is_empty() && bytes.len() <= MAX_THUMBNAIL_BYTES).then_some(bytes)
        };
        // A transient failure is reported, not cached as "no preview", so the
        // picker asks again; only lasting refusals mean there is none.
        let unavailable = || {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not load this sticker preview.",
                true,
            )
        };
        let thumbnail_lasting = match media.get_media_content(&thumbnail, true).await {
            Ok(bytes) => return Ok(preview(bytes)),
            Err(error) => super::media::lasting_media_failure(&error),
        };
        // Some servers cannot thumbnail animated or vector images, and some
        // answer that with a server error. Only a file that its pack declares
        // small enough is fetched instead, through the SDK's media cache and
        // never more than the preview limit, whatever the pack declared.
        if !offer.whole_file_fits() {
            return if thumbnail_lasting {
                Ok(None)
            } else {
                Err(unavailable())
            };
        }
        let original = MediaRequestParameters {
            source,
            format: MediaFormat::File,
        };
        match super::media::with_file_limit(
            MAX_THUMBNAIL_BYTES,
            media.get_media_content(&original, true),
        )
        .await
        {
            Ok(bytes) => Ok(preview(bytes)),
            Err(error) if thumbnail_lasting && super::media::lasting_media_failure(&error) => {
                Ok(None)
            }
            Err(_) => Err(unavailable()),
        }
    }

    /// Queue an `m.sticker` event, in a thread when `thread_root` is set.
    pub async fn send_sticker(
        &self,
        room_id: String,
        pack_id: String,
        shortcode: String,
        expected_url: String,
        thread_root: Option<String>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        if self.view_only && thread_root.is_none() {
            return Err(CoreError::invalid(
                "Choose an open thread to send a sticker from this view.",
            ));
        }
        let room = self.room(&room_id)?;
        let sticker = self
            .collect_packs(&room, Some(&pack_id))
            .await
            .0
            .into_iter()
            .find(|p| p.id == pack_id)
            .and_then(|p| {
                p.stickers
                    .into_iter()
                    .find(|s| s.item.shortcode == shortcode && s.item.url == expected_url)
            })
            .ok_or_else(|| {
                CoreError::invalid(
                    "This sticker is no longer available. Reopen the sticker picker.",
                )
            })?;
        let content = AnyMessageLikeEventContent::Sticker(StickerEventContent::new(
            sticker.item.body.clone(),
            sticker.image_info().unwrap_or_default(),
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
        let info = pack.stickers[0].image_info().unwrap();
        assert_eq!(info.mimetype.as_deref(), Some("image/png"));
        assert!(pack.stickers[1].image_info().is_none());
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
        let source = url::Url::parse("https://h.example/web/packs/cats.json").unwrap();
        let mut stickers = vec![
            json!({"body": "first", "url": "mxc://h.example/1", "info": {"mimetype": "image/png"}}),
            json!({"body": "web", "url": "https://h.example/2.png"}),
            json!({"url": "mxc://h.example/3"}),
        ];
        let pack = |stickers: &[Value]| {
            super::super::widget_stickers::parse_widget_pack(
                &source,
                &json!({"id": "tg_cats", "title": " Cats ", "stickers": stickers}),
            )
            .unwrap()
        };
        let parsed = convert_widget_pack("https://h.example/web/", &pack(&stickers)).unwrap();
        assert_eq!(parsed.name, "Cats");
        assert_eq!(
            parsed.id,
            pack_id(&["widget", "https://h.example/web/", "tg_cats"])
        );
        assert_eq!(parsed.stickers.len(), 2);
        assert_eq!(parsed.stickers[0].item.body, "first");
        assert_eq!(parsed.stickers[1].item.body, "Sticker");
        stickers.reverse();
        stickers.push(stickers[0].clone());
        let refreshed = convert_widget_pack("https://h.example/web/", &pack(&stickers)).unwrap();
        assert_eq!(refreshed.stickers.len(), 2);
        assert_eq!(
            parsed.stickers[0].item.shortcode,
            refreshed.stickers[1].item.shortcode
        );
        assert_ne!(
            parsed.stickers[0].item.shortcode,
            refreshed.stickers[0].item.shortcode
        );
        assert!(parsed.stickers[0].image_info().is_some());
    }

    #[test]
    fn preview_index_is_scoped_bounded_and_replaced_on_catalog_refresh() {
        let mut index = StickerPreviewIndex::default();
        let packs = [parse_pack(
            "p".into(),
            "Pack",
            &json!({
                "images": {"cat": {"url":"mxc://example.org/cat"}}
            }),
        )
        .unwrap()];
        let url = "mxc://example.org/cat";
        let offered = |index: &StickerPreviewIndex, room, url| {
            index.lookup(room, url).map(|offer| offer.is_some())
        };
        index.replace("a", &packs);
        index.replace("b", &[]);
        assert_eq!(offered(&index, "a", url), Some(true));
        assert_eq!(
            offered(&index, "a", "mxc://example.org/unlisted"),
            Some(false)
        );
        assert_eq!(offered(&index, "b", url), Some(false));
        index.replace("a", &[]);
        assert_eq!(offered(&index, "a", url), Some(false));
        index.replace("c", &packs);
        assert_eq!(offered(&index, "b", url), None);
    }

    #[test]
    fn whole_file_previews_need_every_entry_to_declare_a_small_size() {
        let pack = |id: &str, images: Value| {
            parse_pack(id.into(), "Pack", &json!({ "images": images })).unwrap()
        };
        let packs = [
            pack(
                "a",
                json!({
                    "small": {"url": "mxc://e/small", "info": {"size": 4096}},
                    "limit": {"url": "mxc://e/limit", "info": {"size": MAX_THUMBNAIL_BYTES}},
                    "large": {"url": "mxc://e/large", "info": {"size": MAX_THUMBNAIL_BYTES + 1}},
                    "empty": {"url": "mxc://e/empty", "info": {"size": 0}},
                    "unsized": {"url": "mxc://e/unsized", "info": {"mimetype": "image/png"}},
                    "bare": {"url": "mxc://e/bare"},
                    "mixed": {"url": "mxc://e/mixed", "info": {"size": 4096}},
                    "disputed": {"url": "mxc://e/disputed", "info": {"size": 4096}},
                }),
            ),
            pack(
                "b",
                json!({
                    "mixed": {"url": "mxc://e/mixed"},
                    "disputed": {"url": "mxc://e/disputed", "info": {"size": 50_000_000}},
                    "again": {"url": "mxc://e/small", "info": {"size": 2048}},
                }),
            ),
        ];
        let mut index = StickerPreviewIndex::default();
        index.replace("room", &packs);
        let fits = |name: &str| {
            index
                .lookup("room", &format!("mxc://e/{name}"))
                .flatten()
                .map(Offer::whole_file_fits)
        };
        assert_eq!(fits("small"), Some(true));
        assert_eq!(fits("limit"), Some(true));
        for name in ["large", "empty", "unsized", "bare", "mixed", "disputed"] {
            assert_eq!(fits(name), Some(false), "{name}");
        }
        assert_eq!(fits("unlisted"), None);
        assert_eq!(
            index.lookup("room", "mxc://e/small").flatten(),
            Some(Offer {
                declared_size: Some(4096)
            })
        );
    }

    #[tokio::test]
    async fn a_sheet_of_thumbnail_requests_collects_the_catalog_once() {
        let index = tokio::sync::Mutex::new(StickerPreviewIndex::default());
        let loads = std::sync::atomic::AtomicUsize::new(0);
        let requests = (0..100).map(|i| {
            let index = &index;
            let loads = &loads;
            async move {
                let url = format!("mxc://example.org/{i}");
                let offered = index
                    .lock()
                    .await
                    .offers("room", &url, async {
                        loads.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                        tokio::task::yield_now().await;
                        let images: serde_json::Map<_, _> = (0..90)
                            .map(|j| {
                                (
                                    j.to_string(),
                                    json!({"url": format!("mxc://example.org/{j}")}),
                                )
                            })
                            .collect();
                        (
                            vec![
                                parse_pack("p".into(), "Pack", &json!({"images":images})).unwrap(),
                            ],
                            vec![],
                        )
                    })
                    .await;
                assert_eq!(offered.is_some(), i < 90);
            }
        });
        futures_util::future::join_all(requests).await;
        assert_eq!(loads.load(std::sync::atomic::Ordering::Relaxed), 1);
    }

    #[test]
    fn pack_ids_are_unambiguous() {
        assert_ne!(
            pack_id(&["room", "t", "!a:b", "c\",\"d"]),
            pack_id(&["room", "t", "!a:b\",\"c", "d"])
        );
    }
}
