//! A test-only worker controlled over private pipes. Never built into Bloat.
use std::{
    collections::HashMap,
    io::{BufRead, Write},
    sync::Mutex as StdMutex,
};

use matrix_sdk::ruma::{
    api::client::{room::create_room, uiaa},
    serde::Raw,
};
use serde_json::{Value, json};

use super::*;
use matrix_sdk::ruma::events::room::message::RoomMessageEventContent;

#[derive(Default)]
struct Worker {
    session: Option<Arc<ChatSession>>,
    browser: Option<super::super::auth::BrowserSignIn>,
    timelines: HashMap<String, Arc<Timeline>>,
    status: Arc<StdMutex<Value>>,
    sync: Option<tokio::task::JoinHandle<()>>,
    generation: u32,
    sliding: Option<matrix_sdk_ui::sync_service::SyncService>,
    verification: Option<super::super::security::DeviceVerification>,
}

fn text<'a>(value: &'a Value, key: &str) -> Result<&'a str, String> {
    value[key]
        .as_str()
        .ok_or_else(|| format!("Missing test argument: {key}"))
}

fn core(error: CoreError) -> String {
    error.message
}

impl Worker {
    async fn command(&mut self, args: &Value) -> Result<Value, String> {
        match text(args, "op")? {
            "browser_begin" => {
                let browser = super::super::auth::BrowserSignIn::begin(
                    text(args, "server")?.to_owned(),
                    text(args, "path")?.to_owned(),
                    text(args, "secret")?.to_owned(),
                    args["client_id"].as_str().map(str::to_owned),
                )
                .await
                .map_err(core)?;
                let url = browser.authorization_url();
                self.browser = Some(browser);
                return Ok(json!(url));
            }
            "browser_finish" => {
                let browser = self.browser.as_ref().ok_or("No browser flow")?;
                self.session = Some(Arc::new(
                    browser
                        .finish(text(args, "callback")?.to_owned())
                        .await
                        .map_err(core)?,
                ));
                return self.record().await;
            }
            "browser_cancel" => {
                self.browser
                    .as_ref()
                    .ok_or("No browser flow")?
                    .cancel()
                    .await;
                return Ok(Value::Null);
            }
            "login" | "restore" => {
                if self.session.is_some() {
                    return Err("Already initialized".into());
                }
                let server = text(args, "server")?.to_owned();
                if !server.starts_with("http://127.0.0.1:") {
                    return Err("Only loopback test servers are permitted".into());
                }
                let path = text(args, "path")?.to_owned();
                let secret = text(args, "secret")?.to_owned();
                let session = if args["op"] == "restore" {
                    ChatSession::restore(server, text(args, "session")?.to_owned(), path, secret)
                        .await
                } else {
                    ChatSession::login(
                        server,
                        text(args, "user")?.to_owned(),
                        text(args, "password")?.to_owned(),
                        path,
                        secret,
                    )
                    .await
                }
                .map_err(core)?;
                self.session = Some(Arc::new(session));
                return self.record().await;
            }
            "quit" => {
                if let Some(service) = self.sliding.take() {
                    service.stop().await;
                }
                if let Some(session) = &self.session {
                    session.shutdown().await;
                }
                if let Some(sync) = self.sync.take() {
                    let _ = sync.await;
                }
                return Ok(Value::Null);
            }
            _ => {}
        }
        let session = self.session.as_ref().ok_or("Not initialized")?.clone();
        match text(args, "op")? {
            "record" => self.record().await,
            "profile_timelines" => {
                if !self.timelines.is_empty() {
                    return Err("Timeline benchmark requires a fresh worker".into());
                }
                super::timeline_cache_measurement::run(&session, args).await
            }
            "media_storage" | "clear_media" => {
                let value=if args["op"]=="clear_media" {session.clear_downloaded_media().await}else{session.media_storage_usage().await}.map_err(core)?;
                Ok(json!({"bytes":value.bytes,"known":value.known}))
            }
            "account_devices" => {
                let devices=session.account_devices().await.map_err(core)?;
                Ok(json!(devices.into_iter().map(|d|json!({"id":d.id,"name":d.name,"current":d.current,"trust":d.trust})).collect::<Vec<_>>()))
            }
            "remove_device" => {
                // This worker's convenience command starts a fresh attempt on
                // every call. No challenge is retained between pipe commands.
                let attempt = session.begin_device_removal(text(args,"device")?.to_owned()).await.map_err(core)?;
                if let Some(attempt) = attempt {
                    if let Some(password) = args["password"].as_str() {
                        attempt.submit_password(password.to_owned()).await.map_err(core)?;
                    } else {
                        return Ok(json!({"password_required":true}));
                    }
                }
                Ok(json!({"password_required":false}))
            },
            "search_cache" => {
                let query=text(args,"query")?.trim().to_lowercase();
                let room=args["room"].as_str().map(RoomId::parse).transpose().map_err(|_|"Bad room")?;
                let result=session.scan_cached_messages(&query,room.as_deref()).await.map_err(core)?;
                Ok(json!({"results":result.results.into_iter().map(|r|json!({"room":r.room_id,"event":r.event_id,"body":r.body})).collect::<Vec<_>>(),"events":result.scanned_events,"rooms":result.scanned_rooms,"limited":result.limited}))
            }

            "refresh" => {
                session
                    .client
                    .matrix_auth()
                    .refresh_access_token()
                    .await
                    .map_err(|_| "Could not refresh disposable session")?;
                self.record().await
            }
            "whoami" => {
                let response = session
                    .client
                    .whoami()
                    .await
                    .map_err(|_| "Could not validate disposable session")?;
                Ok(json!({"user": response.user_id, "device": response.device_id}))
            }
            "start_sliding_sync" => {
                if self.sliding.is_some() { return Err("Sliding sync already started".into()); }
                if let Some(task)=self.sync.take() {task.abort();let _=task.await;}
                let service=matrix_sdk_ui::sync_service::SyncService::builder((*session.client).clone())
                    .with_offline_mode().build().await.map_err(|_|"Could not build sliding sync fixture")?;
                let id=RoomId::parse(text(args,"room")?).map_err(|_|"Invalid fixture room")?;
                service.room_list_service().set_room_subscriptions(&[&id]).await;
                service.start().await;
                self.sliding=Some(service);
                Ok(Value::Null)
            }
            "sliding_state" => {
                use matrix_sdk_ui::sync_service::State;
                let service=self.sliding.as_ref().ok_or("No sliding sync")?;
                Ok(json!(match service.state().get() {
                    State::Idle=>"Idle",State::Running=>"Running",State::Terminated=>"Terminated",
                    State::Error(_)=>"Error",State::Offline=>"Offline",
                }))
            }
            "stop_sliding_sync" => {if let Some(service)=self.sliding.take(){service.stop().await;}Ok(Value::Null)}
            "start_sync" => {
                if self.sync.is_some() || self.sliding.is_some() {
                    return Err("Sync already started".into());
                }
                let status = self.status.clone();
                *status.lock().unwrap() =
                    json!({"state": "Connecting", "rooms": [], "transitions": []});
                self.sync = Some(tokio::spawn(async move {
                    let _ = session.sync_rooms(|update| {
                        let mut status = status.lock().unwrap();
                        let mut transitions = status["transitions"].as_array().cloned().unwrap_or_default();
                        let state = format!("{:?}", update.status);
                        if transitions.last() != Some(&json!(state)) { transitions.push(json!(state)); }
                        *status = json!({"state": state, "transitions": transitions,
                            "revision": update.action_revision,
                            "invitations": update.invitations.iter().map(|invite| json!({"id": invite.id, "name": invite.name,
                                "inviter": invite.inviter_id, "direct": invite.is_direct, "encrypted": invite.encrypted})).collect::<Vec<_>>(),
                            "rooms": update.rooms.iter().map(|room| json!({"id": room.id, "name": room.name,
                                "unread": room.unread_count, "encrypted": room.encrypted})).collect::<Vec<_>>()});
                        std::future::ready(true)
                    }).await;
                }));
                Ok(Value::Null)
            }
            "state" => Ok(self.status.lock().unwrap().clone()),
            "start_dm" | "accept_invite" | "decline_invite" | "leave_room" | "join_room" => {
                let change = match text(args, "op")? {
                    "start_dm" => {
                        session
                            .start_direct_message(text(args, "user")?.to_owned())
                            .await
                    }
                    "accept_invite" => {
                        session
                            .accept_invitation(text(args, "room")?.to_owned())
                            .await
                    }
                    "decline_invite" => {
                        session
                            .decline_invitation(text(args, "room")?.to_owned())
                            .await
                    }
                    "leave_room" => session.leave_room(text(args, "room")?.to_owned()).await,
                    _ => session.join_room(text(args, "target")?.to_owned()).await,
                }
                .map_err(core)?;
                Ok(
                    json!({"revision": change.revision, "room": change.room.map(|room| json!({"id": room.id, "encrypted": room.encrypted}))}),
                )
            }
            "parallel_dm" => {
                let user = text(args, "user")?.to_owned();
                let (first, second) = tokio::join!(
                    session.start_direct_message(user.clone()),
                    session.start_direct_message(user)
                );
                Ok(json!([
                    first.map_err(core)?.room.unwrap().id,
                    second.map_err(core)?.room.unwrap().id
                ]))
            }
            "pause_sends" => {
                session
                    .client
                    .send_queue()
                    .set_enabled(!args["paused"].as_bool().unwrap_or(false))
                    .await;
                Ok(Value::Null)
            }
            "cached_rooms" => Ok(json!(
                session
                    .client
                    .joined_rooms()
                    .iter()
                    .map(|room| room.room_id().to_string())
                    .collect::<Vec<_>>()
            )),
            "bootstrap" => {
                let encryption = session.client.encryption();
                let existing = encryption
                    .request_user_identity(session.client.user_id().unwrap())
                    .await
                    .map_err(|_| "Could not check disposable identity")?;
                if existing.is_some() {
                    if encryption
                        .cross_signing_status()
                        .await
                        .is_some_and(|keys| keys.is_complete())
                    {
                        return Ok(Value::Null);
                    }
                    return Err(
                        "This account already has an identity; the fixture will not reset it"
                            .into(),
                    );
                }
                if let Err(error) = session
                    .client
                    .encryption()
                    .bootstrap_cross_signing(None)
                    .await
                {
                    let challenge = error
                        .as_uiaa_response()
                        .ok_or("Could not initialize disposable identity")?;
                    let mut auth = uiaa::Password::new(
                        uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(
                            session.client.user_id().unwrap().to_string(),
                        )),
                        text(args, "password")?.to_owned(),
                    );
                    auth.session = challenge.session.clone();
                    session
                        .client
                        .encryption()
                        .bootstrap_cross_signing(Some(uiaa::AuthData::Password(auth)))
                        .await
                        .map_err(|_| "Could not sign disposable device")?;
                }
                Ok(Value::Null)
            }
            "offers" => Ok(json!(session.verification_inbox.offers().await.into_iter().map(|offer| json!({"id": offer.id, "user": offer.user_id, "device": offer.device_id})).collect::<Vec<_>>())),
            "accept_verification" => { self.verification = Some(session.accept_verification_offer(text(args, "id")?.to_owned()).await.map_err(core)?); Ok(Value::Null) }
            "reject_verification" => { session.reject_verification_offer(text(args, "id")?.to_owned()).await.map_err(core)?; Ok(Value::Null) }
            "verification_state" => { let v = self.verification.as_ref().ok_or("No verification")?; let state = v.update(&mut false, &mut false).await.map_err(core)?; Ok(json!({"stage":state.stage, "decimals":state.decimals})) }
            "confirm_verification" => { self.verification.as_ref().ok_or("No verification")?.confirm().await.map_err(core)?; Ok(Value::Null) }
            "recover" => { session.recover_keys(text(args,"key")?.to_owned()).await.map_err(core)?; Ok(Value::Null) }

            "directory" => {
                let d = session.room_directory(text(args,"room")?.to_owned(),args["query"].as_str().unwrap_or("").to_owned()).await.map_err(core)?;
                Ok(json!({"name":d.name,"topic":d.topic,"encrypted":d.encrypted,"invite":d.can_invite,"name_edit":d.can_set_name,"topic_edit":d.can_set_topic,"total":d.total,"matched":d.matched,"members":d.members.into_iter().map(|m|json!({"id":m.id,"name":m.name,"membership":m.membership})).collect::<Vec<_>>()}))
            }
            "create_private" => {
                let change = session.create_private_room(text(args,"name")?.to_owned(),args["topic"].as_str().unwrap_or("").to_owned()).await.map_err(core)?;
                Ok(json!({"room":change.room.map(|r|r.id),"revision":change.revision}))
            }
            "invite_member" => {session.invite_room_member(text(args,"room")?.to_owned(),text(args,"user")?.to_owned()).await.map_err(core)?; Ok(Value::Null)}
            "room_name" | "room_topic" => {session.set_room_metadata(text(args,"room")?.to_owned(),text(args,"value")?.to_owned(),text(args,"op")?=="room_topic").await.map_err(core)?; Ok(Value::Null)}
            "event_mentions" => {
                let room=session.room(text(args,"room")?).map_err(core)?;
                let id=matrix_sdk::ruma::EventId::parse(text(args,"event")?).map_err(|_|"Invalid fixture event")?;
                let event=room.event(&id, None).await.map_err(|_|"Could not fetch fixture event")?;
                let value:Value=serde_json::from_str(event.raw().json().get()).map_err(|_|"Invalid fixture event")?;
                Ok(value["content"]["m.mentions"].clone())
            }
            "space_children" => { let room = session.room(text(args,"room")?).map_err(core)?; let summary = super::super::rooms::summary(&room, None).await; Ok(json!({"is_space":summary.is_space, "children":summary.space_children})) }
            "thread_send" => { session.send_thread_text(text(args,"room")?.to_owned(), text(args,"root")?.to_owned(), text(args,"body")?.to_owned()).await.map_err(core)?; Ok(Value::Null) }
            "thread_read" => { session.mark_thread_read(text(args,"room")?.to_owned(), text(args,"root")?.to_owned(), text(args,"event")?.to_owned(), args["public"].as_bool().unwrap_or(false)).await.map_err(core)?; Ok(Value::Null) }
            "security" => {
                session
                    .client
                    .encryption()
                    .request_user_identity(session.client.user_id().unwrap())
                    .await
                    .map_err(|_| "Could not refresh disposable identity")?;
                let status = session.security_status().await.map_err(core)?;
                Ok(json!({"verified": status.verified, "recovery": status.recovery}))
            }
            "enable_recovery" => session
                .enable_key_recovery()
                .await
                .map(|key| json!(key))
                .map_err(core),
            "create_room" => {
                let mut request = create_room::v3::Request::new();
                request.name = Some(text(args, "name")?.to_owned());
                request.invite = if let Some(user) = args["invite"].as_str() {
                    vec![matrix_sdk::ruma::UserId::parse(user).map_err(|_| "Invalid local user")?]
                } else {
                    vec![]
                };
                request.is_direct = args["direct"].as_bool().unwrap_or(false);
                if args["public"].as_bool().unwrap_or(false) {
                    request.preset = Some(create_room::v3::RoomPreset::PublicChat);
                    request.visibility = matrix_sdk::ruma::api::client::room::Visibility::Public;
                    request.room_alias_name = args["alias"].as_str().map(str::to_owned);
                }
                request.initial_state = if args["encrypted"].as_bool().unwrap_or(true) {
                    vec![
                        Raw::from_json_string(
                            json!({"type": "m.room.encryption", "state_key": "",
                    "content": {"algorithm": "m.megolm.v1.aes-sha2"}})
                            .to_string(),
                        )
                        .unwrap(),
                    ]
                } else {
                    vec![]
                };
                let room = session
                    .client
                    .create_room(request)
                    .await
                    .map_err(|_| "Could not create test room")?;
                Ok(json!(room.room_id().as_str()))
            }
            "join" => {
                let room = RoomId::parse(text(args, "room")?).map_err(|_| "Invalid local room")?;
                session
                    .client
                    .join_room_by_id(&room)
                    .await
                    .map_err(|_| "Could not join test room")?;
                Ok(Value::Null)
            }
            "open" => {
                let room_id = text(args, "room")?;
                let room = session.room(room_id).map_err(core)?;
                let thread_root = args["root"].as_str().map(str::to_owned);
                let timeline = if let Some(root) = &thread_root {
                    session.open_thread_timeline(&room, root, args["event"].as_str()).await.map_err(core)?
                } else { session
                    .open_timeline(
                        &session.room(room_id).map_err(core)?,
                        args["event"].as_str(),
                        None,
                    )
                    .await
                    .map_err(core)?
                };
                self.generation += 1;
                *session.active_timeline.lock().await = Some(ActiveTimeline {
            thread_root,
                    subscription_id: self.generation,
                    timeline: timeline.clone(),
                    cancel: session.stop.child_token(),
                });
                self.timelines.insert(room_id.to_owned(), timeline);
                Ok(Value::Null)
            }
            "close_view" => {
                session.close_timeline(self.generation).await;
                self.timelines.remove(text(args, "room")?);
                Ok(Value::Null)
            }
            "probe_observer_wakers" => {
                struct Probe;
                impl futures_util::task::ArcWake for Probe {
                    fn wake_by_ref(_: &Arc<Self>) {}
                }
                fn retained<S: futures_util::Stream>(stream: S) -> (bool, bool) {
                    let marker = Arc::new(Probe);
                    let weak = Arc::downgrade(&marker);
                    let waker = futures_util::task::waker(marker.clone());
                    let mut pending = false;
                    {
                        let mut stream = Box::pin(stream);
                        let mut context = std::task::Context::from_waker(&waker);
                        for _ in 0..100 {
                            match stream.as_mut().poll_next(&mut context) {
                                std::task::Poll::Pending => {
                                    pending = true;
                                    break;
                                }
                                std::task::Poll::Ready(None) => break,
                                std::task::Poll::Ready(Some(_)) => {}
                            }
                        }
                    }
                    drop(waker);
                    drop(marker);
                    (pending, weak.strong_count() != 0)
                }
                let timeline = self
                    .timelines
                    .get(text(args, "room")?)
                    .ok_or("No timeline")?;
                let (_, updates) = timeline.subscribe().await;
                let receipts = timeline.subscribe_own_user_read_receipts_changed().await;
                let updates = retained(updates);
                let receipts = retained(receipts);
                Ok(
                    json!({"updates_pending":updates.0,"updates_retained":updates.1,
                    "receipts_pending":receipts.0,"receipts_retained":receipts.1}),
                )
            }
            "resolve_link" => {
                let result = session
                    .resolve_message_link(text(args, "link")?.to_owned())
                    .await
                    .map_err(core)?;
                Ok(json!({"room": result.room_id, "event": result.event_id}))
            }
            "newer" => session
                .load_newer(self.generation)
                .await
                .map(|value| json!(value))
                .map_err(core),
            "paginate" => session
                .load_earlier(self.generation)
                .await
                .map(|value| json!(value))
                .map_err(core),
            "debug_live_projection" => {
                let room_id = text(args, "room")?;
                let room = session.room(room_id).map_err(core)?;
                let timeline = self.timelines.get(room_id).ok_or("Timeline is not open")?;
                let old_items = timeline.items().await;
                let old_ids = old_items.iter().filter_map(|item| item.as_event()?.event_id().map(ToString::to_string)).collect::<Vec<_>>();
                let (cache, _owner) = room.event_cache().await.map_err(|_| "Could not inspect fixture cache")?;
                let memory = cache.events().await.map_err(|_| "Could not read fixture cache")?;
                let memory_ids = memory.iter().filter_map(|event| event.event_id().map(|id| id.to_string())).collect::<Vec<_>>();
                let expected = args["events"].as_array().ok_or("Missing fixture event IDs")?.iter()
                    .map(|id| matrix_sdk::ruma::EventId::parse(id.as_str().ok_or("Invalid fixture event ID")?).map_err(|_| "Invalid fixture event ID"))
                    .collect::<Result<Vec<_>, _>>()?;
                let mut stored = Vec::new();
                for id in &expected {
                    stored.push(cache.find_event(id).await.map_err(|_| "Could not inspect fixture storage")?.is_some());
                }
                let fresh = room.timeline_builder().with_focus(TimelineFocus::Live { hide_threaded_events: true })
                    .build().await.map_err(|_| "Could not build diagnostic timeline")?;
                let mut fresh_start = false;
                for _ in 0..4 {
                    fresh_start = fresh.paginate_backwards(50).await.map_err(|_| "Diagnostic backfill failed")?;
                    if fresh_start { break; }
                }
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                let fresh_items = fresh.items().await;
                let fresh_ids = fresh_items.iter().filter_map(|item| item.as_event()?.event_id().map(ToString::to_string)).collect::<Vec<_>>();
                Ok(json!({"old_ui_count":old_ids.len(),"memory_count":memory_ids.len(),"fresh_ui_count":fresh_ids.len(),"fresh_reached_start":fresh_start,
                    "expected":expected.iter().enumerate().map(|(index,id)| json!({"index":index,"old_ui":old_ids.iter().any(|v|v==id.as_str()),
                        "memory":memory_ids.iter().any(|v|v==id.as_str()),"stored":stored[index],"fresh_ui":fresh_ids.iter().any(|v|v==id.as_str())})).collect::<Vec<_>>()}))
            }
            "messages" => {
                let timeline = self
                    .timelines
                    .get(text(args, "room")?)
                    .ok_or("Timeline is not open")?;
                let mut messages = map_window_for_user(
                    timeline.items().await.iter().map(Arc::as_ref),
                    session.client.user_id(),
                );
                super::super::message_actions::attach_pending_changes(
                    timeline.room(),
                    &mut messages,
                )
                .await
                .map_err(core)?;
                super::super::message_history::attach_kept(&session.client, timeline.room(), &mut messages)
                    .await;
                Ok(json!(messages.iter().map(|message| json!({"id": message.id, "event": message.event_id,
                    "transaction": message.transaction_id, "body": message.body, "own": message.is_own,
                    "thread_root":message.thread_root_id,"replies":message.thread_reply_count,
                    "status": format!("{:?}", message.status), "kind": format!("{:?}", message.kind),
                    "attachment": message.attachment.as_ref().map(|a| json!({"name": a.name, "encrypted": a.encrypted,
                        "mime": a.mime, "size": a.size, "image": a.image, "transferred": a.transferred, "total": a.total})),
                    "edit_status": message.edit_status.as_ref().map(|status| format!("{status:?}")),
                    "redaction_status": message.redaction_status.as_ref().map(|status| format!("{status:?}")),
                    "edited": message.edited, "deleted_body": message.deleted_body,
                    "deleted_formatted_body": message.deleted_formatted_body,
                    "formatted": message.formatted_body,
                    "reactions": message.reactions.iter().map(|reaction| json!({
                        "key":reaction.key,"count":reaction.count,"selected":reaction.selected,
                        "pending":reaction.pending,"failed":reaction.failed
                    })).collect::<Vec<_>>(),
                    "changes": message.pending_changes.iter().map(|change| json!({"transaction":change.transaction_id,
                        "kind":change.kind,"failed":change.failed,"retry":change.can_retry})).collect::<Vec<_>>()
                })).collect::<Vec<_>>()))
            }
            "edit" => session
                .edit_message(
                    text(args, "room")?.to_owned(),
                    text(args, "row")?.to_owned(),
                    text(args, "body")?.to_owned(),
                )
                .await
                .map(|_| Value::Null)
                .map_err(core),
            "reply" => session
                .reply_message(
                    text(args, "room")?.to_owned(),
                    text(args, "row")?.to_owned(),
                    text(args, "body")?.to_owned(),
                )
                .await
                .map(|_| Value::Null)
                .map_err(core),
            "react" => session
                .toggle_reaction(
                    text(args, "room")?.to_owned(),
                    text(args, "row")?.to_owned(),
                    text(args, "key")?.to_owned(),
                )
                .await
                .map(|_| Value::Null)
                .map_err(core),
            "edit_history" => session
                .edit_history(text(args, "room")?.to_owned(), text(args, "event")?.to_owned())
                .await
                .map(|versions| {
                    json!(versions.iter().map(|version| json!({"body": version.body,
                        "formatted": version.formatted_body, "ts": version.timestamp_ms}))
                        .collect::<Vec<_>>())
                })
                .map_err(core),
            "profile_time_zone" => session
                .profile_time_zone(text(args, "user")?.to_owned())
                .await
                .map(|zone| json!(zone))
                .map_err(core),
            "set_profile_time_zone" => session
                .set_profile_time_zone(args["zone"].as_str().map(str::to_owned))
                .await
                .map(|_| Value::Null)
                .map_err(core),
            "keep_deleted" => session
                .set_keep_deleted_messages(args["keep"].as_bool().ok_or("Missing keep")?)
                .await
                .map(|_| Value::Null)
                .map_err(core),
            "redact" => session
                .redact_message(
                    text(args, "room")?.to_owned(),
                    text(args, "row")?.to_owned(),
                )
                .await
                .map(|_| Value::Null)
                .map_err(core),
            "cancel" => session
                .cancel_message(
                    text(args, "room")?.to_owned(),
                    text(args, "transaction")?.to_owned(),
                )
                .await
                .map(|_| Value::Null)
                .map_err(core),
            "seed" => {
                let room = session.room(text(args, "room")?).map_err(core)?;
                let count = args["count"].as_u64().unwrap_or(0).min(1000);
                let padding = "x".repeat(args["body_bytes"].as_u64().unwrap_or(0).min(8192) as usize);
                // Fixture-only direct SDK sends await delivery. Keep sends in
                // order across Megolm rotation, as the production queue does.
                for index in 0..count {
                    let body = if padding.is_empty() { format!("Navigation fixture {index}") }
                        else { format!("Navigation fixture {index} {padding}") };
                    let mut content = RoomMessageEventContent::text_plain(body);
                    if let Some(root) = args["root"].as_str() {
                        use matrix_sdk::ruma::events::{relation::Thread, room::message::Relation};
                        let root = matrix_sdk::ruma::EventId::parse(root).map_err(|_| "Invalid test thread")?;
                        content.relates_to = Some(Relation::Thread(Thread::plain(root.clone(), root)));
                    }
                    room.send(content)
                    .await
                    .map_err(|_| "Could not seed encrypted history")?;
                }
                Ok(json!(count))
            }
            "send" => {
                session
                    .send_text(
                        text(args, "room")?.to_owned(),
                        text(args, "body")?.to_owned(),
                    )
                    .await
                    .map_err(core)?;
                Ok(Value::Null)
            }
            "attachment" => {
                let bytes = args["bytes"]
                    .as_array()
                    .ok_or("Missing test payload")?
                    .iter()
                    .map(|v| {
                        v.as_u64()
                            .and_then(|n| u8::try_from(n).ok())
                            .ok_or("Invalid test payload")
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                session
                    .send_attachment(
                        text(args, "room")?.to_owned(),
                        text(args, "name")?.to_owned(),
                        text(args, "mime")?.to_owned(),
                        bytes,
                    )
                    .await
                    .map_err(core)?;
                Ok(Value::Null)
            }
            "attachment_generated_stream" => {
                let size = args["size"].as_u64().filter(|n| *n > 0 && *n <= 64 * 1024 * 1024)
                    .ok_or("Invalid generated fixture size")?;
                let transfer = session.begin_attachment_upload(
                    text(args, "room")?.to_owned(), text(args, "name")?.to_owned(),
                    "application/octet-stream".into(), size, None,
                ).await.map_err(core)?;
                let mut offset = 0;
                while offset < size {
                    let length = (size - offset).min(256 * 1024);
                    let bytes = (offset..offset+length).map(|index| (index % 251) as u8).collect();
                    transfer.write(offset, bytes).await.map_err(core)?;
                    offset += length;
                }
                transfer.enqueue(args["caption"].as_str().map(str::to_owned)).await.map_err(core)?;
                transfer.cancel().await;
                Ok(Value::Null)
            }
            "download_check_stream" => {
                let transfer = session.begin_attachment_download(
                    text(args, "room")?.to_owned(), text(args, "row")?.to_owned(), None,
                ).await.map_err(core)?;
                let expected = args["size"].as_u64().ok_or("Missing expected fixture size")?;
                let mut valid = transfer.size() == expected;
                let mut offset = 0;
                while offset < transfer.size() {
                    let bytes = transfer.read(offset, (transfer.size()-offset).min(256 * 1024) as u32)
                        .await.map_err(core)?;
                    if bytes.is_empty() { valid = false; break; }
                    valid &= bytes.iter().enumerate().all(|(index, byte)|
                        u64::from(*byte) == ((offset + index as u64) * 7 + 19) % 251);
                    offset += bytes.len() as u64;
                }
                transfer.cancel().await;
                Ok(json!({"size": offset, "matches": valid}))
            }
            "download" => session
                .download_attachment(
                    text(args, "room")?.to_owned(),
                    text(args, "row")?.to_owned(),
                )
                .await
                .map(|bytes| json!(bytes))
                .map_err(core),
            "failed_room_send" => {
                let failed = session.failed_room_send(text(args, "room")?.to_owned(), 0).await.map_err(core)?;
                Ok(json!(failed.map(|entry| json!({
                    "kind": entry.kind, "transaction": entry.transaction_id, "retry": entry.can_retry,
                    "review": entry.review_token, "waiting": entry.waiting_count
                }))))
            }
            "recover_send" => {
                let action = match text(args, "action")? {
                    "retry" => SendRecoveryAction::Retry,
                    "discard" => SendRecoveryAction::Discard,
                    "cancel_waiting" => SendRecoveryAction::CancelWaiting,
                    _ => return Err("Invalid recovery action".into()),
                };
                session.recover_room_send(
                    text(args, "room")?.to_owned(),
                    text(args, "transaction")?.to_owned(),
                    action,
                    text(args, "review")?.to_owned(),
                ).await.map(Value::Bool).map_err(core)
            }
            "queue" => {
                let room = session.room(text(args, "room")?).map_err(core)?;
                let (echoes, _) = room
                    .send_queue()
                    .subscribe()
                    .await
                    .map_err(|_| "Could not read queue")?;
                Ok(json!(
                    echoes
                        .iter()
                        .map(|echo| echo.transaction_id.as_str())
                        .collect::<Vec<_>>()
                ))
            }
            "retry" => {
                session
                    .retry_message(
                        text(args, "room")?.to_owned(),
                        text(args, "transaction")?.to_owned(),
                    )
                    .await
                    .map_err(core)?;
                Ok(Value::Null)
            }
            "read" => {
                session
                    .mark_room_read(
                        text(args, "room")?.to_owned(),
                        text(args, "event")?.to_owned(),
                    )
                    .await
                    .map_err(core)?;
                Ok(Value::Null)
            }
            _ => Err("Unknown local test operation".into()),
        }
    }

    async fn record(&self) -> Result<Value, String> {
        let record = self
            .session
            .as_ref()
            .ok_or("Not initialized")?
            .session_record()
            .await
            .map_err(core)?;
        Ok(
            json!({"device": record.device_id, "user": record.user_id, "session": record.session_json, "server": record.homeserver}),
        )
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "private pipe worker, launched only by tool/test_matrix.sh"]
async fn local_matrix_worker() {
    run_worker().await;
}

#[tokio::test(flavor = "current_thread")]
#[ignore = "private single-thread worker for deterministic initial-load cancellation"]
async fn local_matrix_single_thread_worker() {
    run_worker().await;
}

async fn run_worker() {
    assert_eq!(std::env::var("BLOAT_TEST_WORKER").as_deref(), Ok("1"));
    let mut worker = Worker::default();
    // Standard test-harness output is ignored by the controller; only tagged JSON
    // is IPC. Session records never go to a terminal or a log file.
    let (sender, mut receiver) = tokio::sync::mpsc::channel(4);
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            if sender.blocking_send(line).is_err() {
                break;
            }
        }
    });
    while let Some(line) = receiver.recv().await {
        let args: Value = serde_json::from_str(&line).expect("private test protocol");
        let result = worker.command(&args).await;
        let response = match result {
            Ok(value) => json!({"bloat_test": true, "result": value}),
            Err(error) => json!({"bloat_test": true, "error": error}),
        };
        println!("{response}");
        std::io::stdout().flush().unwrap();
        if args["op"] == "quit" {
            break;
        }
    }
}
