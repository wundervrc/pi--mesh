use axum::Extension;
use axum::{
    Json, Router,
    extract::{
        Path, Query, State,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    routing::{delete, get, post},
};
use chrono::Utc;
use futures_util::{SinkExt, StreamExt};
use qrcode::QrCode;
use qrcode::render::unicode;
use serde::Deserialize;
use serde_json::json;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::sync::{broadcast, mpsc};
use tower_http::cors::{Any, CorsLayer};
use tracing::{info, warn};

use crate::config::LinkedPeerEntry;
use crate::hub::Hub;
use pi_mesh_proto::{
    ClientMessage, DaemonToTui, LinkPeerRequest, PairRequest, PairResponse, PairingPayload,
    ServerMessage, SessionSource, SessionStatus, SessionSummary, TuiToDaemon,
};

#[derive(Debug, Deserialize)]
struct TokenQuery {
    token: Option<String>,
}

/// Which listener accepted a request. Tailscale Serve proxies from 127.0.0.1, so
/// the peer address cannot tell a tailnet client from a local one; the listener
/// can, because Serve is only ever pointed at the `Tailnet` one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Listener {
    /// The loopback port local processes use (Pi extension, CLI). Never published.
    Local,
    /// The loopback port published through Tailscale Serve. Device tokens only.
    Tailnet,
}

/// Endpoints for paired devices and peers, shared by both listeners.
fn device_routes() -> Router<Arc<Hub>> {
    Router::new()
        .route("/api/health", get(health))
        .route("/api/pair", post(pair_device))
        .route("/api/pair-code", post(create_pair_code))
        .route("/api/peers", get(list_peers))
        .route("/api/peers/link", post(link_peer))
        .route("/api/peers/{machine_id}", delete(remove_peer))
        .route("/api/sessions", get(http_list_sessions))
        .route("/ws", get(client_ws_upgrade))
}

fn cors() -> CorsLayer {
    CorsLayer::new()
        .allow_origin(Any)
        .allow_methods(Any)
        .allow_headers(Any)
}

/// Router for the local loopback listener: device endpoints plus the local-only
/// ones (`/tui`, `/api/local/*`). The local agent token is accepted here.
pub fn build_router(hub: Arc<Hub>) -> Router {
    device_routes()
        .route("/api/local/pair-code", post(local_create_pair_code))
        .route(
            "/api/local/devices/{device_id}",
            delete(local_revoke_device),
        )
        .route("/tui", get(tui_ws_upgrade))
        .layer(Extension(Listener::Local))
        .layer(cors())
        .with_state(hub)
}

/// Router for the listener Tailscale Serve publishes. The local-only routes do not
/// exist here at all, and only paired device tokens authorize a request.
pub fn build_tailnet_router(hub: Arc<Hub>) -> Router {
    device_routes()
        .layer(Extension(Listener::Tailnet))
        .layer(cors())
        .with_state(hub)
}

async fn health(State(hub): State<Arc<Hub>>) -> impl IntoResponse {
    Json(hub.machine_info().await)
}

async fn pair_device(
    State(hub): State<Arc<Hub>>,
    Json(req): Json<PairRequest>,
) -> impl IntoResponse {
    match hub.complete_pairing(&req.code, req.device_name).await {
        Ok(resp) => (StatusCode::OK, Json(json!(resp))).into_response(),
        Err(e) => (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

/// Only callable by local processes that can read `~/.pi/agent/pi-mesh/agent-token` (0600).
async fn local_create_pair_code(
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
) -> impl IntoResponse {
    let token = extract_bearer(&headers);
    let expected = hub.config.read().await.local_agent_token.clone();
    if token.as_deref() != Some(expected.as_str()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "invalid local agent token" })),
        )
            .into_response();
    }
    let code = hub.create_pairing_code().await;
    let info = hub.machine_info().await;
    let port = hub.config.read().await.port;
    let url = info
        .tailscale_url
        .clone()
        .unwrap_or_else(|| format!("http://127.0.0.1:{port}"));
    let payload = PairingPayload {
        url: url.clone(),
        code: code.clone(),
        hostname: info.hostname.clone(),
    };
    let qr = serde_json::to_string(&payload)
        .ok()
        .and_then(|payload_json| render_pair_qr(&payload_json));
    let link = format!("pimesh://pair?url={url}&code={code}&host={}", info.hostname);
    (
        StatusCode::OK,
        Json(json!({
            "code": code,
            "hostname": info.hostname,
            "tailscaleUrl": info.tailscale_url,
            "port": port,
            "url": url,
            "qr": qr,
            "link": link,
        })),
    )
        .into_response()
}

