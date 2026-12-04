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

// Modified by Bloat: timeline messages are sanitized as in the compat mode,
// and also keep the HTML `<time>` element with only its `datetime` attribute
// (MSC3160), which the specification's list lacks, so a reader's client can
// convert a time a message states into its own zone.
fn sanitize_message_html(
    message: &mut ruma::events::room::message::MessageType,
    remove_reply_fallback: ruma::html::RemoveReplyFallback,
) {
    use ruma::{
        events::room::message::{
            MessageFormat, MessageType, sanitize::remove_plain_reply_fallback,
        },
        html::{Html, ListBehavior, PropertiesNames, RemoveReplyFallback, SanitizerConfig},
    };
    let (body, formatted) = match message {
        MessageType::Text(text) => (&mut text.body, &mut text.formatted),
        MessageType::Notice(notice) => (&mut notice.body, &mut notice.formatted),
        MessageType::Emote(emote) => (&mut emote.body, &mut emote.formatted),
        _ => return,
    };
    if let Some(rich) = formatted.as_mut()
        && rich.format == MessageFormat::Html
    {
        let mut config = SanitizerConfig::compat()
            .allow_elements(["time"], ListBehavior::Add)
            .allow_attributes(
                [PropertiesNames { parent: "time", properties: &["datetime"] }],
                ListBehavior::Add,
            );
        if remove_reply_fallback == RemoveReplyFallback::Yes {
            config = config.remove_reply_fallback();
        }
        let html = Html::parse(&rich.body);
        html.sanitize_with(&config);
        rich.body = html.to_string();
    }
    if remove_reply_fallback == RemoveReplyFallback::Yes {
        *body = remove_plain_reply_fallback(body).to_owned();
    }
}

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
// in each block that follows it, copying its attributes, and the sanitizer and
// renderers recurse over the tree, so the work depends on the structure of the
// markup, not on its length.
//
// The rule: at most 64,000 bytes, at most 32 attributes in any tag, no element
// that switches the tokenizer or the insertion mode (raw text, RCDATA,
// plaintext, SVG and MathML, template, select), and either
//  * at most 128 '<' characters of any kind, or
//  * at most 2,048 '<' characters in strictly nested markup with at most 64
//    open elements, of which at most 8 are formatting elements.
//
// Tags, comments, doctypes and bogus comments are found exactly as the HTML
// tokenizer finds them, including quoted attribute values that contain '<' or
// '>', so no tag can hide its attributes from the scanner. The tokenizer reads
// every attribute of a tag, also of a tag the input ends inside, and the
// parser copies all of them into each re-created element.
//
// Strictly nested markup has no comments, doctypes or processing
// instructions, no button inside a button, and every end tag closes the most
// recently opened element that is still open. The scanner applies the parser's
// implied end tags only where the parser certainly applies them, and pops no
// formatting element doing so: a start tag li, dd or dt, p, td or th closes an
// element of the same kind on top of the stack, and tr also closes the cells
// on top. While no table is open, the end tag of a ul, ol or dl element first
// closes the li, dd, dt, p, td, th and tr elements above its element: outside
// tables the parser closes those lists only for end tags that the scanner
// handles the same way or refuses, and a nested button, which would close
// them, is refused. Other end tags never close implied elements, because the
// parser may already have closed or ignored their element (a li start tag
// closes an open p, a heading start tag closes a heading, and table parts are
// ignored outside a table), and popping the elements above it would let the
// parser keep more open elements than the scanner. The parser then never
// holds more open elements than the scanner (apart from table sections it
// implies), and its list of active formatting elements never exceeds the
// scanner's count. Each re-creation therefore adds at most 8 nodes of at most
// 32 attributes, once per tag at most.
//
// The same rule is implemented in Dart in
// apps/bloat/lib/features/timeline/markup_budget.dart (withinMarkupBudget).
// Keep both exactly equivalent: the same limits, the same tokenization (ASCII
// letters start a tag name, tag names compare ASCII case-insensitively) and the
// same void, formatting, implied-end and refused element lists.
const MAX_MARKUP_BYTES: usize = 64_000;
const ANY_MARKUP: usize = 128;
const NESTED_MARKUP: usize = 2048;
const MAX_DEPTH: usize = 64;
const MAX_FORMATTING: usize = 8;
const MAX_ATTRIBUTES: usize = 32;

