use super::notification_preview;
use serde_json::{Value, json};

fn poll(question: &str) -> Value {
    json!({
        "type": "org.matrix.msc3381.poll.start",
        "event_id": "$poll:test", "sender": "@peer:test", "origin_server_ts": 1000,
        "content": {
            "org.matrix.msc3381.poll.start": {
                "question": {"org.matrix.msc1767.text": question},
                "kind": "org.matrix.msc3381.poll.disclosed", "max_selections": 1,
                "answers": [
                    {"id": "one", "org.matrix.msc1767.text": "One"},
                    {"id": "two", "org.matrix.msc1767.text": "Two"}
                ]
            },
            "org.matrix.msc1767.text": "Fallback with answers: One, Two"
        }
    })
}

#[test]
fn supported_poll_start_previews_the_question_instead_of_its_answer_fallback() {
    let event = poll("Lunch today?");
    let preview = notification_preview(&event).unwrap();
    assert_eq!(preview.body.as_deref(), Some("Lunch today?"));
    assert_eq!(preview.thread_root_id, None);

    let mut without_fallback = event;
    without_fallback["content"]
        .as_object_mut()
        .unwrap()
        .remove("org.matrix.msc1767.text");
    assert_eq!(
        notification_preview(&without_fallback)
            .unwrap()
            .body
            .as_deref(),
        Some("Lunch today?")
    );
}

#[test]
fn blank_poll_questions_use_plain_text_fallback_or_a_generic_poll_label() {
    let mut event = poll(" \n\t");
    assert_eq!(
        notification_preview(&event).unwrap().body.as_deref(),
        Some("Fallback with answers: One, Two")
    );
    for fallback in [Value::Null, json!(""), json!(" \t")] {
        event["content"]["org.matrix.msc1767.text"] = fallback;
        assert_eq!(
            notification_preview(&event).unwrap().body.as_deref(),
            Some("New poll")
        );
    }
}

#[test]
fn every_preview_is_bounded_by_unicode_characters_and_remains_plain_text() {
    let text = format!("{}not included", "💚".repeat(500));
    let mut fallback = poll("");
    fallback["content"]["org.matrix.msc1767.text"] = json!(text);
    for event in [
        poll(&text),
        fallback,
        json!({"type":"m.room.message", "content":{"body":text}}),
    ] {
        let body = notification_preview(&event).unwrap().body.unwrap();
        assert_eq!(body.chars().count(), 500);
        assert_eq!(body, "💚".repeat(500));
    }
    assert_eq!(
        notification_preview(&poll("<b>Lunch?</b>"))
            .unwrap()
            .body
            .as_deref(),
        Some("<b>Lunch?</b>")
    );
}

#[test]
fn poll_edits_and_redacted_starts_never_become_new_notifications() {
    let original = poll("Original question");
    let mut edit = original.clone();
    edit["content"]["m.relates_to"] = json!({"rel_type":"m.replace", "event_id":"$original:test"});
    edit["content"]["m.new_content"] = poll("Changed question")["content"].clone();
    assert!(notification_preview(&edit).is_none());
    // A malformed replacement must not fall through to its old/new fallback.
    edit["content"]["m.new_content"] = json!(false);
    assert!(notification_preview(&edit).is_none());

    let mut redacted = original;
    redacted["unsigned"]["redacted_because"] = json!({"event_id":"$redaction:test"});
    assert!(notification_preview(&redacted).is_none());
    redacted["content"] = json!({});
    assert!(notification_preview(&redacted).is_none());
}

#[test]
fn malformed_poll_content_and_state_events_are_not_admitted() {
    for malformed in [
        Value::Null,
        json!({}),
        json!({"org.matrix.msc1767.text":"Fallback alone is not a supported poll"}),
        json!({"org.matrix.msc3381.poll.start":{
            "question":{"org.matrix.msc1767.text":42}, "answers":[]
        }}),
        json!({"org.matrix.msc3381.poll.start":{
            "question":{"org.matrix.msc1767.text":"Question"}, "answers":[]
        }}),
    ] {
        let mut event = poll("Question");
        event["content"] = malformed;
        assert!(notification_preview(&event).is_none());
    }
    let mut state = poll("Question");
    state["state_key"] = json!("");
    assert!(notification_preview(&state).is_none());
}

#[test]
fn poll_votes_closures_and_unsupported_event_types_do_not_notify() {
    for kind in [
        "org.matrix.msc3381.poll.response",
        "org.matrix.msc3381.poll.end",
        "m.poll.start",
        "m.poll.response",
        "m.poll.end",
        "m.reaction",
        "m.room.member",
        "",
    ] {
        let mut event = poll("Question");
        event["type"] = json!(kind);
        event["content"]["m.relates_to"] = json!({"rel_type":"m.thread", "event_id":"$root:test"});
        assert!(notification_preview(&event).is_none(), "admitted {kind}");
    }
}

#[test]
fn poll_notification_threads_use_the_original_validated_thread_relation() {
    let mut event = poll("Thread question");
    event["content"]["m.relates_to"] = json!({
        "rel_type":"m.thread", "event_id":"$root:test", "is_falling_back":true,
        "m.in_reply_to":{"event_id":"$latest:test"}
    });
    assert_eq!(
        notification_preview(&event)
            .unwrap()
            .thread_root_id
            .as_deref(),
        Some("$root:test")
    );
    event["content"]["m.new_content"] = json!({
        "m.relates_to":{"rel_type":"m.thread", "event_id":"$spoof:test"}
    });
    // Ruma also validates any supplied new content, even on a non-edit.
    // A malformed nested poll must not be used as an alternative preview.
    assert!(notification_preview(&event).is_none());
    event["content"]
        .as_object_mut()
        .unwrap()
        .remove("m.new_content");
    for relation in [
        Value::Null,
        json!({"m.in_reply_to":{"event_id":"$latest:test"}}),
        json!({"rel_type":"m.reference", "event_id":"$reference:test"}),
        json!({"rel_type":"m.thread", "event_id":"invalid"}),
        json!({"rel_type":"m.thread", "event_id":42}),
    ] {
        event["content"]["m.relates_to"] = relation;
        // Invalid typed relations may reject the whole event; neither outcome
        // may silently assign another conversation's thread.
        assert!(
            notification_preview(&event)
                .and_then(|preview| preview.thread_root_id)
                .is_none()
        );
    }
}

#[test]
fn ordinary_text_and_undecrypted_envelopes_keep_their_existing_previews() {
    let mut text = json!({"type":"m.room.message", "content":{"body":"Message"}});
    assert_eq!(
        notification_preview(&text).unwrap().body.as_deref(),
        Some("Message")
    );
    text["content"]["body"] = json!(42);
    assert!(notification_preview(&text).unwrap().body.is_none());

    let encrypted = json!({"type":"m.room.encrypted", "content":{
        "body":"Never trust envelope previews", "org.matrix.msc1767.text":"Spoof",
        "m.relates_to":{"rel_type":"m.thread", "event_id":"$root:test"}
    }});
    let preview = notification_preview(&encrypted).unwrap();
    assert!(preview.body.is_none());
    assert_eq!(preview.thread_root_id.as_deref(), Some("$root:test"));
    for mut event in [text, encrypted] {
        event["content"]["m.relates_to"] =
            json!({"rel_type":"m.replace", "event_id":"$original:test"});
        assert!(notification_preview(&event).is_none());
        event["content"]["m.relates_to"] = Value::Null;
        event["unsigned"]["redacted_because"] = json!({});
        assert!(notification_preview(&event).is_none());
    }
}
