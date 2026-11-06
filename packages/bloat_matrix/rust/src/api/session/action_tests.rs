//! Real encrypted two-client checks, invoked by the disposable-server probe.
use super::*;

async fn rows(timeline: &Timeline, viewer: &ChatSession) -> Vec<TimelineMessage> {
    map_window_for_user(
        timeline.items().await.iter().map(Arc::as_ref),
        viewer.client.user_id(),
    )
}

async fn local(
    timeline: &Timeline,
    viewer: &ChatSession,
    condition: impl Fn(&[TimelineMessage]) -> bool,
) -> Vec<TimelineMessage> {
    for _ in 0..100 {
        let value = rows(timeline, viewer).await;
        if condition(&value) {
            return value;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("expected local message action did not update the timeline");
}

async fn synced(
    sender: &ChatSession,
    viewer: &ChatSession,
    timeline: &Timeline,
    condition: impl Fn(&[TimelineMessage]) -> bool,
) -> Vec<TimelineMessage> {
    for _ in 0..80 {
        let settings = || SyncSettings::default().timeout(Duration::from_millis(50));
        sender.client.sync_once(settings()).await.unwrap();
        viewer.client.sync_once(settings()).await.unwrap();
        let value = rows(timeline, viewer).await;
        if condition(&value) {
            return value;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("expected encrypted message action did not reach the other client");
}

pub(super) async fn exercise_actions(
    alice: &ChatSession,
    bob: &ChatSession,
    alice_timeline: Arc<Timeline>,
    bob_timeline: Arc<Timeline>,
) {
    let room = alice_timeline.room().room_id().to_string();
    for (owner, timeline) in [(alice, &alice_timeline), (bob, &bob_timeline)] {
        *owner.active_timeline.lock().await = Some(ActiveTimeline {
            thread_root: None,
            subscription_id: 50,
            timeline: timeline.clone(),
            cancel: owner.stop.child_token(),
        });
    }
    alice
        .send_text(room.clone(), "Message action target".to_owned())
        .await
        .unwrap();
    let peer = synced(alice, bob, &bob_timeline, |rows| {
        rows.iter().any(|row| row.body == "Message action target")
    })
    .await;
    let target_bob = peer
        .iter()
        .find(|row| row.body == "Message action target")
        .unwrap()
        .clone();
    assert!(
        !target_bob.can_edit
            && !target_bob.can_redact
            && target_bob.can_reply
            && target_bob.can_react
    );
    assert_eq!(
        bob.edit_message(
            room.clone(),
            target_bob.id.clone(),
            "Forbidden edit".to_owned()
        )
        .await
        .unwrap_err()
        .kind,
        CoreErrorKind::InvalidInput
    );
    assert!(
        bob.redact_message(room.clone(), target_bob.id.clone())
            .await
            .is_err()
    );
    assert!(
        alice
            .reply_message(room.clone(), "stale-row".to_owned(), "Not sent".to_owned())
            .await
            .is_err()
    );
    let own = local(&alice_timeline, alice, |rows| {
        rows.iter().any(|row| row.event_id == target_bob.event_id)
    })
    .await;
    let target_alice = own
        .into_iter()
        .find(|row| row.event_id == target_bob.event_id)
        .unwrap();

    // Poll the extra SDK builders in their own task rather than nesting their
    // large debug stack frames under this already large integration test.
    tokio::spawn(scoped_action_handles(
        alice.timeline_view().unwrap(),
        room.clone(),
        target_alice.event_id.clone(),
        target_alice.id.clone(),
    ))
    .await
    .unwrap();

    bob.reply_message(
        room.clone(),
        target_bob.id.clone(),
        "Encrypted reply action".to_owned(),
    )
    .await
    .unwrap();
    let received = synced(bob, alice, &alice_timeline, |rows| {
        rows.iter().any(|row| row.body == "Encrypted reply action")
    })
    .await;
    let reply = received
        .iter()
        .find(|row| row.body == "Encrypted reply action")
        .unwrap();
    let quote = reply.reply.as_ref().unwrap();
    assert_eq!(Some(quote.event_id.clone()), target_bob.event_id);
    assert_eq!(quote.body, "Message action target");
    assert_eq!(quote.sender_id, alice.client.user_id().unwrap().as_str());

    alice
        .edit_message(
            room.clone(),
            target_alice.id.clone(),
            "Edited action target".to_owned(),
        )
        .await
        .unwrap();
    let updated = synced(alice, bob, &bob_timeline, |rows| {
        rows.iter().any(|row| {
            row.event_id == target_bob.event_id && row.body == "Edited action target" && row.edited
        })
    })
    .await;
    assert_eq!(
        updated
            .iter()
            .find(|row| row.event_id == target_bob.event_id)
            .unwrap()
            .id,
        target_bob.id
    );
    assert_eq!(
        updated
            .iter()
            .find(|row| row.body == "Encrypted reply action")
            .unwrap()
            .reply
            .as_ref()
            .unwrap()
            .body,
        "Edited action target"
    );

    bob.toggle_reaction(room.clone(), target_bob.id.clone(), "👍".to_owned())
        .await
        .unwrap();
    let reacted = synced(bob, alice, &alice_timeline, |rows| {
        rows.iter().any(|row| {
            row.event_id == target_bob.event_id
                && row.reactions.iter().any(|r| r.key == "👍" && r.count == 1)
        })
    })
    .await;
    assert!(
        !reacted
            .iter()
            .find(|row| row.event_id == target_bob.event_id)
            .unwrap()
            .reactions[0]
            .selected
    );
    let own_reaction = rows(&bob_timeline, bob).await;
    assert!(
        own_reaction
            .iter()
            .find(|row| row.event_id == target_bob.event_id)
            .unwrap()
            .reactions
            .iter()
            .any(|r| r.key == "👍" && r.selected)
    );
    bob.toggle_reaction(room.clone(), target_bob.id.clone(), "👍".to_owned())
        .await
        .unwrap();
    synced(bob, alice, &alice_timeline, |rows| {
        rows.iter().any(|row| {
            row.event_id == target_bob.event_id && row.reactions.iter().all(|r| r.key != "👍")
        })
    })
    .await;

    alice
        .send_text(room.clone(), "Removal to cancel".to_owned())
        .await
        .unwrap();
    let sent = synced(alice, bob, &bob_timeline, |rows| {
        rows.iter().any(|row| row.body == "Removal to cancel")
    })
    .await;
    let removal_event = sent
        .iter()
        .find(|row| row.body == "Removal to cancel")
        .unwrap()
        .event_id
        .clone();
    let own = synced(bob, alice, &alice_timeline, |rows| {
        rows.iter()
            .any(|row| row.event_id == removal_event && row.can_redact)
    })
    .await;
    let removal_row = own
        .iter()
        .find(|row| row.event_id == removal_event)
        .unwrap()
        .id
        .clone();

    alice.client.send_queue().set_enabled(false).await;
    alice
        .send_text(room.clone(), "Queued before editing".to_owned())
        .await
        .unwrap();
    let pending = local(&alice_timeline, alice, |rows| {
        rows.iter().any(|row| row.body == "Queued before editing")
    })
    .await;
    let queued = pending
        .iter()
        .find(|row| row.body == "Queued before editing")
        .unwrap()
        .clone();
    alice
        .edit_message(
            room.clone(),
            queued.id.clone(),
            "Queued edited once".to_owned(),
        )
        .await
        .unwrap();
    let edited = local(&alice_timeline, alice, |rows| {
        rows.iter().any(|row| row.body == "Queued edited once")
    })
    .await;
    assert_eq!(
        edited
            .iter()
            .find(|row| row.body == "Queued edited once")
            .unwrap()
            .transaction_id,
        queued.transaction_id
    );

    alice
        .reply_message(
            room.clone(),
            target_alice.id.clone(),
            "Offline reply".to_owned(),
        )
        .await
        .unwrap();
    let reply = local(&alice_timeline, alice, |rows| {
        rows.iter().any(|row| row.body == "Offline reply")
    })
    .await;
    let reply_id = reply
        .iter()
        .find(|row| row.body == "Offline reply")
        .unwrap()
        .id
        .clone();
    alice
        .edit_message(room.clone(), reply_id, "Edited offline reply".to_owned())
        .await
        .unwrap();

    alice
        .send_text(room.clone(), "Cancelled before reconnect".to_owned())
        .await
        .unwrap();
    let cancel = local(&alice_timeline, alice, |rows| {
        rows.iter()
            .any(|row| row.body == "Cancelled before reconnect")
    })
    .await;
    let cancelled = cancel
        .iter()
        .find(|row| row.body == "Cancelled before reconnect")
        .unwrap()
        .transaction_id
        .clone()
        .unwrap();
    alice
        .cancel_message(room.clone(), cancelled.clone())
        .await
        .unwrap();
    local(&alice_timeline, alice, |rows| {
        rows.iter()
            .all(|row| row.body != "Cancelled before reconnect")
    })
    .await;
    assert!(alice.cancel_message(room.clone(), cancelled).await.is_err());

    alice
        .redact_message(room.clone(), removal_row)
        .await
        .unwrap();
    local(&alice_timeline, alice, |rows| {
        rows.iter()
            .any(|row| row.event_id == removal_event && row.kind == MessageKind::Redacted)
    })
    .await;
    let mut pending = rows(&alice_timeline, alice).await;
    super::super::message_actions::attach_pending_changes(alice_timeline.room(), &mut pending)
        .await
        .unwrap();
    let redaction = pending
        .iter()
        .find(|row| row.event_id == removal_event)
        .unwrap()
        .pending_changes
        .iter()
        .find(|change| change.kind == "removal")
        .unwrap();
    assert!(!redaction.can_retry);
    alice
        .cancel_message(room.clone(), redaction.transaction_id.clone())
        .await
        .unwrap();
    local(&alice_timeline, alice, |rows| {
        rows.iter()
            .any(|row| row.event_id == removal_event && row.body == "Removal to cancel")
    })
    .await;

    alice.client.send_queue().set_enabled(true).await;
    let delivered = synced(alice, bob, &bob_timeline, |rows| {
        rows.iter().any(|row| row.body == "Queued edited once")
            && rows.iter().any(|row| row.body == "Edited offline reply")
    })
    .await;
    assert_eq!(
        delivered
            .iter()
            .filter(|row| row.body == "Queued edited once")
            .count(),
        1
    );
    assert!(
        delivered
            .iter()
            .all(|row| row.body != "Queued before editing"
                && row.body != "Cancelled before reconnect")
    );
    assert_eq!(
        delivered
            .iter()
            .find(|row| row.body == "Edited offline reply")
            .unwrap()
            .reply
            .as_ref()
            .unwrap()
            .event_id,
        target_bob.event_id.clone().unwrap()
    );

    alice
        .redact_message(room.clone(), target_alice.id)
        .await
        .unwrap();
    let redacted = synced(alice, bob, &bob_timeline, |rows| {
        rows.iter()
            .any(|row| row.event_id == target_bob.event_id && row.kind == MessageKind::Redacted)
    })
    .await;
    assert_eq!(
        redacted
            .iter()
            .find(|row| row.body == "Encrypted reply action")
            .unwrap()
            .reply
            .as_ref()
            .unwrap()
            .body,
        "Message removed"
    );
}

async fn scoped_action_handles(
    view: ChatSession,
    room: String,
    event_id: Option<String>,
    foreign_handle: String,
) {
    // Production builders must namespace handles across independent views and
    // rebuilt timelines. Even the same event must not accept another owner's
    // row handle; callers rebind by stable identity before issuing a mutation.
    let sdk_room = view.room(&room).unwrap();
    let main = view.open_timeline(&sdk_room, None, None).await.unwrap();
    let main_target = local(&main, &view, |rows| {
        rows.iter().any(|row| row.event_id == event_id)
    })
    .await
    .into_iter()
    .find(|row| row.event_id == event_id)
    .unwrap();
    assert!(Arc::ptr_eq(
        &main,
        &view.open_timeline(&sdk_room, None, None).await.unwrap()
    ));
    *view.recent_timelines.lock().await = TimelineCache::default();
    let side = view.open_timeline(&sdk_room, None, None).await.unwrap();
    let side_target = local(&side, &view, |rows| {
        rows.iter().any(|row| row.event_id == event_id)
    })
    .await
    .into_iter()
    .find(|row| row.event_id == event_id)
    .unwrap();
    assert_ne!(main_target.id, side_target.id);
    *view.active_timeline.lock().await = Some(ActiveTimeline {
        thread_root: None,
        subscription_id: 1,
        timeline: side,
        cancel: view.stop.child_token(),
    });
    for stale_handle in [main_target.id, foreign_handle] {
        assert_eq!(
            view.redact_message(room.clone(), stale_handle)
                .await
                .unwrap_err()
                .kind,
            CoreErrorKind::InvalidInput
        );
    }
    view.shutdown().await;
}
