//! MSC3381 polls use SDK events, aggregation and the durable room send queue.
use std::collections::HashSet;

use matrix_sdk::ruma::{
    OwnedEventId, UserId,
    events::{
        AnyMessageLikeEventContent,
        poll::{
            start::PollKind,
            unstable_end::UnstablePollEndEventContent,
            unstable_response::UnstablePollResponseEventContent,
            unstable_start::{
                NewUnstablePollStartEventContent, UnstablePollAnswer, UnstablePollAnswers,
                UnstablePollStartContentBlock, UnstablePollStartEventContent,
            },
        },
    },
};
use matrix_sdk_ui::timeline::{EventTimelineItem, PollResult};

use super::{session::ChatSession, types::*};

const MAX_ANSWERS: usize = 20;

fn poll_content(
    question: String,
    answers: Vec<String>,
    max_selections: u32,
    hide_results: bool,
) -> Result<AnyMessageLikeEventContent, CoreError> {
    let question = question.trim();
    let answers: Vec<_> = answers
        .into_iter()
        .map(|answer| answer.trim().to_owned())
        .collect();
    if question.is_empty() || question.len() > 1024 {
        return Err(CoreError::invalid(
            "Enter a poll question of at most 1024 bytes.",
        ));
    }
    if !(2..=MAX_ANSWERS).contains(&answers.len())
        || answers.iter().any(|a| a.is_empty() || a.len() > 256)
        || answers.iter().collect::<HashSet<_>>().len() != answers.len()
        || max_selections == 0
        || max_selections as usize > answers.len()
    {
        return Err(CoreError::invalid(
            "Choose 2–20 distinct answers of at most 256 bytes and a valid selection limit.",
        ));
    }
    let fallback = format!(
        "{question}\n{}",
        answers
            .iter()
            .enumerate()
            .map(|(i, answer)| format!("{}. {answer}", i + 1))
            .collect::<Vec<_>>()
            .join("\n")
    );
    let answers = UnstablePollAnswers::try_from(
        answers
            .into_iter()
            .enumerate()
            .map(|(i, text)| UnstablePollAnswer::new(i.to_string(), text))
            .collect::<Vec<_>>(),
    )
    .map_err(|_| CoreError::invalid("Choose 2–20 poll answers."))?;
    let mut content = UnstablePollStartContentBlock::new(question, answers);
    content.kind = if hide_results {
        PollKind::Undisclosed
    } else {
        PollKind::Disclosed
    };
    content.max_selections = max_selections.into();
    Ok(
        UnstablePollStartEventContent::New(NewUnstablePollStartEventContent::plain_text(
            fallback, content,
        ))
        .into(),
    )
}

fn open_poll(item: &EventTimelineItem) -> Result<(OwnedEventId, PollResult), CoreError> {
    let event_id = item
        .event_id()
        .ok_or_else(|| CoreError::invalid("Wait for this poll to finish sending."))?;
    let result = item
        .content()
        .as_poll()
        .ok_or_else(|| CoreError::invalid("This message is no longer a poll."))?
        .results();
    if result.end_time.is_some() {
        return Err(CoreError::invalid("This poll has already closed."));
    }
    Ok((event_id.to_owned(), result))
}

fn validate_vote(poll: &PollResult, answers: &[String]) -> Result<(), CoreError> {
    if poll.max_selections == 0
        || answers.len() as u64 > poll.max_selections
        || answers.len() > MAX_ANSWERS
        || answers.iter().collect::<HashSet<_>>().len() != answers.len()
        || answers
            .iter()
            .any(|id| !poll.answers.iter().any(|a| &a.id == id))
    {
        return Err(CoreError::invalid(
            "Choose valid answers within this poll's selection limit.",
        ));
    }
    Ok(())
}

impl ChatSession {
    pub async fn create_poll(
        &self,
        room_id: String,
        question: String,
        answers: Vec<String>,
        max_selections: u32,
        hide_results: bool,
        thread_root: Option<String>,
    ) -> Result<(), CoreError> {
        let content = poll_content(question, answers, max_selections, hide_results)?;
        let _guard = self.lock_room(&room_id).await?;
        let result = if let Some(root) = thread_root {
            self.selected_thread(&room_id, &root)
                .await?
                .send(content)
                .await
                .map(|_| ())
                .map_err(|_| ())
        } else {
            self.room(&room_id)?
                .send_queue()
                .send(content)
                .await
                .map(|_| ())
                .map_err(|_| ())
        };
        result.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not queue the poll. Your question and answers have been kept.",
                true,
            )
        })
    }

    pub async fn vote_poll(
        &self,
        room_id: String,
        row_id: String,
        answers: Vec<String>,
    ) -> Result<(), CoreError> {
        let _guard = self.lock_room(&room_id).await?;
        let (timeline, item) = self.message_target(&room_id, &row_id).await?;
        let (event_id, result) = open_poll(&item)?;
        validate_vote(&result, &answers)?;
        timeline
            .send(UnstablePollResponseEventContent::new(answers, event_id).into())
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not queue your vote. Try again.",
                    true,
                )
            })?;
        Ok(())
    }

    pub async fn end_poll(&self, room_id: String, row_id: String) -> Result<(), CoreError> {
        let _guard = self.lock_room(&room_id).await?;
        let (timeline, item) = self.message_target(&room_id, &row_id).await?;
        let (event_id, _) = open_poll(&item)?;
        if !item.is_own() {
            return Err(CoreError::invalid(
                "Only the poll's creator can close it here.",
            ));
        }
        timeline
            .send(UnstablePollEndEventContent::new("The poll has closed.", event_id).into())
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not queue closing this poll. Try again.",
                    true,
                )
            })?;
        Ok(())
    }
}

