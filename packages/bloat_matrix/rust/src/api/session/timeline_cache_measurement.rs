//! Headless real-SDK measurements, reachable only through the private test worker.
use std::{process::Command, sync::Weak, time::Instant};

use serde_json::{Value, json};

use super::*;

fn rss_kib() -> Result<u64, String> {
    let output = Command::new("/bin/ps")
        .args(["-p", &std::process::id().to_string(), "-o", "rss="])
        .output()
        .map_err(|_| "Could not sample benchmark RSS")?;
    if !output.status.success() {
        return Err("Could not sample benchmark RSS".into());
    }
    String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .map_err(|_| "Invalid benchmark RSS sample".into())
}

async fn select(session: &ChatSession, room: &str) -> Result<Arc<Timeline>, String> {
    let previous = session.timeline_generation.fetch_add(1, Ordering::SeqCst);
    session.close_timeline(previous).await;
    let room = session.room(room).map_err(|error| error.message)?;
    let timeline = session
        .open_timeline(&room, None, Some(previous + 1))
        .await
        .map_err(|error| error.message)?;
    *session.active_timeline.lock().await = Some(ActiveTimeline {
        subscription_id: previous + 1,
        timeline: timeline.clone(),
        thread_root: None,
        cancel: session.stop.child_token(),
    });
    Ok(timeline)
}

async fn clear(session: &ChatSession, capacity: usize) {
    let active = session.timeline_generation.load(Ordering::SeqCst);
    session.close_timeline(active).await;
    *session.recent_timelines.lock().await = TimelineCache::with_live_capacity(capacity);
    // Allow SDK abort-on-drop tasks to release their buffers before sampling.
    tokio::time::sleep(Duration::from_millis(100)).await;
}

async fn projected_count(timeline: &Timeline, session: &ChatSession) -> usize {
    map_window_for_user(
        timeline.items().await.iter().map(Arc::as_ref),
        session.client.user_id(),
    )
    .into_iter()
    .filter(|row| matches!(row.kind, MessageKind::Text))
    .count()
}

async fn load_history(
    timeline: &Timeline,
    session: &ChatSession,
    count: usize,
) -> Result<(), String> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(90);
    while projected_count(timeline, session).await < count {
        if tokio::time::Instant::now() >= deadline {
            return Err("Encrypted benchmark history did not decrypt in time".into());
        }
        timeline
            .paginate_backwards(100)
            .await
            .map_err(|_| "Could not load encrypted benchmark history")?;
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    Ok(())
}