/// Elements the parser inserts without keeping them open.
const VOID_ELEMENTS: &[&str] = &[
    "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "img", "input",
    "keygen", "link", "meta", "param", "source", "track", "wbr",
];

/// The HTML parser's formatting elements, which it re-creates in later blocks.
const FORMATTING_ELEMENTS: &[&str] = &[
    "a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt", "u",
];

/// Elements that an end tag of an enclosing element closes implicitly.
const IMPLIED_END_ELEMENTS: &[&str] = &["dd", "dt", "li", "p", "td", "th", "tr"];

/// End tags that first close the implied-end elements above their element,
/// while no table is open. Every other end tag requires its element on top.
const CLOSES_IMPLIED: &[&str] = &["dl", "ol", "ul"];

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
    markup <= NESTED_MARKUP && scan_markup(html.as_bytes(), markup > ANY_MARKUP)
}

fn is_one_of(name: &[u8], names: &[&str]) -> bool {
    names
        .iter()
        .any(|candidate| name.eq_ignore_ascii_case(candidate.as_bytes()))
}

fn is_space(byte: u8) -> bool {
    matches!(byte, b'\t' | b'\n' | b'\x0C' | b'\r' | b' ')
}

/// Scans every tag as the tokenizer does. With `strict`, also requires
/// strictly nested markup within the depth and formatting limits.
fn scan_markup(html: &[u8], strict: bool) -> bool {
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
            if !closing && !matches!(next, Some(b'!' | b'?')) {
                // Any other '<' is text, as is "</" at the end of the input.
                cursor = less_than + 1;
                continue;
            }
            if closing && next.is_none() {
                return true;
            }
            // Comments, doctypes, bogus comments and `</>` are not modelled in
            // strictly nested markup. Elsewhere they are skipped as the
            // tokenizer skips them; nothing in them is a tag.
            if strict {
                return false;
            }
            let end = if html[less_than..].starts_with(b"<!--") {
                comment_end(html, less_than + 4)
            } else {
                // A doctype, a bogus comment and `</>` end at the next '>',
                // even inside quotes.
                html[i..]
                    .iter()
                    .position(|&byte| byte == b'>')
                    .map(|at| i + at + 1)
            };
            let Some(end) = end else {
                return true;
            };
            cursor = end;
            continue;
        }
        let start = i;
        while i < html.len() && !is_space(html[i]) && html[i] != b'/' && html[i] != b'>' {
            i += 1;
        }
        let name = &html[start..i];
        let (end, attributes) = tag_end(html, i);
        if attributes > MAX_ATTRIBUTES {
            return false;
        }
        // The parser drops a tag that the input ends inside.
        let Some(end) = end else {
            return true;
        };
        if !closing && is_one_of(name, REFUSED_ELEMENTS) {
            return false;
        }
        cursor = end;
        if !strict {
            continue;
        }
        if closing {
            if is_one_of(name, CLOSES_IMPLIED)
                && open
                    .iter()
                    .any(|element| element.eq_ignore_ascii_case(name))
                && !open
                    .iter()
                    .any(|element| element.eq_ignore_ascii_case(b"table"))
            {
                while open.last().is_some_and(|top| {
                    !top.eq_ignore_ascii_case(name) && is_one_of(top, IMPLIED_END_ELEMENTS)
                }) {
                    open.pop();
                }
            }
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
        } else if !is_one_of(name, VOID_ELEMENTS) {
            // The parser closes an open button, and everything above it, for
            // a nested button start tag.
            if name.eq_ignore_ascii_case(b"button")
                && open
                    .iter()
                    .any(|element| element.eq_ignore_ascii_case(b"button"))
            {
                return false;
            }
            close_implied(&mut open, name);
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
    }
    true
}

