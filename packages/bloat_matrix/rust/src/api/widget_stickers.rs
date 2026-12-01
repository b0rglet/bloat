//! Sticker packs published by an Element sticker-picker widget.
//!
//! Element stores the widget in the user's `m.widgets` account data. Self-hosted
//! pickers (maunium/stickerpicker and compatible) publish static JSON next to
//! the widget page: `packs/index.json` lists pack files, each listing `mxc://`
//! stickers. Bloat reads those files directly instead of running the web page.
//! The fetch never carries Matrix credentials, is HTTPS-only, stays on the
//! widget's origin and is bounded in size, count and time.
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};

use serde_json::Value;
use sha2::{Digest, Sha256};
use url::Url;

use super::stickers::{MAX_NAME, MAX_STICKERS_PER_PACK, ParsedSticker, bounded, parse_image};

const MAX_INDEX_BYTES: usize = 256 * 1024;
const MAX_PACK_BYTES: usize = 2 * 1024 * 1024;
/// All pack files of one widget together; their stickers stay cached.
const MAX_WIDGET_BYTES: usize = 16 * 1024 * 1024;
const MAX_WIDGET_PACKS: usize = 64;
const MAX_WIDGETS: usize = 4;
const CACHE_TTL: Duration = Duration::from_secs(10 * 60);
const FAILURE_TTL: Duration = Duration::from_secs(60);

/// A widget pack before conversion into the shared pack representation.
#[derive(Clone, Debug)]
pub(super) struct WidgetPack {
    pub(super) key: String,
    pub(super) title: String,
    /// At most [`MAX_STICKERS_PER_PACK`] distinct stickers, each with only the
    /// fields a sticker event uses.
    pub(super) stickers: Vec<ParsedSticker>,
}

/// The sticker-picker page URLs in `m.widget` account data content.
pub(super) fn sticker_widget_urls(content: &Value) -> Vec<Url> {
    let Some(widgets) = content.as_object() else {
        return Vec::new();
    };
    widgets
        .values()
        .filter_map(|widget| {
            let inner = widget.get("content")?;
            if inner.get("type")?.as_str()? != "m.stickerpicker" {
                return None;
            }
            let url = Url::parse(inner.get("url")?.as_str()?).ok()?;
            (url.scheme() == "https" && url.host_str().is_some()).then_some(url)
        })
        .take(MAX_WIDGETS)
        .collect()
}

/// The pack index beside a widget page, resolved as the page itself would.
pub(super) fn index_url(widget: &Url) -> Option<Url> {
    let mut page = widget.clone();
    // Query and fragment hold Element template values such as `$theme`.
    page.set_query(None);
    page.set_fragment(None);
    page.join("packs/index.json").ok()
}

fn same_origin(base: &Url, candidate: &Url) -> bool {
    candidate.scheme() == "https" && candidate.origin() == base.origin()
}

/// Pack file URLs listed by an index, limited to the widget's origin.
pub(super) fn pack_urls(index: &Url, content: &Value) -> Vec<Url> {
    let Some(packs) = content.get("packs").and_then(Value::as_array) else {
        return Vec::new();
    };
    packs
        .iter()
        .filter_map(Value::as_str)
        .filter_map(|name| index.join(name).ok())
        .filter(|url| same_origin(index, url))
        .take(MAX_WIDGET_PACKS)
        .collect()
}