pub(super) async fn run(session: &ChatSession, args: &Value) -> Result<Value, String> {
    let capacity = args["capacity"].as_u64().ok_or("Missing cache capacity")? as usize;
    if ![2, 3, 5].contains(&capacity) {
        return Err("Benchmark capacity must be 2, 3 or 5".into());
    }
    let rooms = args["rooms"]
        .as_array()
        .ok_or("Missing benchmark rooms")?
        .iter()
        .map(|room| room.as_str().ok_or("Invalid benchmark room"))
        .collect::<Result<Vec<_>, _>>()?;
    if rooms.len() != 5 {
        return Err("Benchmark requires five rooms".into());
    }
    let count = args["history_count"].as_u64().unwrap_or(500) as usize;
    if !(100..=500).contains(&count) {
        return Err("Benchmark history must be 100–500 rows per room".into());
    }
    clear(session, capacity).await;
    if args["stage"] == "cancellation" {
        // A current-thread worker cannot poll the spawned SDK build before we
        // synchronously observe Pending and drop its first UI-style waiter.
        if !matches!(
            tokio::runtime::Handle::current().runtime_flavor(),
            tokio::runtime::RuntimeFlavor::CurrentThread
        ) {
            return Err("Cancellation acceptance requires the single-thread test worker".into());
        }
        let mut first = Box::pin(tokio::task::unconstrained(select(session, rooms[0])));
        if futures_util::poll!(first.as_mut()).is_ready() {
            return Err("First initial room load did not suspend".into());
        }
        if !session
            .recent_timelines
            .try_lock()
            .map_err(|_| "Unexpected concurrent timeline cache access")?
            .is_loading_live(rooms[0])
        {
            return Err("First room did not admit an unfinished cache-owned load".into());
        }
        drop(first);
        let mut second = Box::pin(tokio::task::unconstrained(select(session, rooms[1])));
        if futures_util::poll!(second.as_mut()).is_ready() {
            return Err("Second initial room load did not suspend".into());
        }
        let second = tokio::time::timeout(Duration::from_secs(30), second)
            .await
            .map_err(|_| "Second room was blocked by abandoned first waiter")??;
        let old_generation = session.timeline_generation.load(Ordering::SeqCst) - 1;
        let third_room = session.room(rooms[2]).map_err(|error| error.message)?;
        let stale = session
            .open_timeline(&third_room, None, Some(old_generation))
            .await;
        if !matches!(
            stale,
            Err(CoreError {
                kind: CoreErrorKind::RoomUnavailable,
                ..
            })
        ) {
            return Err("Stale selection unexpectedly admitted a room load".into());
        }
        {
            let mut cache = session.recent_timelines.lock().await;
            if cache.is_loading_live(rooms[2]) || cache.get(rooms[2], None).is_some() {
                return Err("Stale selection displaced retained room work".into());
            }
            if !cache
                .get(rooms[1], None)
                .is_some_and(|value| Arc::ptr_eq(&value, &second))
            {
                return Err("Stale selection replaced the selected room".into());
            }
        }
        drop(second);
        let first = tokio::time::timeout(Duration::from_secs(30), async {
            loop {
                if let Some(timeline) = session.recent_timelines.lock().await.get(rooms[0], None) {
                    break timeline;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .map_err(|_| "Abandoned first room did not finish in the background")?;
        let revisited = select(session, rooms[0]).await?;
        if !Arc::ptr_eq(&first, &revisited) {
            return Err("Revisiting the first room rebuilt its completed timeline".into());
        }
        load_history(&revisited, session, 1).await?;
        let rows = projected_count(&revisited, session).await;
        return Ok(json!({
            "initial_build_pending":true,"abandoned_waiter_completed_in_background":true,
            "selected_second_room_completed":true,"same_timeline_reused":true,
            "stale_selection_did_not_admit_or_displace":true,
            "decrypted_rows":rows,
        }));
    }
    if args["stage"] == "prepare" {
        for room in &rooms {
            let timeline = select(session, room).await?;
            load_history(&timeline, session, count).await?;
        }
        clear(session, capacity).await;
        return Ok(json!({"prepared":true, "rooms":rooms.len(), "rows_per_room":count}));
    }
    if args["stage"] != "measure" {
        return Err("Unknown timeline benchmark stage".into());
    }
    let mut rapid = Vec::new();
    for _ in 0..5 {
        clear(session, capacity).await;
        let baseline = rss_kib()?;
        let mut pending = 0;
        let burst = Instant::now();
        for room in rooms.iter().take(4) {
            let mut opening = Box::pin(tokio::task::unconstrained(select(session, room)));
            match futures_util::poll!(opening.as_mut()) {
                std::task::Poll::Pending => pending += 1,
                std::task::Poll::Ready(Ok(_)) => {}
                std::task::Poll::Ready(Err(error)) => return Err(error),
            }
            // Mimic switching away immediately: only the UI waiter is dropped.
        }
        let selected = Instant::now();
        let latest = select(session, rooms[4]).await?;
        let rows = projected_count(&latest, session).await;
        let selected_us = selected.elapsed().as_micros() as u64;
        let burst_us = burst.elapsed().as_micros() as u64;
        let foreground_rss = rss_kib()?;
        tokio::time::timeout(Duration::from_secs(30), async {
            loop {
                let mut cache = session.recent_timelines.lock().await;
                if rooms[5 - capacity..]
                    .iter()
                    .all(|room| cache.get(room, None).is_some())
                {
                    break;
                }
                drop(cache);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .map_err(|_| "Retained rapid-switch loads did not finish")?;
        let mut cache = session.recent_timelines.lock().await;
        if !cache
            .get(rooms[4], None)
            .is_some_and(|value| Arc::ptr_eq(&value, &latest))
        {
            return Err("Background completion displaced the current room".into());
        }
        let retained = rooms
            .iter()
            .filter(|room| cache.get(room, None).is_some())
            .count();
        if retained != capacity {
            return Err("Ready and loading rooms did not share the configured budget".into());
        }
        drop(cache);
        rapid.push(json!({"cancelled_pending_waiters":pending,"latest_open_and_project_us":selected_us,
            "burst_start_to_latest_us":burst_us,"initial_rows":rows,"retained_rooms":retained,
            "baseline_rss_kib":baseline,"foreground_rss_kib":foreground_rss,"settled_rss_kib":rss_kib()?}));
    }
    let mut phases = Vec::new();
    for working_set in [2, 3, 5] {
        clear(session, capacity).await;
        let baseline = rss_kib()?;
        let mut peak = baseline;
        let mut weak = HashMap::<String, Weak<Timeline>>::new();
        let mut samples = Vec::new();
        let mut hits = 0;
        for round in 0..6 {
            for room in rooms.iter().take(working_set) {
                let started = Instant::now();
                let timeline = select(session, room).await?;
                let reused = weak
                    .get(*room)
                    .and_then(Weak::upgrade)
                    .is_some_and(|old| Arc::ptr_eq(&old, &timeline));
                let rows = projected_count(&timeline, session).await;
                let elapsed_us = started.elapsed().as_micros() as u64;
                if rows < count {
                    load_history(&timeline, session, count).await?;
                }
                let ready_us = started.elapsed().as_micros() as u64;
                weak.insert((*room).to_owned(), Arc::downgrade(&timeline));
                if round > 0 {
                    hits += usize::from(reused);
                    samples.push(
                        json!({"open_and_project_us":elapsed_us,"ready_with_history_us":ready_us,"reused":reused,"initial_rows":rows,"ready_rows":count}),
                    );
                }
                drop(timeline);
                peak = peak.max(rss_kib()?);
            }
        }
        phases.push(json!({
            "working_set":working_set, "revisits":samples.len(), "cache_hits":hits,
            "baseline_rss_kib":baseline, "peak_sampled_rss_kib":peak,
            "ending_rss_kib":rss_kib()?, "samples":samples,
        }));
    }
    clear(session, capacity).await;
    Ok(
        json!({"capacity":capacity,"rapid_cold_switches":rapid,"phases":phases,"released_rss_kib":rss_kib()?}),
    )
}