/// Revoke a paired device in the running daemon. Local-token only, used by
/// `pi-mesh-daemon revoke` so the in-memory config (which the daemon authenticates
/// against and later saves) is the one that changes.
async fn local_revoke_device(
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
    Path(device_id): Path<String>,
) -> impl IntoResponse {
    let token = extract_bearer(&headers);
    let expected = hub.config.read().await.local_agent_token.clone();
    if token.as_deref() != Some(expected.as_str()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "invalid local agent token" })),
        )
            .into_response();
    }
    match hub.revoke_device(&device_id).await {
        Ok(true) => {
            info!("revoked device {device_id}");
            (StatusCode::OK, Json(json!({ "ok": true }))).into_response()
        }
        Ok(false) => (
            StatusCode::NOT_FOUND,
            Json(json!({ "error": "device not found" })),
        )
            .into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

/// Render a pairing payload as Unicode QR blocks. Dark modules become light glyphs so
/// the code stays scannable on dark terminals.
pub(crate) fn render_pair_qr(payload_json: &str) -> Option<String> {
    let qr = QrCode::new(payload_json.as_bytes()).ok()?;
    Some(
        qr.render::<unicode::Dense1x2>()
            .dark_color(unicode::Dense1x2::Light)
            .light_color(unicode::Dense1x2::Dark)
            .build(),
    )
}

/// Brokered by an already-paired client (e.g. the phone app) so it can hand the
/// short-lived code to another machine. Authorized by a paired device token or
/// the local agent token.
async fn create_pair_code(
    State(hub): State<Arc<Hub>>,
    Extension(listener): Extension<Listener>,
    headers: HeaderMap,
) -> impl IntoResponse {
    let token = extract_bearer(&headers);
    if !is_authorized_client(&hub, token.as_deref(), listener).await {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "unauthorized" })),
        )
            .into_response();
    }
    let code = hub.create_pairing_code().await;
    let info = hub.machine_info().await;
    (
        StatusCode::OK,
        Json(json!({
            "code": code,
            "hostname": info.hostname,
            "tailscaleUrl": info.tailscale_url,
            "machineId": info.machine_id,
        })),
    )
        .into_response()
}

async fn list_peers(
    State(hub): State<Arc<Hub>>,
    Extension(listener): Extension<Listener>,
    headers: HeaderMap,
) -> impl IntoResponse {
    let token = extract_bearer(&headers);
    if !is_authorized_client(&hub, token.as_deref(), listener).await {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "unauthorized" })),
        )
            .into_response();
    }
    let peers: Vec<_> = hub
        .config
        .read()
        .await
        .linked_peers
        .iter()
        .map(LinkedPeerEntry::public)
        .collect();
    (StatusCode::OK, Json(json!({ "peers": peers }))).into_response()
}