/// One pack file. Returns `None` when it is not a sticker pack.
///
/// Widget packs have no shortcodes. Bind the selection to the media and label
/// so a pack refresh cannot redirect a queued choice to a different sticker.
pub(super) fn parse_widget_pack(source: &Url, content: &Value) -> Option<WidgetPack> {
    let mut stickers = Vec::new();
    let mut seen = HashSet::new();
    for image in content.get("stickers")?.as_array()? {
        if stickers.len() >= MAX_STICKERS_PER_PACK {
            break;
        }
        let Some(mut sticker) = parse_image("Sticker", image) else {
            continue;
        };
        let key = Sha256::new()
            .chain_update(sticker.url.as_str())
            .chain_update([0])
            .chain_update(&sticker.item.body)
            .finalize();
        if seen.insert(key) {
            sticker.item.shortcode = format!("{key:x}");
            stickers.push(sticker);
        }
    }
    let key = content
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty() && id.len() <= 200)
        .map(str::to_owned)
        .unwrap_or_else(|| source.path().to_owned());
    let title = bounded(
        content
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or("Stickers")
            .trim(),
        MAX_NAME,
    );
    Some(WidgetPack {
        key,
        title,
        stickers,
    })
}

fn http() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .user_agent("Bloat sticker reader")
        .https_only(true)
        .min_tls_version(reqwest::tls::Version::TLS_1_2)
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            let same_origin = attempt.previous().len() < 3
                && attempt
                    .previous()
                    .first()
                    .is_some_and(|first| same_origin(first, attempt.url()));
            if same_origin {
                attempt.follow()
            } else {
                attempt.stop()
            }
        }))
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(20))
        .build()
        .map_err(|_| "Could not start the sticker download client.".to_owned())
}

/// The JSON at `url` and its size in bytes.
async fn fetch_json(
    http: &reqwest::Client,
    url: &Url,
    limit: usize,
) -> Result<(Value, usize), String> {
    let host = url.host_str().unwrap_or("the sticker server");
    let mut response = http
        .get(url.clone())
        .send()
        .await
        .map_err(|_| format!("Could not reach {host}."))?;
    if !response.status().is_success() {
        return Err(format!(
            "{host} returned {} for {}.",
            response.status().as_u16(),
            url.path()
        ));
    }
    if response
        .content_length()
        .is_some_and(|length| length > limit as u64)
    {
        return Err(format!("A sticker file on {host} is too large."));
    }
    let mut body = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| format!("The download from {host} was interrupted."))?
    {
        if body.len() + chunk.len() > limit {
            return Err(format!("A sticker file on {host} is too large."));
        }
        body.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&body)
        .map(|value| (value, body.len()))
        .map_err(|_| format!("{host} returned an unreadable sticker list."))
}

/// The latest result, and the packs last loaded, which a failed refresh
/// keeps for sends.
type CacheEntry = (
    Instant,
    Result<Arc<Vec<WidgetPack>>, String>,
    Option<Arc<Vec<WidgetPack>>>,
);

fn cache() -> &'static Mutex<HashMap<String, CacheEntry>> {
    static CACHE: OnceLock<Mutex<HashMap<String, CacheEntry>>> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

