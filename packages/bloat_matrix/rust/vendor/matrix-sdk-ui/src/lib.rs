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

// Modified by Bloat: formatted bodies reach the HTML parser only within this
// budget. The parser re-creates every open formatting element (b, a, code, ...)
// in each block that follows it, and the sanitizer and renderers recurse over
// the tree, so the work depends on the structure of the markup, not on its
// length.
//
// The rule: at most 64,000 bytes, and either
//  * at most 128 '<' characters of any kind, or
//  * at most 2,048 '<' characters in strictly nested markup with at most 64
//    open elements, of which at most 8 are formatting elements.
//
// Strictly nested markup has no comments, doctypes or processing instructions;
// every end tag closes the most recently opened element that is still open;
// and it has no element that switches the tokenizer or the insertion mode
// (raw text, RCDATA, plaintext, SVG and MathML, template, select). Tags are
// found exactly as the HTML tokenizer finds them, including quoted attribute
// values that contain '<' or '>'. The parser then never holds more open
// elements than the scanner (apart from table sections it implies), and its
// list of active formatting elements never exceeds the scanner's count. Each
// re-creation therefore adds at most 8 nodes, once per tag at most.
//
// The same rule is implemented in Dart in
// apps/bloat/lib/features/timeline/markup_budget.dart (withinMarkupBudget).
// Keep both exactly equivalent: the same limits, the same tokenization (ASCII
// letters start a tag name, tag names compare ASCII case-insensitively) and the
// same void, formatting and refused element lists.
const MAX_MARKUP_BYTES: usize = 64_000;
const ANY_MARKUP: usize = 128;
const NESTED_MARKUP: usize = 2048;
const MAX_DEPTH: usize = 64;
const MAX_FORMATTING: usize = 8;

/// Elements the parser inserts without keeping them open.
const VOID_ELEMENTS: &[&str] = &[
    "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "img", "input",
    "keygen", "link", "meta", "param", "source", "track", "wbr",
];

/// The HTML parser's formatting elements, which it re-creates in later blocks.
const FORMATTING_ELEMENTS: &[&str] = &[
    "a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt", "u",
];

/// Elements whose content the scanner does not model.
const REFUSED_ELEMENTS: &[&str] = &[
    "iframe",
    "math",
    "noembed",
    "noframes",
    "noscript",
    "optgroup",
    "option",
    "plaintext",
    "script",
    "select",
    "style",
    "svg",
    "template",
    "textarea",
    "title",
    "xmp",
];

fn markup_within_budget(html: &str) -> bool {
    if html.len() > MAX_MARKUP_BYTES {
        return false;
    }
    let markup = html.bytes().filter(|&byte| byte == b'<').count();
    markup <= ANY_MARKUP || (markup <= NESTED_MARKUP && strictly_nested(html.as_bytes()))
}

fn is_one_of(name: &[u8], names: &[&str]) -> bool {
    names
        .iter()
        .any(|candidate| name.eq_ignore_ascii_case(candidate.as_bytes()))
}