/// Pair with another daemon over HTTP: ask it for a token with our pairing code,
/// then persist that token alongside its machine info.
async fn link_peer(
    State(hub): State<Arc<Hub>>,
    Extension(listener): Extension<Listener>,
    headers: HeaderMap,
    Json(req): Json<LinkPeerRequest>,
) -> impl IntoResponse {
    let token = extract_bearer(&headers);
    if !is_authorized_client(&hub, token.as_deref(), listener).await {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "unauthorized" })),
        )
            .into_response();
    }

    let base = req.url.trim().trim_end_matches('/').to_string();
    let code = req.code.trim().to_string();
    if base.is_empty() || code.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": "url and code are required" })),
        )
            .into_response();
    }

    let info = hub.machine_info().await;
    let client = match reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(20))
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({ "error": e.to_string() })),
            )
                .into_response();
        }
    };

    let resp = match client
        .post(format!("{base}/api/pair"))
        .json(&json!({ "code": code, "deviceName": info.hostname }))
        .send()
        .await
    {
        Ok(r) => r,
        Err(e) => {
            return (
                StatusCode::BAD_GATEWAY,
                Json(json!({ "error": format!("could not reach {base}: {e}") })),
            )
                .into_response();
        }
    };

    if !resp.status().is_success() {
        let status = resp.status();
        let detail = resp.text().await.unwrap_or_default();
        return (
            StatusCode::BAD_GATEWAY,
            Json(json!({ "error": format!("peer rejected pairing ({status}): {detail}") })),
        )
            .into_response();
    }

    let pair: PairResponse = match resp.json().await {
        Ok(p) => p,
        Err(e) => {
            return (
                StatusCode::BAD_GATEWAY,
                Json(json!({ "error": format!("invalid pairing response: {e}") })),
            )
                .into_response();
        }
    };

    if pair.machine.machine_id == info.machine_id {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": "cannot link a daemon to itself" })),
        )
            .into_response();
    }

    let peer = LinkedPeerEntry {
        machine_id: pair.machine.machine_id,
        hostname: pair.machine.hostname,
        url: base,
        os: pair.machine.os,
        linked_at: Utc::now().to_rfc3339(),
        device_token: pair.device_token,
    };

    if let Err(e) = hub.config.write().await.add_linked_peer(peer.clone()) {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response();
    }

    (StatusCode::OK, Json(json!({ "peer": peer.public() }))).into_response()
}

async fn remove_peer(
    State(hub): State<Arc<Hub>>,
    Extension(listener): Extension<Listener>,
    headers: HeaderMap,
    Path(machine_id): Path<String>,
) -> impl IntoResponse {
    let token = extract_bearer(&headers);
    if !is_authorized_client(&hub, token.as_deref(), listener).await {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "unauthorized" })),
        )
            .into_response();
    }
    match hub.config.write().await.remove_linked_peer(&machine_id) {
        Ok(true) => (StatusCode::OK, Json(json!({ "ok": true }))).into_response(),
        Ok(false) => (
            StatusCode::NOT_FOUND,
            Json(json!({ "error": "peer not found" })),
        )
            .into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

async fn http_list_sessions(
    State(hub): State<Arc<Hub>>,
    Extension(listener): Extension<Listener>,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    let token = extract_bearer(&headers).or(q.token);
    if !is_authorized_client(&hub, token.as_deref(), listener).await {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "unauthorized" })),
        )
            .into_response();
    }
    let sessions = hub.list_all_sessions().await;
    (StatusCode::OK, Json(json!({ "sessions": sessions }))).into_response()
}

async fn client_ws_upgrade(
    ws: WebSocketUpgrade,
    State(hub): State<Arc<Hub>>,
    Extension(listener): Extension<Listener>,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    let token = extract_bearer(&headers).or(q.token);
    // One atomic lookup: authorization and device identity come from the same
    // config snapshot, so a device revoked between two reads can never be
    // upgraded as a local client that does not watch revocations.
    let Some(auth) = authorize_client(&hub, token.as_deref(), listener).await else {
        return (StatusCode::UNAUTHORIZED, "unauthorized").into_response();
    };
    // Remember which device owns this socket so a revoke can close it.
    let device_id = auth.device_id().map(str::to_string);
    ws.on_upgrade(move |socket| handle_client_ws(socket, hub, device_id))
}

async fn tui_ws_upgrade(
    ws: WebSocketUpgrade,
    State(hub): State<Arc<Hub>>,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    let token = extract_bearer(&headers).or(q.token);
    let expected = hub.config.read().await.local_agent_token.clone();
    if token.as_deref() != Some(expected.as_str()) {
        return (StatusCode::UNAUTHORIZED, "invalid local agent token").into_response();
    }
    ws.on_upgrade(move |socket| handle_tui_ws(socket, hub))
}

fn extract_bearer(headers: &HeaderMap) -> Option<String> {
    let raw = headers.get("authorization")?.to_str().ok()?;
    raw.strip_prefix("Bearer ").map(|s| s.trim().to_string())
}

/// Who a request authenticated as, resolved from a single config snapshot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClientAuth {
    /// A paired device token. Carries the device id so a socket can be closed on revoke.
    Device(String),
    /// The local agent token, accepted only on `Listener::Local`.
    Local,
}