/// Pops the elements that the start tag `name` certainly closes: an element of
/// the same kind on top of the stack, and for a row the cells above it.
fn close_implied(open: &mut Vec<&[u8]>, name: &[u8]) {
    let top_is =
        |open: &Vec<&[u8]>, names: &[&str]| open.last().is_some_and(|top| is_one_of(top, names));
    let closes: &[&str] = if is_one_of(name, &["li"]) {
        &["li"]
    } else if is_one_of(name, &["dd", "dt"]) {
        &["dd", "dt"]
    } else if is_one_of(name, &["p"]) {
        &["p"]
    } else if is_one_of(name, &["td", "th"]) {
        &["td", "th"]
    } else if is_one_of(name, &["tr"]) {
        if top_is(open, &["td", "th"]) {
            open.pop();
        }
        &["tr"]
    } else {
        return;
    };
    if top_is(open, closes) {
        open.pop();
    }
}

/// The index after the '>' that ends a comment whose "<!--" ends at `i`, or
/// `None` when the input ends first. Follows the tokenizer's comment states.
fn comment_end(html: &[u8], mut i: usize) -> Option<usize> {
    enum State {
        Start,
        StartDash,
        Comment,
        EndDash,
        End,
        EndBang,
    }
    let in_comment = |byte: u8| {
        if byte == b'-' {
            State::EndDash
        } else {
            State::Comment
        }
    };
    let mut state = State::Start;
    while i < html.len() {
        let byte = html[i];
        i += 1;
        state = match state {
            State::Start => match byte {
                b'-' => State::StartDash,
                b'>' => return Some(i),
                _ => State::Comment,
            },
            State::StartDash => match byte {
                b'-' => State::End,
                b'>' => return Some(i),
                _ => State::Comment,
            },
            State::Comment => in_comment(byte),
            State::EndDash => match byte {
                b'-' => State::End,
                _ => State::Comment,
            },
            State::End => match byte {
                b'>' => return Some(i),
                b'!' => State::EndBang,
                b'-' => State::End,
                _ => State::Comment,
            },
            State::EndBang => match byte {
                b'-' => State::EndDash,
                b'>' => return Some(i),
                _ => State::Comment,
            },
        };
    }
    None
}

