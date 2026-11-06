//! Optional server-side edit discovery; uncertainty keeps per-event resolution.
use std::{collections::HashSet, time::Duration};

use matrix_sdk::{
    Room,
    config::RequestConfig,
    ruma::{
        OwnedEventId, OwnedRoomId, RoomId,
        api::{
            FeatureFlag, IncomingResponse, Metadata, OutgoingRequest,
            client::message::get_message_events::v3::{Request, Response},
            error::{DeserializationError, IntoHttpError},
            path_builder::PathBuilder,
        },
    },
};

/// MSC3440 advertises `related_by_rel_types` with its stable feature flag:
/// https://github.com/matrix-org/matrix-spec-proposals/blob/main/proposals/3440-threading-via-relations.md
/// Missing bundles or cached relations alone cannot prove that an edit is absent.
pub(super) async fn unedited_events(
    room: &Room,
    from: Option<&str>,
    to: Option<&str>,
    original_ids: &HashSet<OwnedEventId>,
) -> HashSet<OwnedEventId> {
    // Three optional probe round trips plus a boundary lookup do not improve
    // eight or fewer candidates resolved with the gallery's two request slots.
    if original_ids.len() <= 8 {
        return HashSet::new();
    }
    // Cap the optimization's added delay before falling back to the existing
    // resolver. This is a request deadline, not cached edit knowledge.
    tokio::time::timeout(
        Duration::from_secs(2),
        discover_unedited(room, from, to, original_ids),
    )
    .await
    .ok()
    .flatten()
    .unwrap_or_default()
}

async fn discover_unedited(
    room: &Room,
    from: Option<&str>,
    to: Option<&str>,
    original_ids: &HashSet<OwnedEventId>,
) -> Option<HashSet<OwnedEventId>> {
    let supported = room.client().supported_versions_cached().await.ok()??;
    if !supported
        .features
        .contains(&FeatureFlag::from("org.matrix.msc3440.stable"))
        || from.is_some_and(|value| !valid_token(value))
        || to.is_some_and(|value| !valid_token(value))
    {
        return None;
    }
    let mut request = Request::backward(room.room_id().to_owned());
    request.from = from.map(str::to_owned);
    request.to = to.map(str::to_owned);
    request.limit = 100u32.into();
    request.filter.types = Some(vec!["m.room.message".into(), "m.room.encrypted".into()]);

    // Some servers exclude the event at `to`. Only events actually covered by
    // this mirror may skip revision resolution; an uncovered boundary retains it.
    // Use the caller's cursor: returned `start` tokens need not be reusable.
    let mirror = room
        .client()
        .send(request.clone())
        .with_request_config(RequestConfig::new().retry_limit(0))
        .await
        .ok()?;
    let mut unedited = response_ids(&mirror, room.room_id(), from)?;
    unedited.retain(|id| original_ids.contains(id));
    if unedited.is_empty() {
        return Some(unedited);
    }

    let mut cursors: HashSet<String> = from.into_iter().map(str::to_owned).collect();
    let mut seen_edited = HashSet::new();
    // A 100-row range needs at most one full result page plus an exhaustion
    // check. More pages, concurrent growth or unusual pagination use fallback.
    for _ in 0..2 {
        let expected_start = request.from.clone();
        let filtered = room
            .client()
            .send(EditedMessagesRequest(request.clone()))
            .with_request_config(RequestConfig::new().retry_limit(0))
            .await
            .ok()?
            .0;
        let edited = response_ids(&filtered, room.room_id(), expected_start.as_deref())?;
        if edited.iter().any(|id| !seen_edited.insert(id.clone())) {
            return None;
        }
        unedited.retain(|id| !edited.contains(id));
        if unedited.is_empty() {
            return Some(unedited);
        }
        match filtered.end {
            None => return Some(unedited),
            Some(end) if Some(end.as_str()) == to => return Some(unedited),
            Some(end) if end != filtered.start && cursors.insert(end.clone()) => {
                request.from = Some(end);
            }
            _ => return None,
        }
    }
    None
}