fn is_space(byte: u8) -> bool {
    matches!(byte, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ')
}

fn strictly_nested(html: &[u8]) -> bool {
    let mut open: Vec<&[u8]> = Vec::new();
    let mut formatting = 0;
    let mut cursor = 0;
    while let Some(offset) = html[cursor..].iter().position(|&byte| byte == b'<') {
        let less_than = cursor + offset;
        let mut i = less_than + 1;
        let closing = html.get(i) == Some(&b'/');
        if closing {
            i += 1;
        }
        let next = html.get(i).copied();
        if !next.is_some_and(|byte| byte.is_ascii_alphabetic()) {
            // Comments, doctypes, bogus comments and `</>` are not modelled.
            // Any other '<' is text.
            if closing || matches!(next, Some(b'!' | b'?')) {
                return false;
            }
            cursor = less_than + 1;
            continue;
        }
        let start = i;
        while i < html.len() && !is_space(html[i]) && html[i] != b'/' && html[i] != b'>' {
            i += 1;
        }
        let name = &html[start..i];
        // The parser drops a tag that the input ends inside.
        let Some(end) = tag_end(html, i) else {
            return true;
        };
        if closing {
            if !open
                .last()
                .is_some_and(|top| top.eq_ignore_ascii_case(name))
            {
                return false;
            }
            open.pop();
            if is_one_of(name, FORMATTING_ELEMENTS) {
                formatting -= 1;
            }
        } else if is_one_of(name, REFUSED_ELEMENTS) {
            return false;
        } else if !is_one_of(name, VOID_ELEMENTS) {
            open.push(name);
            if open.len() > MAX_DEPTH {
                return false;
            }
            if is_one_of(name, FORMATTING_ELEMENTS) {
                formatting += 1;
                if formatting > MAX_FORMATTING {
                    return false;
                }
            }
        }
        cursor = end;
    }
    true
}

/// The index after the '>' that ends a tag whose name ends at `i`, or `None`
/// when the input ends first. The self-closing and after-quoted-value states
/// behave like the before-attribute-name state for finding the end.
fn tag_end(html: &[u8], mut i: usize) -> Option<usize> {
    enum State {
        BeforeAttribute,
        AttributeName,
        AfterAttributeName,
        BeforeValue,
        DoubleQuoted,
        SingleQuoted,
        Unquoted,
    }
    let mut state = State::BeforeAttribute;
    while i < html.len() {
        let byte = html[i];
        i += 1;
        state = match state {
            State::BeforeAttribute => match byte {
                b'>' => return Some(i),
                b'/' => State::BeforeAttribute,
                byte if is_space(byte) => State::BeforeAttribute,
                _ => State::AttributeName,
            },
            State::AttributeName => match byte {
                b'>' => return Some(i),
                b'/' => State::BeforeAttribute,
                b'=' => State::BeforeValue,
                byte if is_space(byte) => State::AfterAttributeName,
                _ => State::AttributeName,
            },
            State::AfterAttributeName => match byte {
                b'>' => return Some(i),
                b'/' => State::BeforeAttribute,
                b'=' => State::BeforeValue,
                byte if is_space(byte) => State::AfterAttributeName,
                _ => State::AttributeName,
            },
            State::BeforeValue => match byte {
                b'>' => return Some(i),
                b'"' => State::DoubleQuoted,
                b'\'' => State::SingleQuoted,
                byte if is_space(byte) => State::BeforeValue,
                _ => State::Unquoted,
            },
            State::DoubleQuoted => match byte {
                b'"' => State::BeforeAttribute,
                _ => State::DoubleQuoted,
            },
            State::SingleQuoted => match byte {
                b'\'' => State::BeforeAttribute,
                _ => State::SingleQuoted,
            },
            State::Unquoted => match byte {
                b'>' => return Some(i),
                byte if is_space(byte) => State::BeforeAttribute,
                _ => State::Unquoted,
            },
        };
    }
    None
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
    use std::time::{Duration, Instant};

    use ruma::{
        events::room::message::{MessageType, TextMessageEventContent},
        html::{Html, RemoveReplyFallback},
    };

    use super::markup_within_budget;

    // The same inputs and expectations are asserted for the Dart
    // implementation in apps/bloat/test/markup_budget_test.dart.
    fn linked_list(items: usize) -> String {
        let items: String = (0..items)
            .map(|i| format!("<li><a href=\"https://example.org/{i}\">item {i}</a></li>"))
            .collect();
        format!("<ul>{items}</ul>")
    }

    fn paragraphs(count: usize) -> String {
        (0..count)
            .map(|i| format!("<p>paragraph {i} with <strong>bold</strong> text</p>"))
            .collect()
    }

    fn table(rows: usize, columns: usize) -> String {
        let head: String = (0..columns).map(|c| format!("<th>head {c}</th>")).collect();
        let body: String = (0..rows)
            .map(|r| {
                let cells: String = (0..columns)
                    .map(|c| format!("<td><code>r{r} c{c}</code></td>"))
                    .collect();
                format!("<tr>{cells}</tr>")
            })
            .collect();
        format!("<table><thead><tr>{head}</tr></thead><tbody>{body}</tbody></table>")
    }

    fn open_formatting(count: usize) -> String {
        (0..count).map(|i| format!("<b a{i}>")).collect()
    }

    /// F130: every list item closes the previous one, including the
    /// formatting elements opened in it, and re-creates all of them. The
    /// previous budget accepted this.
    fn recreated_in_list_items() -> String {
        format!("<li>{}{}", open_formatting(128), "<li>x".repeat(1900))
    }

    /// Formatting elements stay in the parser's list after the paragraph that
    /// contained them closes, so every following block re-creates all of
    /// them. This is the most expensive input the budget accepts.
    fn worst_accepted() -> String {
        let prefix = format!("<p>{}", open_formatting(8));
        let blocks = (2048 - prefix.matches('<').count()) / 2;
        format!("{prefix}{}", "<div>x</div>".repeat(blocks))
    }

    fn node_count(html: &Html) -> usize {
        let mut pending: Vec<_> = html.children().collect();
        let mut count = 0;
        while let Some(node) = pending.pop() {
            count += 1;
            pending.extend(node.children());
        }
        count
    }

    /// The formatted body a timeline item keeps, as `Message::from_event`
    /// produces it.
    fn timeline_html(markup: String) -> Option<String> {
        let mut message = MessageType::Text(TextMessageEventContent::html("plain", markup));
        super::bound_message_html(&mut message);
        message.sanitize(super::DEFAULT_SANITIZER_MODE, RemoveReplyFallback::No);
        let MessageType::Text(text) = message else {
            unreachable!()
        };
        text.formatted.map(|formatted| formatted.body)
    }

    #[test]
    fn ordinary_rich_messages_keep_their_formatting() {
        for markup in [
            linked_list(65),
            paragraphs(65),
            table(30, 5),
            format!("{}<span data-mx-spoiler>text</span>", "<br />".repeat(130)),
            format!("<ul>{}</ul>", "<li>line</li>".repeat(200)),
            format!("<p>{}</p>", "1 < 2 and 3 > 2 ".repeat(200)),
            format!("{}x{}<br>", "<div>".repeat(64), "</div>".repeat(64)),
            format!(
                "{}{}{}",
                open_formatting(8),
                "<p>x</p>".repeat(100),
                "</b>".repeat(8)
            ),
            "<b title=\"</b>\">x</b>".repeat(100),
            "<A HREF=https://example.org/>x</a>".repeat(100),
            // Small markup is accepted even when it is not strictly nested.
            "<p>a<p>b<!-- c --><li>d<script>e</script>".to_owned(),
        ] {
            assert!(markup_within_budget(&markup), "{markup}");
        }

        let list = timeline_html(linked_list(65)).unwrap();
        assert_eq!(list.matches("<a href=").count(), 65);
        let paragraphs = timeline_html(paragraphs(65)).unwrap();
        assert_eq!(paragraphs.matches("<strong>bold</strong>").count(), 65);
        let table = timeline_html(table(30, 5)).unwrap();
        assert_eq!(table.matches("<td><code>").count(), 150);
        assert!(table.contains("<th>head 4</th>"));
    }

    #[test]
    fn deep_nesting_and_formatting_recreation_stay_out_of_the_parser() {
        for markup in [
            // F129: nesting.
            format!("{}x{}", "<div>".repeat(65), "</div>".repeat(65)),
            "<i>".repeat(20_000),
            // F130: open formatting elements re-created in every list item or
            // paragraph.
            recreated_in_list_items(),
            (0..1000).map(|i| format!("<b a{i}><p>")).collect(),
            format!("{}{}", open_formatting(9), "<p>x</p>".repeat(100)),
            // End tags that the parser ignores or never sees.
            "<div><!--</div>-->".repeat(100),
            "<span><div></span>".repeat(50),
            "<b title=\"</b>\">x".repeat(100),
            "<b title=</b>x".repeat(100),
            format!("{}<textarea><b></b></textarea>", "<p>x</p>".repeat(64)),
            format!("{}<p>a</>b</p>", "<p>x</p>".repeat(64)),
            format!("<p>{}</p>", "x".repeat(64_000)),
        ] {
            assert!(
                !markup_within_budget(&markup),
                "{}",
                &markup[..markup.len().min(80)]
            );
            assert_eq!(timeline_html(markup), None);
        }
    }

    #[test]
    fn bytes_are_counted_in_utf8_as_in_dart() {
        assert!(markup_within_budget(&"é".repeat(32_000)));
        assert!(!markup_within_budget(&"é".repeat(32_001)));
        assert!(markup_within_budget(&"😀".repeat(16_000)));
        assert!(!markup_within_budget(&"😀".repeat(16_001)));
    }

    #[test]
    fn the_most_expensive_accepted_markup_parses_quickly() {
        let markup = worst_accepted();
        assert!(markup_within_budget(&markup));
        assert!(!markup_within_budget(&format!("<i a>{markup}")));
        let started = Instant::now();
        let html = Html::parse(&markup);
        let elapsed = started.elapsed();
        // Each tag re-creates at most eight formatting elements.
        let nodes = node_count(&html);
        assert!(nodes <= 2048 * (8 + 2), "{nodes} nodes");
        assert!(elapsed < Duration::from_millis(500), "{elapsed:?}");
    }

    #[test]
    fn over_budget_markup_keeps_plain_text_only_when_spoilers_are_absent() {
        let nested = "<i>".repeat(129);
        let recreated = recreated_in_list_items();
        for (markup, expected) in [
            (
                format!("{nested}<span DATA-MX-SPOILER>surprise</span>"),
                "[Spoiler]",
            ),
            (
                format!("<span data-mx-spoiler>surprise</span>{recreated}"),
                "[Spoiler]",
            ),
            (nested, "surprise"),
            (recreated, "surprise"),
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
