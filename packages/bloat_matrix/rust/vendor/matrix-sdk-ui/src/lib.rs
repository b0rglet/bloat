// Copyright 2023 The Matrix.org Foundation C.I.C.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#![cfg_attr(target_family = "wasm", allow(clippy::arc_with_non_send_sync))]
#![cfg_attr(docsrs, feature(doc_cfg))]
#![recursion_limit = "256"]

pub use eyeball_im;
use ruma::html::HtmlSanitizerMode;

pub mod encryption_sync_service;
pub mod notification_client;
pub mod room_list_service;
#[cfg(feature = "experimental-search")]
pub mod search_service;
pub mod spaces;
pub mod sync_service;
pub mod timeline;

// Modified by Bloat: bound sanitization before parsing and keep concealed text
// out of plaintext-only previews when excessive markup has to be discarded.
fn bound_message_html(message: &mut ruma::events::room::message::MessageType) {
    use matrix_sdk::ruma::events::room::message::MessageType;
    let (body, formatted) = match message {
        MessageType::Text(text) => (&mut text.body, &mut text.formatted),
        MessageType::Notice(notice) => (&mut notice.body, &mut notice.formatted),
        MessageType::Emote(emote) => (&mut emote.body, &mut emote.formatted),
        _ => return,
    };
    let Some(rich) = formatted.as_mut() else {
        return;
    };
    if markup_within_budget(&rich.body) {
        return;
    }
    // HTML attribute names are ASCII case-insensitive. All valid spellings of
    // the spoiler attribute contain these literal bytes, regardless of quoting.
    if rich
        .body
        .as_bytes()
        .windows(b"data-mx-spoiler".len())
        .any(|name| name.eq_ignore_ascii_case(b"data-mx-spoiler"))
    {
        // Preserve an explicit reveal for reasonably sized fallback text
        // without handing the original over-budget markup to a parser.
        let mut concealed = String::from("<span data-mx-spoiler>");
        for c in body.chars() {
            match c {
                '<' => concealed.push_str("&lt;"),
                '>' => concealed.push_str("&gt;"),
                '&' => concealed.push_str("&amp;"),
                c => concealed.push(c),
            }
            if concealed.len() > 64_000 - "</span>".len() {
                *body = "[Spoiler]".to_owned();
                *formatted = None;
                return;
            }
        }
        concealed.push_str("</span>");
        *body = "[Spoiler]".to_owned();
        rich.body = concealed;
    } else {
        *formatted = None;
    }
}
// Line breaks are void elements and adjacent list items auto-close. They
// still count toward the absolute node budget. Keep structural markup within
// the lower limit before passing the text to the general HTML parser.
fn markup_within_budget(html: &str) -> bool {
    if html.len() > 64_000 {
        return false;
    }
    let mut structural = 0;
    for (i, (offset, _)) in html.match_indices('<').enumerate() {
        if i >= 2048 {
            return false;
        }
        let tag = &html[offset..];
        if !["<br>", "<br/>", "<br />", "<li>", "</li>"]
            .iter()
            .any(|token| tag.starts_with(token))
        {
            structural += 1;
            if structural > 128 {
                return false;
            }
        }
    }
    true
}

pub mod unable_to_decrypt_hook;

pub use self::{room_list_service::RoomListService, timeline::Timeline};

/// The default sanitizer mode used when sanitizing HTML.
const DEFAULT_SANITIZER_MODE: HtmlSanitizerMode = HtmlSanitizerMode::Compat;

#[cfg(test)]
matrix_sdk_test_utils::init_tracing_for_tests!();

#[cfg(feature = "uniffi")]
uniffi::setup_scaffolding!();

#[cfg(test)]
mod bloat_markup_tests {
    use ruma::events::room::message::{MessageType, TextMessageEventContent};

    #[test]
    fn over_budget_markup_keeps_plain_text_only_when_spoilers_are_absent() {
        assert!(super::markup_within_budget(&format!(
            "<ul>{}</ul>",
            "<li>line</li>".repeat(200)
        )));
        assert!(super::markup_within_budget(&format!(
            "{}<span data-mx-spoiler>text</span>",
            "<br />".repeat(130)
        )));
        let tags = "<b></b>".repeat(129);
        for (markup, expected) in [
            (
                format!("{tags}<span DATA-MX-SPOILER>surprise</span>"),
                "[Spoiler]",
            ),
            (tags.clone(), "surprise"),
        ] {
            let mut message = MessageType::Text(TextMessageEventContent::html("surprise", markup));
            super::bound_message_html(&mut message);
            let MessageType::Text(text) = message else {
                unreachable!()
            };
            assert_eq!(text.body, expected);
            if expected == "[Spoiler]" {
                assert_eq!(
                    text.formatted.unwrap().body,
                    "<span data-mx-spoiler>surprise</span>"
                );
            } else {
                assert!(text.formatted.is_none());
            }
        }
    }
}
