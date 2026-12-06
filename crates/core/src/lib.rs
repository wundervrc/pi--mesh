use anyhow::{Context, Result};
use futures_util::{SinkExt, StreamExt};
use pi_mesh_proto::{
    ClientMessage, ExtensionUiResponse, ImageAttachment, MachineInfo, PairRequest, PairResponse,
    ServerMessage, SessionSummary,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::Arc;
use tokio::sync::{broadcast, mpsc, RwLock};
use tokio_tungstenite::tungstenite::Message as WsMessage;
use tracing::{info, warn};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedMachine {
    pub machine_id: String,
    pub hostname: String,
    pub url: String,
    pub device_token: String,
    pub os: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum MeshUpdate {
    MachineConnected {
        machine: MachineInfo,
    },
    MachineDisconnected {
        machine_id: String,
        reason: String,
    },
    SessionsUpdated {
        machine_id: String,
        sessions: Vec<SessionSummary>,
    },
    SessionMessages {
        machine_id: String,
        session_id: String,
        messages: Vec<Value>,
    },
    SessionEvent {
        machine_id: String,
        session_id: String,
        event: Value,
    },
    CommandResult {
        machine_id: String,
        request_id: Option<String>,
        ok: bool,
        error: Option<String>,
        data: Option<Value>,
    },
    DirsResult {
        machine_id: String,
        request_id: Option<String>,
        path: String,
        entries: Vec<String>,
    },
}

struct MachineConnection {
    tx: mpsc::UnboundedSender<ClientMessage>,
    abort_handle: tokio::task::AbortHandle,
}

/// Multi-machine Rust client engine shared by Flutter (via FFI/bridge) and CLI tools.
pub struct MeshClient {
    conns: RwLock<HashMap<String, MachineConnection>>,
    updates_tx: broadcast::Sender<MeshUpdate>,
}

impl MeshClient {
    pub fn new() -> Arc<Self> {
        let (updates_tx, _) = broadcast::channel(2048);
        Arc::new(Self {
            conns: RwLock::new(HashMap::new()),
            updates_tx,
        })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<MeshUpdate> {
        self.updates_tx.subscribe()
    }

    pub async fn pair_machine(
        url: &str,
        code: &str,
        device_name: &str,
    ) -> Result<SavedMachine> {
        let base = url.trim_end_matches('/');
        let client = reqwest::Client::new();
        let resp = client
            .post(format!("{base}/api/pair"))
            .json(&PairRequest {
                code: code.to_string(),
                device_name: device_name.to_string(),
            })
            .send()
            .await
            .with_context(|| format!("failed contacting {base}/api/pair"))?;
        if !resp.status().is_success() {
            let body = resp.text().await.unwrap_or_default();
            anyhow::bail!("pairing failed: {body}");
        }
        let paired: PairResponse = resp.json().await?;
        Ok(SavedMachine {
            machine_id: paired.machine.machine_id,
            hostname: paired.machine.hostname,
            url: base.to_string(),
            device_token: paired.device_token,
            os: paired.machine.os,
        })
    }

    pub async fn connect_machine(self: &Arc<Self>, machine: SavedMachine) {
        self.disconnect_machine(&machine.machine_id).await;

        let (tx, mut rx) = mpsc::unbounded_channel::<ClientMessage>();
        let updates_tx = self.updates_tx.clone();
        let m = machine.clone();

        let join = tokio::spawn(async move {
            let ws_url = to_ws_url(&m.url, &m.device_token);
            loop {
                info!("connecting to {} ({})", m.hostname, m.url);
                match tokio_tungstenite::connect_async(&ws_url).await {
                    Ok((ws_stream, _)) => {
                        let (mut ws_tx, mut ws_rx) = ws_stream.split();
                        loop {
                            tokio::select! {
                                Some(cmd) = rx.recv() => {
                                    if let Ok(json) = serde_json::to_string(&cmd) {
                                        if ws_tx.send(WsMessage::Text(json.into())).await.is_err() {
                                            break;
                                        }
                                    }
                                }
                                frame = ws_rx.next() => {
                                    match frame {
                                        Some(Ok(WsMessage::Text(text))) => {
                                            if let Ok(srv) = serde_json::from_str::<ServerMessage>(&text) {
                                                forward_server_msg(&m.machine_id, srv, &updates_tx);
                                            }
                                        }
                                        Some(Ok(WsMessage::Close(_))) | None => break,
                                        Some(Err(e)) => {
                                            warn!("ws error on {}: {e}", m.hostname);
                                            break;
                                        }
                                        _ => {}
                                    }
                                }
                            }
                        }
                        let _ = updates_tx.send(MeshUpdate::MachineDisconnected {
                            machine_id: m.machine_id.clone(),
                            reason: "connection closed".to_string(),
                        });
                    }
                    Err(e) => {
                        let _ = updates_tx.send(MeshUpdate::MachineDisconnected {
                            machine_id: m.machine_id.clone(),
                            reason: e.to_string(),
                        });
                    }
                }
                tokio::time::sleep(std::time::Duration::from_secs(3)).await;
            }
        });

        self.conns.write().await.insert(
            machine.machine_id,
            MachineConnection {
                tx,
                abort_handle: join.abort_handle(),
            },
        );
    }

    pub async fn disconnect_machine(&self, machine_id: &str) {
        if let Some(conn) = self.conns.write().await.remove(machine_id) {
            conn.abort_handle.abort();
        }
    }

    pub async fn send(&self, machine_id: &str, msg: ClientMessage) -> Result<()> {
        let map = self.conns.read().await;
        let conn = map
            .get(machine_id)
            .with_context(|| format!("machine `{machine_id}` not connected"))?;
        conn.tx
            .send(msg)
            .map_err(|_| anyhow::anyhow!("machine channel closed"))?;
        Ok(())
    }

    pub async fn send_prompt(
        &self,
        machine_id: &str,
        session_id: String,
        message: String,
        images: Vec<ImageAttachment>,
        streaming_behavior: Option<String>,
    ) -> Result<()> {
        self.send(
            machine_id,
            ClientMessage::SendPrompt {
                request_id: None,
                session_id,
                message,
                images,
                streaming_behavior,
            },
        )
        .await
    }

    pub async fn respond_ui(
        &self,
        machine_id: &str,
        session_id: String,
        response: ExtensionUiResponse,
    ) -> Result<()> {
        self.send(
            machine_id,
            ClientMessage::RespondUi {
                request_id: None,
                session_id,
                response,
            },
        )
        .await
    }
}

fn to_ws_url(base_http: &str, token: &str) -> String {
    let base = base_http.trim_end_matches('/');
    let ws_base = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        format!("wss://{base}")
    };
    format!("{ws_base}/ws?token={token}")
}

fn forward_server_msg(
    machine_id: &str,
    msg: ServerMessage,
    tx: &broadcast::Sender<MeshUpdate>,
) {
    match msg {
        ServerMessage::Pong => {}
        ServerMessage::Hello { machine, sessions } => {
            let _ = tx.send(MeshUpdate::MachineConnected { machine });
            let _ = tx.send(MeshUpdate::SessionsUpdated {
                machine_id: machine_id.to_string(),
                sessions,
            });
        }
        ServerMessage::SessionsUpdated { sessions } => {
            let _ = tx.send(MeshUpdate::SessionsUpdated {
                machine_id: machine_id.to_string(),
                sessions,
            });
        }
        ServerMessage::SessionMessages {
            session_id,
            messages,
        } => {
            let _ = tx.send(MeshUpdate::SessionMessages {
                machine_id: machine_id.to_string(),
                session_id,
                messages,
            });
        }
        ServerMessage::SessionEvent { session_id, event } => {
            let _ = tx.send(MeshUpdate::SessionEvent {
                machine_id: machine_id.to_string(),
                session_id,
                event,
            });
        }
        ServerMessage::CommandResult {
            request_id,
            ok,
            error,
            data,
        } => {
            let _ = tx.send(MeshUpdate::CommandResult {
                machine_id: machine_id.to_string(),
                request_id,
                ok,
                error,
                data,
            });
        }
        ServerMessage::DirsResult {
            request_id,
            path,
            entries,
        } => {
            let _ = tx.send(MeshUpdate::DirsResult {
                machine_id: machine_id.to_string(),
                request_id,
                path,
                entries,
            });
        }
    }
}