/// The index after the '>' that ends a tag whose name ends at `i` (or `None`
/// when the input ends first), and the number of attributes the tokenizer
/// reads in it. The self-closing and after-quoted-value states behave like the
/// before-attribute-name state for finding the end.
fn tag_end(html: &[u8], mut i: usize) -> (Option<usize>, usize) {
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
    let mut attributes = 0;
    while i < html.len() {
        let byte = html[i];
        i += 1;
        state = match state {
            State::BeforeAttribute => match byte {
                b'>' => return (Some(i), attributes),
                b'/' => State::BeforeAttribute,
                byte if is_space(byte) => State::BeforeAttribute,
                _ => {
                    attributes += 1;
                    State::AttributeName
                }
            },
            State::AttributeName => match byte {
                b'>' => return (Some(i), attributes),
                b'/' => State::BeforeAttribute,
                b'=' => State::BeforeValue,
                byte if is_space(byte) => State::AfterAttributeName,
                _ => State::AttributeName,
            },
            State::AfterAttributeName => match byte {
                b'>' => return (Some(i), attributes),
                b'/' => State::BeforeAttribute,
                b'=' => State::BeforeValue,
                byte if is_space(byte) => State::AfterAttributeName,
                _ => {
                    attributes += 1;
                    State::AttributeName
                }
            },
            State::BeforeValue => match byte {
                b'>' => return (Some(i), attributes),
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
                b'>' => return (Some(i), attributes),
                byte if is_space(byte) => State::BeforeAttribute,
                _ => State::Unquoted,
            },
        };
    }
    (None, attributes)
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

    fn attributes(count: usize) -> String {
        (0..count).map(|i| format!(" a{i}")).collect()
    }

    /// F130: every list item closes the previous one, including the
    /// formatting elements opened in it, and re-creates all of them. The
    /// previous budget accepted this.
    fn recreated_in_list_items() -> String {
        format!("<li>{}{}", open_formatting(128), "<li>x".repeat(1900))
    }

    /// Formatting elements stay in the parser's list after the paragraph that
    /// contained them closes, so every following block re-creates all of
    /// them with their attributes. These are the most expensive inputs the
    /// budget accepts for strictly nested and for small markup.
    fn worst_accepted() -> String {
        let formatting: String = (0..8)
            .map(|i| format!("<b{}>", attributes_from(i * 32, 32)))
            .collect();
        let prefix = format!("<p>{formatting}");
        let blocks = (2048 - prefix.matches('<').count()) / 2;
        format!("{prefix}{}", "<div>x</div>".repeat(blocks))
    }

    fn worst_accepted_small() -> String {
        let formatting: String = (0..63)
            .map(|i| format!("<b{}>", attributes_from(i * 32, 32)))
            .collect();
        format!("<p>{formatting}x{}", "<p>y".repeat(64))
    }

    fn attributes_from(first: usize, count: usize) -> String {
        (first..first + count).map(|i| format!(" a{i}")).collect()
    }

    /// The nodes of the parsed tree and the attributes its elements carry:
    /// the work the parser did, which sanitizing and rendering repeat.
    fn tree_size(html: &Html) -> (usize, usize) {
        let mut pending: Vec<_> = html.children().collect();
        let (mut nodes, mut attributes) = (0, 0);
        while let Some(node) = pending.pop() {
            nodes += 1;
            if let Some(element) = node.as_element() {
                attributes += element.attrs.borrow().len();
            }
            pending.extend(node.children());
        }
        (nodes, attributes)
    }

    /// The formatted body a timeline item keeps, as `Message::from_event`
    /// produces it.
    fn timeline_html(markup: String) -> Option<String> {
        let mut message = MessageType::Text(TextMessageEventContent::html("plain", markup));
        super::bound_message_html(&mut message);
        super::sanitize_message_html(&mut message, RemoveReplyFallback::No);
        let MessageType::Text(text) = message else {
            unreachable!()
        };
        text.formatted.map(|formatted| formatted.body)
    }

    #[test]
    fn time_elements_keep_their_value_and_nothing_else() {
        assert_eq!(
            timeline_html(
                "Call at <time datetime=\"2026-12-05T16:00-06:00\" class=\"x\" \
                 onclick=\"alert(1)\" title=\"t\">four</time>?"
                    .to_owned()
            )
            .unwrap(),
            "Call at <time datetime=\"2026-12-05T16:00-06:00\">four</time>?"
        );
        // Other elements are sanitized as before.
        assert_eq!(
            timeline_html(
                "<time datetime=\"x\"><marquee onclick=\"y\">m</marquee><b>b</b></time>\
                 <blink datetime=\"y\">z</blink>"
                    .to_owned()
            )
            .unwrap(),
            "<time datetime=\"x\">m<b>b</b></time>z"
        );
        // The reply fallback is still removed when asked.
        let mut reply = MessageType::Text(TextMessageEventContent::html(
            "> <@a:x> quoted\n\nAt 16:00 UTC",
            "<mx-reply><blockquote>quoted</blockquote></mx-reply>At \
             <time datetime=\"2026-12-05T16:00Z\">16:00 UTC</time>",
        ));
        super::sanitize_message_html(&mut reply, RemoveReplyFallback::Yes);
        let MessageType::Text(text) = reply else { unreachable!() };
        assert_eq!(text.body, "At 16:00 UTC");
        assert_eq!(
            text.formatted.unwrap().body,
            "At <time datetime=\"2026-12-05T16:00Z\">16:00 UTC</time>"
        );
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
            // Small markup is accepted even when it is not strictly nested;
            // its comments and doctypes end where the tokenizer ends them.
            "<p>a<p>b<!-- c --><li>d<!-->e<!--->f<!-- g --!>h<!DOCTYPE x \"y>z".to_owned(),
            // Optional end tags, as bots and bridges write them.
            format!("<ul>{}</ul>", "<li>item".repeat(200)),
            format!(
                "<ol>{}</ol>",
                (0..100)
                    .map(|i| format!("<li><a href=\"https://example.org/{i}\">{i}</a>"))
                    .collect::<String>()
            ),
            "<p>paragraph".repeat(300),
            format!("<dl>{}</dl>", "<dt>term<dd>definition".repeat(150)),
            format!(
                "<table>{}</table>",
                "<tr><td>a</td><td>b</td></tr>".repeat(100)
            ),
            format!("<b{}>x</b>", attributes(32)),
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
            // Attributes are copied into every re-created element, and the
            // tokenizer reads all of them even when the input ends in the tag.
            format!("<b{}>x</b>", attributes(33)),
            format!("<p><b{}>x", " x".repeat(15_000)),
            format!("<p>x</p><b{}", attributes(33)),
            // Comments and doctypes cannot hide a tag from the scanner.
            format!("<!-- <b x=\" --><b{}>x", attributes(33)),
            format!("<!--><b{}>x", attributes(33)),
            format!("<!---><b{}>x", attributes(33)),
            format!("<!-- a --!><b{}>x", attributes(33)),
            format!("<!DOCTYPE x \"y>z\"><b{}>x", attributes(33)),
            // Raw text and other unmodelled elements, also in small markup.
            "<p>a</p><script>b</script>".to_owned(),
            "<style>p{}</style>".to_owned(),
            // Implied end tags never close a special or formatting element for
            // an end tag the parser ignores or restructures.
            format!("<span><p>x</span>{}", "<p>y</p>".repeat(64)),
            format!("<b><p>x</b>{}", "<p>y</p>".repeat(64)),
            format!("<ul>{}", "<li><b>x".repeat(70)),
            // End tags whose element the parser may already have closed or
            // ignored close no implied element: a li or dd start tag closes an
            // open p, table parts are ignored outside a table, and a heading
            // start tag closes the heading on top. Each of these nested the
            // parsed tree hundreds of levels deep.
            "<p><li></p><p><dd></p>".repeat(340),
            "<td><li><dd></td>".repeat(500),
            "<p><li><dd></p>".repeat(500),
            "<caption><dd><li></caption>".repeat(500),
            "<h1><h2></h2><dd></h1>".repeat(300),
            // A nested button closes the list around it, and a table closes
            // the lists foster-parented into it.
            "<button><ul><button></button><li><dd></ul></button>".repeat(150),
            "<table><ul><tr></tr><li><dd></ul></table>".repeat(150),
            // So long runs of paragraphs or cells without end tags keep their
            // formatting only in lists or within 128 '<'.
            format!("<div>{}</div>", "<p>x".repeat(130)),
            format!("<table>{}</table>", "<tr><td>a<td>b<th>c".repeat(100)),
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
        // Each tag re-creates at most eight formatting elements, each with at
        // most 32 attributes.
        let (nodes, attributes) = tree_size(&html);
        assert!(nodes <= 2048 * (8 + 2), "{nodes} nodes");
        assert!(attributes <= 2048 * 8 * 32, "{attributes} attributes");
        assert!(elapsed < SLOW_PARSE, "{elapsed:?}");

        let markup = worst_accepted_small();
        assert!(markup.len() <= 64_000, "{}", markup.len());
        assert!(markup_within_budget(&markup));
        let started = Instant::now();
        let html = Html::parse(&markup);
        let elapsed = started.elapsed();
        // At most 128 tags: each of 64 blocks re-creates at most 63 elements,
        // each with at most 32 attributes.
        let (nodes, attributes) = tree_size(&html);
        assert!(nodes <= 128 * 64 * 2, "{nodes} nodes");
        assert!(attributes <= 128 * 64 * 32, "{attributes} attributes");
        assert!(elapsed < SLOW_PARSE, "{elapsed:?}");
    }

    /// The tree sizes above are what bounds the parser's work. This test runs
    /// unoptimised, where the worst accepted input took 0.41 to 0.63 s on the
    /// Windows x64 host (a release build sanitizes it in about 23 ms), so the
    /// wall-clock bound only catches a parser that has become super-linear.
    /// The Dart test uses the same bound for the same reason.
    const SLOW_PARSE: Duration = Duration::from_secs(5);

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