/// Packs behind one widget, cached briefly so picker opens, previews and sends
/// do not refetch. A failing pack file is skipped when others load. `stale`
/// accepts the packs last loaded however old they are, even after a failed
/// refresh, as a send does for the sticker the picker showed.
pub(super) async fn widget_packs(
    widget: &Url,
    stale: bool,
) -> Result<Arc<Vec<WidgetPack>>, String> {
    let index = index_url(widget).ok_or("The sticker widget address is invalid.")?;
    let key = index.to_string();
    if let Some((at, result, loaded)) = cache().lock().ok().and_then(|c| c.get(&key).cloned()) {
        if stale && let Some(loaded) = loaded {
            return Ok(loaded);
        }
        let ttl = if result.is_ok() {
            CACHE_TTL
        } else {
            FAILURE_TTL
        };
        if at.elapsed() < ttl {
            return result;
        }
    }
    let result = async {
        let http = http()?;
        let (listing, _) = fetch_json(&http, &index, MAX_INDEX_BYTES)
            .await
            .map_err(|error| format!("Element's sticker widget could not be read: {error}"))?;
        let urls = pack_urls(&index, &listing);
        if urls.is_empty() {
            return Err(
                "Element's sticker widget does not publish a sticker pack list Bloat can read."
                    .to_owned(),
            );
        }
        let mut packs = Vec::new();
        let mut first_error = None;
        let mut budget = MAX_WIDGET_BYTES;
        for url in urls {
            if budget == 0 {
                break;
            }
            match fetch_json(&http, &url, budget.min(MAX_PACK_BYTES)).await {
                Ok((content, size)) => {
                    budget -= size;
                    packs.extend(parse_widget_pack(&url, &content));
                }
                Err(error) => {
                    first_error.get_or_insert(error);
                }
            }
        }
        match (packs.is_empty(), first_error) {
            (true, Some(error)) => Err(format!(
                "Element's sticker packs could not be loaded: {error}"
            )),
            _ => Ok(Arc::new(packs)),
        }
    }
    .await;
    if let Ok(mut cache) = cache().lock() {
        let loaded = match &result {
            Ok(packs) => Some(packs.clone()),
            Err(_) => cache.get(&key).and_then(|(_, _, loaded)| loaded.clone()),
        };
        cache.insert(key, (Instant::now(), result.clone(), loaded));
    }
    result
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn finds_only_https_sticker_picker_widgets() {
        let content = json!({
            "stickerpicker": {
                "content": {
                    "type": "m.stickerpicker",
                    "url": "https://stickers.example.org/web/?theme=$theme",
                    "name": "Stickerpicker"
                },
                "state_key": "stickerpicker",
                "type": "m.widget"
            },
            "plain": { "content": { "type": "m.stickerpicker", "url": "http://insecure.example/" } },
            "other": { "content": { "type": "m.custom", "url": "https://x.example/" } }
        });
        let urls = sticker_widget_urls(&content);
        assert_eq!(urls.len(), 1);
        assert_eq!(
            index_url(&urls[0]).unwrap().as_str(),
            "https://stickers.example.org/web/packs/index.json"
        );
    }

    #[test]
    fn reads_elements_m_widgets_account_data() {
        // The shape Element writes, including its widget ID keys.
        let content = json!({
            "304abb43-44aa-43be-9518-d519b9aade65": {
                "content": {
                    "id": "304abb43-44aa-43be-9518-d519b9aade65",
                    "type": "m.stickerpicker",
                    "url": "https://cypherstack.github.io/stickerpicker/web/?theme=$theme",
                    "data": {},
                    "creatorUserId": "@diego:cypherstack.com",
                    "name": "Stickerpack"
                },
                "sender": "@diego:cypherstack.com",
                "state_key": "304abb43-44aa-43be-9518-d519b9aade65",
                "type": "m.widget",
                "id": "304abb43-44aa-43be-9518-d519b9aade65"
            }
        });
        let urls = sticker_widget_urls(&content);
        assert_eq!(
            index_url(&urls[0]).unwrap().as_str(),
            "https://cypherstack.github.io/stickerpicker/web/packs/index.json"
        );
    }

    #[test]
    fn index_resolution_matches_the_widget_page() {
        let page = Url::parse("https://h.example/a/index.html?x=1#f").unwrap();
        assert_eq!(
            index_url(&page).unwrap().as_str(),
            "https://h.example/a/packs/index.json"
        );
    }

    #[test]
    fn pack_files_stay_on_the_widget_origin() {
        let index = Url::parse("https://h.example/web/packs/index.json").unwrap();
        let urls = pack_urls(
            &index,
            &json!({
                "homeserver_url": "https://matrix.example",
                "packs": ["cats.json", "/other/dogs.json", "https://evil.example/x.json", "http://h.example/y.json", 7]
            }),
        );
        let urls: Vec<_> = urls.iter().map(Url::as_str).collect();
        assert_eq!(
            urls,
            [
                "https://h.example/web/packs/cats.json",
                "https://h.example/other/dogs.json"
            ]
        );
    }

    #[test]
    fn a_pack_keeps_only_the_stickers_it_can_offer() {
        let source = Url::parse("https://h.example/web/packs/big.json").unwrap();
        // Values the picker never uses, then more stickers than it offers,
        // each carrying fields it does not read.
        let mut stickers = vec![
            json!(0),
            json!([0, 0, 0]),
            json!({"url": "https://h.example/x.png"}),
        ];
        stickers.extend((0..600).map(|index| {
            json!({
                "body": format!("Sticker {index}"), "url": format!("mxc://h.example/{index}"),
                "msgtype": "m.sticker", "id": "x".repeat(1000),
                "net.maunium.telegram.sticker": {"pack": {"id": "p"}, "emoticons": vec!["😺"; 50]},
                "info": {"w": 256, "h": 256, "size": 4096, "mimetype": "image/png"}
            })
        }));
        let pack =
            parse_widget_pack(&source, &json!({"title": "Big", "stickers": stickers})).unwrap();
        assert_eq!(pack.stickers.len(), 500);
        assert_eq!(pack.stickers[0].item.body, "Sticker 0");
        assert_eq!(pack.stickers[499].url.as_str(), "mxc://h.example/499");
        // A long title is cut to what the picker shows.
        let long = parse_widget_pack(
            &source,
            &json!({"title": "x".repeat(1_000_000), "stickers": []}),
        )
        .unwrap();
        assert_eq!(long.title.len(), MAX_NAME);
    }

    #[tokio::test]
    async fn cached_packs_are_shared_and_a_send_accepts_expired_ones() {
        // Nothing listens on port 1, so any fetch fails at once.
        let widget = Url::parse("https://127.0.0.1:1/cache-test/").unwrap();
        let key = index_url(&widget).unwrap().to_string();
        let source = Url::parse("https://127.0.0.1:1/cache-test/packs/cats.json").unwrap();
        let packs = Arc::new(vec![
            parse_widget_pack(
                &source,
                &json!({"title": "Cats", "stickers": [{"url": "mxc://h.example/cat"}]}),
            )
            .unwrap(),
        ]);
        let insert = |at: Instant| {
            cache()
                .lock()
                .unwrap()
                .insert(key.clone(), (at, Ok(packs.clone()), Some(packs.clone())));
        };
        // A lookup shares the cached packs instead of copying them.
        insert(Instant::now());
        let hit = widget_packs(&widget, false).await.unwrap();
        assert!(Arc::ptr_eq(&hit, &packs));
        // Once expired, a send still uses what the picker showed, while the
        // picker itself loads the packs again.
        insert(Instant::now() - CACHE_TTL - Duration::from_secs(1));
        let stale = widget_packs(&widget, true).await.unwrap();
        assert!(Arc::ptr_eq(&stale, &packs));
        assert!(widget_packs(&widget, false).await.is_err());
        // That failed refresh does not take the packs away from a send, while
        // the picker keeps showing the failure until it may try again.
        let kept = widget_packs(&widget, true).await.unwrap();
        assert!(Arc::ptr_eq(&kept, &packs));
        assert!(widget_packs(&widget, false).await.is_err());
        // A widget that never loaded has nothing to send from.
        let never = Url::parse("https://127.0.0.1:1/never-loaded/").unwrap();
        assert!(widget_packs(&never, true).await.is_err());
    }

    #[test]
    fn parses_maunium_pack_files() {
        let source = Url::parse("https://h.example/web/packs/cats.json").unwrap();
        let pack = parse_widget_pack(
            &source,
            &json!({
                "title": "Cats",
                "id": "tg_cats",
                "stickers": [{
                    "body": "😺", "msgtype": "m.sticker", "id": "mxc://h.example/a",
                    "url": "mxc://h.example/a",
                    "info": {"w": 256, "h": 256, "mimetype": "image/png"}
                }]
            }),
        )
        .unwrap();
        assert_eq!(pack.key, "tg_cats");
        assert_eq!(pack.title, "Cats");
        assert_eq!(pack.stickers.len(), 1);
        assert!(parse_widget_pack(&source, &json!({"title": "x"})).is_none());
    }
}