impl ClientAuth {
    /// Id of the paired device behind the request, if it was one.
    pub fn device_id(&self) -> Option<&str> {
        match self {
            ClientAuth::Device(id) => Some(id),
            ClientAuth::Local => None,
        }
    }
}

/// Resolve who `token` is, taking the config lock exactly once.
///
/// A paired device token is accepted on either listener. The local agent token
/// (used by the CLI for `link` and `peers`) is accepted only on the local listener,
/// so a leaked local token is useless from the tailnet.
async fn authorize_client(
    hub: &Hub,
    token: Option<&str>,
    listener: Listener,
) -> Option<ClientAuth> {
    let t = token?;
    let cfg = hub.config.read().await;
    if let Some(device) = cfg.verify_device_token(t) {
        return Some(ClientAuth::Device(device.device_id.clone()));
    }
    if listener == Listener::Local && cfg.local_agent_token == t {
        return Some(ClientAuth::Local);
    }
    None
}

async fn is_authorized_client(hub: &Hub, token: Option<&str>, listener: Listener) -> bool {
    authorize_client(hub, token, listener).await.is_some()
}

async fn handle_client_ws(socket: WebSocket, hub: Arc<Hub>, device_id: Option<String>) {
    // Subscribe before anything else so a revoke racing the hello is not missed.
    let mut revoked_rx = hub.revoked_tx.subscribe();
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<ServerMessage>();

    // Send initial Hello with machine info and all sessions.
    let hello = ServerMessage::Hello {
        machine: hub.machine_info().await,
        sessions: hub.list_all_sessions().await,
    };
    let _ = out_tx.send(hello);

    // Subscribe to hub broadcast channel.
    let bcast_rx = hub.broadcast_tx.subscribe();
    let out_tx_bcast = out_tx.clone();
    let hub_bcast = Arc::clone(&hub);
    let bcast_task = tokio::spawn(forward_broadcasts(bcast_rx, out_tx_bcast, hub_bcast));

    // Forward outgoing messages to WebSocket.
    let send_task = tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            let Ok(text) = serde_json::to_string(&msg) else {
                continue;
            };
            if ws_tx.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
    });

    let mut watch_revokes = device_id.is_some();
    loop {
        let frame = tokio::select! {
            frame = ws_rx.next() => frame,
            revoked = revoked_rx.recv(), if watch_revokes => {
                match revoked {
                    Ok(id) if Some(&id) == device_id.as_ref() => {
                        info!("closing websocket of revoked device {id}");
                        break;
                    }
                    Ok(_) | Err(broadcast::error::RecvError::Lagged(_)) => {
                        // Missed revocations: re-check that this device still exists.
                        let still_paired = match device_id.as_deref() {
                            Some(id) => hub
                                .config
                                .read()
                                .await
                                .paired_devices
                                .iter()
                                .any(|d| d.device_id == id),
                            None => true,
                        };
                        if !still_paired {
                            break;
                        }
                        continue;
                    }
                    Err(broadcast::error::RecvError::Closed) => {
                        watch_revokes = false;
                        continue;
                    }
                }
            }
        };
        let Some(Ok(frame)) = frame else {
            break;
        };
        match frame {
            Message::Text(text) => {
                let Ok(cmd) = serde_json::from_str::<ClientMessage>(&text) else {
                    let _ = out_tx.send(ServerMessage::CommandResult {
                        request_id: None,
                        ok: false,
                        error: Some("invalid client message JSON".to_string()),
                        data: None,
                    });
                    continue;
                };
                handle_client_command(&hub, &out_tx, cmd).await;
            }
            Message::Close(_) => break,
            _ => {}
        }
    }

    bcast_task.abort();
    send_task.abort();
}