pub(super) fn presentation(item: &EventTimelineItem, user: Option<&UserId>) -> Option<Poll> {
    let result = item.content().as_poll()?.results();
    Some(present_results(
        result,
        user,
        item.event_id().is_some(),
        item.is_own(),
    ))
}

fn present_results(result: PollResult, user: Option<&UserId>, sent: bool, own: bool) -> Poll {
    let closed = result.end_time.is_some();
    let results_visible = closed || result.kind == PollKind::Disclosed;
    let voters: HashSet<_> = result.votes.values().flatten().collect();
    let max_selections = result.max_selections.min(result.answers.len() as u64) as u32;
    Poll {
        question: result.question,
        answers: result
            .answers
            .into_iter()
            .map(|answer| {
                let votes = result.votes.get(&answer.id);
                PollAnswer {
                    selected: votes.is_some_and(|votes| {
                        user.is_some_and(|u| votes.iter().any(|v| v == u.as_str()))
                    }),
                    votes: if results_visible {
                        votes.map_or(0, |v| v.len()) as u32
                    } else {
                        0
                    },
                    id: answer.id,
                    text: answer.text,
                }
            })
            .collect(),
        max_selections,
        total_voters: if results_visible {
            voters.len() as u32
        } else {
            0
        },
        closed,
        results_visible,
        can_vote: sent && !closed && max_selections > 0,
        can_end: sent && !closed && own,
        edited: result.has_been_edited,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::{MilliSecondsSinceUnixEpoch, user_id};
    use matrix_sdk_ui::timeline::PollResultAnswer;

    fn results(kind: PollKind, closed: bool) -> PollResult {
        PollResult {
            question: "Lunch?".into(),
            kind,
            max_selections: 2,
            answers: vec![
                PollResultAnswer {
                    id: "a".into(),
                    text: "Pizza".into(),
                },
                PollResultAnswer {
                    id: "b".into(),
                    text: "Soup".into(),
                },
            ],
            votes: [
                ("a".into(), vec!["@alice:test".into(), "@bob:test".into()]),
                ("b".into(), vec!["@alice:test".into()]),
            ]
            .into(),
            end_time: closed.then(MilliSecondsSinceUnixEpoch::now),
            has_been_edited: false,
        }
    }

    #[test]
    fn undisclosed_results_hide_totals_but_preserve_own_vote() {
        let open = present_results(
            results(PollKind::Undisclosed, false),
            Some(user_id!("@bob:test")),
            true,
            false,
        );
        assert!(!open.results_visible);
        assert_eq!(open.total_voters, 0);
        assert!(open.answers.iter().all(|a| a.votes == 0));
        assert!(open.answers[0].selected);
        assert!(!open.answers[1].selected);
        assert!(open.can_vote && !open.can_end);
        let closed = present_results(results(PollKind::Undisclosed, true), None, true, true);
        assert!(closed.results_visible && closed.closed);
        assert_eq!(closed.total_voters, 2); // multi-select doesn't double-count voters
        assert_eq!(closed.answers[0].votes, 2);
        assert!(!closed.can_vote && !closed.can_end);
        let unknown = present_results(
            results(PollKind::from("future.kind"), false),
            None,
            true,
            false,
        );
        assert!(!unknown.results_visible);
    }

    #[test]
    fn new_poll_validates_bounds_and_uses_interoperable_unstable_events() {
        let content = poll_content(
            " Lunch? ".into(),
            vec![" Pizza ".into(), "Soup".into()],
            2,
            true,
        )
        .unwrap();
        let json = serde_json::to_value(content).unwrap();
        assert_eq!(json["org.matrix.msc3381.poll.start"]["max_selections"], 2);
        assert_eq!(
            json["org.matrix.msc3381.poll.start"]["kind"],
            "org.matrix.msc3381.poll.undisclosed"
        );
        assert_eq!(json["org.matrix.msc1767.text"], "Lunch?\n1. Pizza\n2. Soup");
        for (question, answers, max) in [
            ("".into(), vec!["a".into(), "b".into()], 1),
            ("q".into(), vec!["a".into()], 1),
            ("q".into(), vec!["a".into(), " a ".into()], 1),
            ("q".into(), vec!["a".into(), "b".into()], 0),
            ("q".into(), vec!["a".into(), "b".into()], 3),
            ("q".repeat(1025), vec!["a".into(), "b".into()], 1),
            ("q".into(), (0..21).map(|i| i.to_string()).collect(), 1),
        ] {
            assert!(poll_content(question, answers, max, false).is_err());
        }
    }

    #[test]
    fn voting_rejects_spoiled_selections_and_allows_withdrawal() {
        let mut poll = results(PollKind::Disclosed, false);
        assert!(validate_vote(&poll, &[]).is_ok());
        assert!(validate_vote(&poll, &["a".into(), "b".into()]).is_ok());
        assert!(validate_vote(&poll, &["a".into(), "a".into()]).is_err());
        assert!(validate_vote(&poll, &["unknown".into()]).is_err());
        poll.max_selections = 1;
        assert!(validate_vote(&poll, &["a".into(), "b".into()]).is_err());
        let pending = present_results(poll, None, false, true);
        assert!(!pending.can_vote && !pending.can_end);
    }
}