fn valid_token(value: &str) -> bool {
    !value.is_empty() && value.len() <= 4096
}

fn response_ids(
    response: &Response,
    room_id: &RoomId,
    from: Option<&str>,
) -> Option<HashSet<OwnedEventId>> {
    if response.chunk.len() > 100
        || !valid_token(&response.start)
        || from.is_some_and(|from| from != response.start)
        || response.end.as_deref().is_some_and(|end| !valid_token(end))
    {
        return None;
    }
    let mut ids = HashSet::new();
    for event in &response.chunk {
        if event
            .get_field::<OwnedRoomId>("room_id")
            .ok()?
            .is_some_and(|id| id.as_str() != room_id.as_str())
        {
            return None;
        }
        if !ids.insert(event.get_field::<OwnedEventId>("event_id").ok()??) {
            return None;
        }
    }
    Some(ids)
}

// Ruma's current RoomEventFilter does not expose this optional MSC3440 field.
// Delegate endpoint versions, response parsing, body and authentication to the
// normal request; amend only its filter query before SDK authentication is added.
#[derive(Clone)]
struct EditedMessagesRequest(Request);

impl std::fmt::Debug for EditedMessagesRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("EditedMessagesRequest")
    }
}

impl Metadata for EditedMessagesRequest {
    const METHOD: http::Method = Request::METHOD;
    const RATE_LIMITED: bool = Request::RATE_LIMITED;
    type Authentication = <Request as Metadata>::Authentication;
    type PathBuilder = <Request as Metadata>::PathBuilder;
    const PATH_BUILDER: Self::PathBuilder = Request::PATH_BUILDER;
}

impl OutgoingRequest for EditedMessagesRequest {
    type Body = <Request as OutgoingRequest>::Body;
    type EndpointError = <Request as OutgoingRequest>::EndpointError;
    type IncomingResponse = CheckedMessagesResponse;

    fn try_into_http_request_inner(
        self,
        base_url: &str,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<Self::Body>, IntoHttpError> {
        let mut filter = serde_json::to_value(&self.0.filter)?;
        filter["related_by_rel_types"] = serde_json::json!(["m.replace"]);
        let mut request = self
            .0
            .try_into_http_request_inner(base_url, path_builder_input)?;
        let mut query = url::form_urlencoded::Serializer::new(String::new());
        query.extend_pairs(
            url::form_urlencoded::parse(request.uri().query().unwrap_or_default().as_bytes())
                .filter(|(key, _)| key != "filter"),
        );
        query.append_pair("filter", &serde_json::to_string(&filter)?);
        let mut parts = request.uri().clone().into_parts();
        parts.path_and_query = Some(
            format!("{}?{}", request.uri().path(), query.finish())
                .parse()
                .map_err(|error| IntoHttpError::Http(http::Error::from(error)))?,
        );
        *request.uri_mut() = http::Uri::from_parts(parts)
            .map_err(|error| IntoHttpError::Http(http::Error::from(error)))?;
        Ok(request)
    }
}

struct CheckedMessagesResponse(Response);

impl IncomingResponse for CheckedMessagesResponse {
    type EndpointError = <Response as IncomingResponse>::EndpointError;

    fn try_from_http_response_inner(
        response: http::Response<&[u8]>,
    ) -> Result<Self, DeserializationError> {
        // Ruma defaults an absent `chunk` to empty. That must not become proof
        // that no edits exist. IncomingResponseExt retains SDK error handling
        // for non-success responses before this success-body parser runs.
        #[derive(serde::Deserialize)]
        struct RequiredChunk {
            #[serde(rename = "chunk")]
            _chunk: Vec<serde::de::IgnoredAny>,
        }
        serde_json::from_slice::<RequiredChunk>(response.body())?;
        Response::try_from_http_response_inner(response).map(Self)
    }
}
