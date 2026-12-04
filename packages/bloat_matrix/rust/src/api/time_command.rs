//! `/time`: a time the app resolved in the sender's zone, sent as readable
//! text with its date and UTC offset, and as an HTML `<time>` element
//! (MSC3160) that readers' clients can convert. The app resolves what was
//! typed; this reads only the resolved form
//! `/time YYYY-MM-DDTHH:MM[:SS](Z|±HH:MM)[ | message]`.
use matrix_sdk::ruma::events::{
    Mentions,
    room::message::{FormattedBody, RoomMessageEventContent},
};

use super::types::CoreError;

const WEEKDAYS: [&str; 7] = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];

#[derive(Debug, PartialEq)]
struct StatedTime {
    year: i32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32,
    offset_minutes: i32,
}

fn digits(text: &str, range: std::ops::Range<usize>) -> Option<u32> {
    let part = text.get(range)?;
    if part.is_empty() || !part.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    part.parse().ok()
}

fn days_in_month(year: i32, month: u32) -> u32 {
    match month {
        2 if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

impl StatedTime {
    fn parse(text: &str) -> Option<Self> {
        let bytes = text.as_bytes();
        if bytes.len() < 17
            || bytes[4] != b'-'
            || bytes[7] != b'-'
            || bytes[10] != b'T'
            || bytes[13] != b':'
        {
            return None;
        }
        let year = digits(text, 0..4)? as i32;
        let month = digits(text, 5..7)?;
        let day = digits(text, 8..10)?;
        let hour = digits(text, 11..13)?;
        let minute = digits(text, 14..16)?;
        let mut rest = &text[16..];
        let mut second = 0;
        if let Some(after) = rest.strip_prefix(':') {
            second = digits(after, 0..2)?;
            rest = &after[2..];
        }
        let offset_minutes = if rest == "Z" {
            0
        } else {
            let sign = match rest.as_bytes().first()? {
                b'+' => 1,
                b'-' => -1,
                _ => return None,
            };
            let zone = &rest[1..];
            if zone.len() != 5 || zone.as_bytes()[2] != b':' {
                return None;
            }
            let hours = digits(zone, 0..2)? as i32;
            let minutes = digits(zone, 3..5)? as i32;
            if minutes > 59 {
                return None;
            }
            sign * (hours * 60 + minutes)
        };
        let valid = (1000..=9999).contains(&year)
            && (1..=12).contains(&month)
            && (1..=days_in_month(year, month)).contains(&day)
            && hour <= 23
            && minute <= 59
            && second <= 59
            && (-12 * 60..=14 * 60).contains(&offset_minutes);
        valid.then_some(Self {
            year,
            month,
            day,
            hour,
            minute,
            second,
            offset_minutes,
        })
    }

    /// Monday is 0. Days from the civil date, as in Howard Hinnant's algorithm.
    fn weekday(&self) -> usize {
        let year = if self.month <= 2 {
            self.year - 1
        } else {
            self.year
        };
        let era = year.div_euclid(400);
        let year_of_era = year - era * 400;
        let month = self.month as i32;
        let day_of_year =
            (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + self.day as i32 - 1;
        let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
        let days = era * 146_097 + day_of_era - 719_468;
        // 1970-01-01 was a Thursday.
        (days + 3).rem_euclid(7) as usize
    }

    fn clock(&self) -> String {
        let seconds = if self.second == 0 {
            String::new()
        } else {
            format!(":{:02}", self.second)
        };
        format!("{:02}:{:02}{seconds}", self.hour, self.minute)
    }

    fn offset(&self) -> String {
        let minutes = self.offset_minutes.abs();
        format!(
            "{}{:02}:{:02}",
            if self.offset_minutes < 0 { '-' } else { '+' },
            minutes / 60,
            minutes % 60
        )
    }

    /// `Sat 2026-12-05 16:00 UTC-06:00`, as the app previews it.
    fn shown(&self) -> String {
        format!(
            "{} {:04}-{:02}-{:02} {} UTC{}",
            WEEKDAYS[self.weekday()],
            self.year,
            self.month,
            self.day,
            self.clock(),
            self.offset()
        )
    }

    /// `2026-12-05T16:00-06:00`.
    fn attribute(&self) -> String {
        format!(
            "{:04}-{:02}-{:02}T{}{}",
            self.year,
            self.month,
            self.day,
            self.clock(),
            self.offset()
        )
    }
}

fn escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for character in text.chars() {
        match character {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            '\n' => out.push_str("<br>"),
            '\r' => {}
            other => out.push(other),
        }
    }
    out
}

/// The message `/time <resolved>[ | message]` sends.
pub(super) fn time_content(argument: &str) -> Result<RoomMessageEventContent, CoreError> {
    let argument = argument.trim();
    let (when, message) = match argument.split_once('|') {
        Some((when, message)) => (when.trim(), Some(message.trim()).filter(|m| !m.is_empty())),
        None => (argument, None),
    };
    let time = StatedTime::parse(when).ok_or_else(|| {
        CoreError::invalid("Use /time with a date and a time, such as /time tomorrow 16:00.")
    })?;
    let shown = time.shown();
    let element = format!("<time datetime=\"{}\">{shown}</time>", time.attribute());
    let (body, html, mentions) = match message {
        None => (shown, element, Mentions::new()),
        Some(message) => {
            let mentions = super::room_directory::message_mentions(message)?;
            let formatted = FormattedBody::markdown(message)
                .map(|formatted| formatted.body)
                .unwrap_or_else(|| escape(message));
            (
                format!("{shown} — {message}"),
                format!("{element} — {formatted}"),
                mentions,
            )
        }
    };
    if body.len() > 32_000 || html.len() > 64_000 {
        return Err(CoreError::invalid(
            "Messages must contain text and be smaller than 32 KB.",
        ));
    }
    Ok(RoomMessageEventContent::text_html(body, html).add_mentions(mentions))
}

#[cfg(test)]
mod tests {
    use matrix_sdk::ruma::events::room::message::MessageType;

    use super::*;

    fn sent(argument: &str) -> (String, String) {
        let content = time_content(argument).unwrap();
        let MessageType::Text(text) = content.msgtype else {
            panic!("expected text")
        };
        (text.body, text.formatted.expect("HTML").body)
    }

    #[test]
    fn sends_readable_text_and_a_time_element() {
        let (body, html) = sent(" 2026-12-05T16:00-06:00");
        assert_eq!(body, "Sat 2026-12-05 16:00 UTC-06:00");
        assert_eq!(
            html,
            "<time datetime=\"2026-12-05T16:00-06:00\">Sat 2026-12-05 16:00 UTC-06:00</time>"
        );
        for (argument, shown, attribute) in [
            (
                "2026-12-05T16:00Z",
                "Sat 2026-12-05 16:00 UTC+00:00",
                "2026-12-05T16:00+00:00",
            ),
            (
                "2026-12-04T16:00:30-06:00",
                "Fri 2026-12-04 16:00:30 UTC-06:00",
                "2026-12-04T16:00:30-06:00",
            ),
            (
                "2026-12-05T16:00:00+05:45",
                "Sat 2026-12-05 16:00 UTC+05:45",
                "2026-12-05T16:00+05:45",
            ),
            (
                "2024-02-29T00:00-12:00",
                "Thu 2024-02-29 00:00 UTC-12:00",
                "2024-02-29T00:00-12:00",
            ),
            (
                "2000-03-01T23:59+14:00",
                "Wed 2000-03-01 23:59 UTC+14:00",
                "2000-03-01T23:59+14:00",
            ),
            (
                "1970-01-01T00:00Z",
                "Thu 1970-01-01 00:00 UTC+00:00",
                "1970-01-01T00:00+00:00",
            ),
        ] {
            let (body, html) = sent(argument);
            assert_eq!(body, shown, "{argument}");
            assert!(
                html.starts_with(&format!("<time datetime=\"{attribute}\">")),
                "{html}"
            );
        }
    }

    #[test]
    fn sends_the_message_after_the_time_with_its_formatting_and_mentions() {
        let (body, html) = sent("2026-12-05T16:00-06:00 | standup, *bring notes*");
        assert_eq!(
            body,
            "Sat 2026-12-05 16:00 UTC-06:00 — standup, *bring notes*"
        );
        assert!(
            html.ends_with("</time> — standup, <em>bring notes</em>"),
            "{html}"
        );

        let (body, html) = sent("2026-12-05T16:00-06:00 | a < b\nthen \"c\"");
        assert_eq!(body, "Sat 2026-12-05 16:00 UTC-06:00 — a < b\nthen \"c\"");
        assert!(
            html.ends_with("</time> — a &lt; b<br>then &quot;c&quot;"),
            "{html}"
        );

        let content = time_content("2026-12-05T16:00Z | ping @alice:example.org").unwrap();
        assert_eq!(content.mentions.unwrap().user_ids.len(), 1);
        assert_eq!(
            sent("2026-12-05T16:00Z |  ").0,
            "Sat 2026-12-05 16:00 UTC+00:00"
        );
    }

    #[test]
    fn refuses_anything_but_the_resolved_form() {
        for argument in [
            "",
            "tomorrow 16:00",
            "2026-12-05 16:00Z",
            "2026-12-05T16:00",
            "2026-12-05T16:00+0600",
            "2026-12-05T16:00+15:00",
            "2026-12-05T16:00-12:30",
            "2026-12-05T24:00Z",
            "2026-12-05T16:60Z",
            "2026-02-29T16:00Z",
            "2026-13-05T16:00Z",
            "0999-12-05T16:00Z",
            "2026-12-05T16:00Zx",
            "2026-12-05T16:00:5Z",
            "+026-12-05T16:00Z",
        ] {
            assert!(time_content(argument).is_err(), "{argument}");
        }
    }
}