/// Copy hub broadcasts to one client. A slow client that falls behind the
/// broadcast buffer gets a fresh session list instead of being silently dropped;
/// only a closed channel (hub gone) or a closed client ends the loop.
async fn forward_broadcasts(
    mut bcast_rx: broadcast::Receiver<ServerMessage>,
    out_tx: mpsc::UnboundedSender<ServerMessage>,
    hub: Arc<Hub>,
) {
    loop {
        let msg = match bcast_rx.recv().await {
            Ok(msg) => msg,
            Err(broadcast::error::RecvError::Lagged(skipped)) => {
                warn!("websocket client lagged, skipped {skipped} events; resyncing sessions");
                ServerMessage::SessionsUpdated {
                    sessions: hub.list_all_sessions().await,
                }
            }
            Err(broadcast::error::RecvError::Closed) => break,
        };
        if out_tx.send(msg).is_err() {
            break;
        }
    }
}

async fn handle_client_command(
    hub: &Arc<Hub>,
    out_tx: &mpsc::UnboundedSender<ServerMessage>,
    cmd: ClientMessage,
) {
    match cmd {
        ClientMessage::Ping => {
            let _ = out_tx.send(ServerMessage::Pong);
        }
        ClientMessage::ListSessions => {
            let sessions = hub.list_all_sessions().await;
            let _ = out_tx.send(ServerMessage::SessionsUpdated { sessions });
        }
        ClientMessage::GetMessages { session_id } => match hub.get_messages(&session_id).await {
            Ok(messages) => {
                let _ = out_tx.send(ServerMessage::SessionMessages {
                    session_id,
                    messages,
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id: None,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::StartSession {
            request_id,
            cwd,
            session_file,
            name,
            model,
        } => match hub.start_rpc_session(cwd, session_file, name, model).await {
            Ok(summary) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: true,
                    error: None,
                    data: serde_json::to_value(summary).ok(),
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::StopSession {
            request_id,
            session_id,
        } => match hub.stop_session(&session_id).await {
            Ok(()) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: true,
                    error: None,
                    data: None,
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::SendPrompt {
            request_id,
            session_id,
            message,
            images,
            streaming_behavior,
        } => match hub
            .send_prompt(&session_id, message, images, streaming_behavior)
            .await
        {
            Ok(()) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: true,
                    error: None,
                    data: None,
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::Abort {
            request_id,
            session_id,
        } => match hub.abort_session(&session_id).await {
            Ok(()) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: true,
                    error: None,
                    data: None,
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::SetModel {
            request_id,
            session_id,
            provider,
            model_id,
        } => match hub.set_model(&session_id, provider, model_id).await {
            Ok(()) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: true,
                    error: None,
                    data: None,
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::SetThinkingLevel {
            request_id,
            session_id,
            level,
        } => match hub.set_thinking_level(&session_id, level).await {
            Ok(()) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: true,
                    error: None,
                    data: None,
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::RenameSession {
            request_id,
            session_id,
            name,
        } => match hub.rename_session(&session_id, name).await {
            Ok(()) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: true,
                    error: None,
                    data: None,
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::RespondUi {
            request_id,
            session_id,
            response,
        } => match hub.respond_ui(&session_id, response).await {
            Ok(()) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: true,
                    error: None,
                    data: None,
                });
            }
            Err(e) => {
                let _ = out_tx.send(ServerMessage::CommandResult {
                    request_id,
                    ok: false,
                    error: Some(e.to_string()),
                    data: None,
                });
            }
        },
        ClientMessage::ListDirs { request_id, path } => {
            let base = path
                .filter(|p| !p.trim().is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| dirs::home_dir().unwrap_or_else(|| PathBuf::from(".")));
            let base_str = base.to_string_lossy().to_string();
            let mut entries = Vec::new();
            if let Ok(rd) = std::fs::read_dir(&base) {
                for ent in rd.flatten() {
                    if let Ok(ft) = ent.file_type() {
                        if ft.is_dir() {
                            if let Some(name) = ent.file_name().to_str() {
                                if !name.starts_with('.') {
                                    entries.push(ent.path().to_string_lossy().to_string());
                                }
                            }
                        }
                    }
                }
            }
            entries.sort();
            let _ = out_tx.send(ServerMessage::DirsResult {
                request_id,
                path: base_str,
                entries,
            });
        }
    }
}

async fn handle_tui_ws(socket: WebSocket, hub: Arc<Hub>) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (daemon_tx, mut daemon_rx) = mpsc::unbounded_channel::<DaemonToTui>();

    let send_task = tokio::spawn(async move {
        while let Some(msg) = daemon_rx.recv().await {
            let Ok(text) = serde_json::to_string(&msg) else {
                continue;
            };
            if ws_tx.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
    });

    let mut registered_id: Option<String> = None;

    while let Some(Ok(frame)) = ws_rx.next().await {
        match frame {
            Message::Text(text) => {
                let Ok(msg) = serde_json::from_str::<TuiToDaemon>(&text) else {
                    warn!("invalid JSON from TUI bridge");
                    continue;
                };
                match msg {
                    TuiToDaemon::Register {
                        session_id,
                        session_file,
                        cwd,
                        name,
                        model,
                        thinking_level,
                        is_streaming,
                        message_count,
                        last_preview,
                    } => {
                        // The bridge sends Pi's current title; blank titles fall back to the folder.
                        let name = name.map(|n| n.trim().to_string()).filter(|n| !n.is_empty());
                        let summary = SessionSummary {
                            id: session_id.clone(),
                            session_file,
                            name,
                            cwd,
                            source: SessionSource::Tui,
                            status: if is_streaming {
                                SessionStatus::Working
                            } else {
                                SessionStatus::Idle
                            },
                            model,
                            thinking_level,
                            message_count,
                            last_preview,
                            first_user_prompt: None,
                            updated_at: Utc::now().to_rfc3339(),
                            pending_dialog: None,
                        };
                        registered_id = Some(session_id);
                        hub.register_tui(summary, daemon_tx.clone()).await;
                    }
                    TuiToDaemon::StateUpdate {
                        session_file,
                        name,
                        model,
                        thinking_level,
                        is_streaming,
                        message_count,
                        last_preview,
                        pending_dialog,
                    } => {
                        if let Some(ref sid) = registered_id {
                            hub.update_tui(sid, |s| {
                                if session_file.is_some() {
                                    s.session_file = session_file;
                                }
                                // Every state_update carries the full title, so a rename (or a
                                // clear) must always replace the stored one instead of going stale.
                                s.name =
                                    name.map(|n| n.trim().to_string()).filter(|n| !n.is_empty());
                                if model.is_some() {
                                    s.model = model;
                                }
                                if thinking_level.is_some() {
                                    s.thinking_level = thinking_level;
                                }
                                s.message_count = message_count;
                                if last_preview.is_some() {
                                    s.last_preview = last_preview;
                                }
                                s.pending_dialog = pending_dialog.clone();
                                s.status = if pending_dialog.is_some() {
                                    SessionStatus::NeedsInput
                                } else if is_streaming {
                                    SessionStatus::Working
                                } else {
                                    SessionStatus::Idle
                                };
                            })
                            .await;
                        }
                    }
                    TuiToDaemon::Event { event } => {
                        if let Some(ref sid) = registered_id {
                            hub.forward_tui_event(sid.clone(), event).await;
                        }
                    }
                    TuiToDaemon::Messages {
                        request_id,
                        messages,
                    } => {
                        if let Some(ref sid) = registered_id {
                            hub.deliver_tui_messages(sid, &request_id, messages).await;
                        }
                    }
                    TuiToDaemon::CommandResult { .. } => {}
                }
            }
            Message::Close(_) => break,
            _ => {}
        }
    }

    if let Some(sid) = registered_id {
        info!("TUI bridge disconnected for {sid}");
        hub.unregister_tui(&sid).await;
    }
    send_task.abort();
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hub::tests::{scratch_dir, test_hub};

    #[tokio::test]
    async fn lagged_client_is_resynced_not_dropped() {
        let dir = scratch_dir("lagged");
        let hub = test_hub(&dir, None);
        let (btx, brx) = broadcast::channel::<ServerMessage>(2);
        // Overflow the receiver before it reads anything.
        for _ in 0..5 {
            btx.send(ServerMessage::Pong).unwrap();
        }
        let (out_tx, mut out_rx) = mpsc::unbounded_channel();
        let task = tokio::spawn(forward_broadcasts(brx, out_tx, Arc::clone(&hub)));

        let timeout = std::time::Duration::from_secs(5);
        let first = tokio::time::timeout(timeout, out_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(first, ServerMessage::SessionsUpdated { .. }));

        // Still forwarding after the lag.
        btx.send(ServerMessage::Pong).unwrap();
        let mut saw_more = false;
        while let Ok(Some(msg)) = tokio::time::timeout(timeout, out_rx.recv()).await {
            if matches!(msg, ServerMessage::Pong) {
                saw_more = true;
                break;
            }
        }
        assert!(saw_more);

        // Closing the channel ends the task.
        drop(btx);
        tokio::time::timeout(timeout, task).await.unwrap().unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn authorize_client_resolves_identity_in_one_lookup() {
        let dir = scratch_dir("authorize");
        let hub = test_hub(&dir, None);
        let (device, device_token) = hub.config.write().await.add_device("phone".into()).unwrap();

        // A paired device token is a device on either listener, with its id.
        assert_eq!(
            authorize_client(&hub, Some(&device_token), Listener::Local).await,
            Some(ClientAuth::Device(device.device_id.clone()))
        );
        assert_eq!(
            authorize_client(&hub, Some(&device_token), Listener::Tailnet).await,
            Some(ClientAuth::Device(device.device_id.clone()))
        );
        // The local token is local-only.
        assert_eq!(
            authorize_client(&hub, Some("local-token"), Listener::Local).await,
            Some(ClientAuth::Local)
        );
        assert_eq!(
            authorize_client(&hub, Some("local-token"), Listener::Tailnet).await,
            None
        );
        // Unknown and missing tokens are rejected.
        assert_eq!(
            authorize_client(&hub, Some("wrong"), Listener::Local).await,
            None
        );
        assert_eq!(authorize_client(&hub, None, Listener::Local).await, None);
        // A revoked device token is rejected on both listeners.
        assert!(hub.revoke_device(&device.device_id).await.unwrap());
        assert_eq!(
            authorize_client(&hub, Some(&device_token), Listener::Local).await,
            None
        );
        assert_eq!(
            authorize_client(&hub, Some(&device_token), Listener::Tailnet).await,
            None
        );

        let _ = std::fs::remove_dir_all(dir);
    }

    /// Serve `router` on an ephemeral loopback port and return its base URL.
    async fn spawn(router: Router) -> String {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, router).await;
        });
        format!("http://{addr}")
    }

    #[tokio::test]
    async fn tailnet_listener_has_no_local_routes_and_rejects_local_token() {
        let dir = scratch_dir("listeners");
        let hub = test_hub(&dir, None);
        let (_, device_token) = hub.config.write().await.add_device("phone".into()).unwrap();
        let local = spawn(build_router(Arc::clone(&hub))).await;
        let tailnet = spawn(build_tailnet_router(Arc::clone(&hub))).await;
        let http = reqwest::Client::new();
        let local_token = "local-token";

        // Local-only endpoints do not exist on the tailnet listener, even with the right token.
        let r = http
            .post(format!("{tailnet}/api/local/pair-code"))
            .bearer_auth(local_token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::NOT_FOUND);
        let r = http
            .delete(format!("{tailnet}/api/local/devices/anything"))
            .bearer_auth(local_token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::NOT_FOUND);
        let r = http
            .get(format!("{tailnet}/tui?token={local_token}"))
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::NOT_FOUND);

        // Device endpoints on the tailnet listener take device tokens only.
        let r = http
            .get(format!("{tailnet}/api/sessions"))
            .bearer_auth(local_token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::UNAUTHORIZED);
        let r = http
            .post(format!("{tailnet}/api/pair-code"))
            .bearer_auth(local_token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::UNAUTHORIZED);
        let r = http
            .get(format!("{tailnet}/api/sessions"))
            .bearer_auth(&device_token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::OK);
        let r = http
            .get(format!("{tailnet}/api/health"))
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::OK);

        // The local listener keeps serving the CLI and the Pi extension.
        let r = http
            .get(format!("{local}/api/peers"))
            .bearer_auth(local_token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::OK);
        let r = http
            .post(format!("{local}/api/local/pair-code"))
            .bearer_auth(local_token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::OK);
        let r = http
            .get(format!("{local}/api/sessions"))
            .bearer_auth(&device_token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::OK);
        let r = http
            .get(format!("{local}/api/sessions"))
            .bearer_auth("wrong")
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::UNAUTHORIZED);

        let _ = std::fs::remove_dir_all(dir);
    }
}
