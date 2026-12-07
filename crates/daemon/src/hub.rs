use anyhow::Result;
use chrono::{Duration, Utc};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::sync::{RwLock, broadcast, mpsc, oneshot};
use tracing::{info, warn};
use uuid::Uuid;

use crate::config::{DaemonConfig, PendingPairing, random_hex, sessions_dir};
use crate::rpc::{RpcEvent, RpcSessionHandle};
use crate::sessions::{append_saved_session_name, read_saved_messages, scan_saved_sessions};
use pi_mesh_proto::{
    DaemonToTui, ExtensionUiResponse, ImageAttachment, MachineInfo, PROTOCOL_VERSION, PairResponse,
    ServerMessage, SessionSource, SessionStatus, SessionSummary,
};

pub struct TuiSessionHandle {
    pub summary: SessionSummary,
    pub tx: mpsc::UnboundedSender<DaemonToTui>,
    pub pending_messages: Arc<RwLock<HashMap<String, oneshot::Sender<Vec<Value>>>>>,
}

pub struct Hub {
    pub config: RwLock<DaemonConfig>,
    pub tailscale_url: RwLock<Option<String>>,
    pub pi_version: Option<String>,
    pub pending_pairings: RwLock<Vec<PendingPairing>>,
    rpc_sessions: RwLock<HashMap<String, (Arc<RpcSessionHandle>, SessionSummary)>>,
    tui_sessions: RwLock<HashMap<String, TuiSessionHandle>>,
    rpc_event_tx: mpsc::UnboundedSender<RpcEvent>,
    pub broadcast_tx: broadcast::Sender<ServerMessage>,
}

impl Hub {
    pub fn new(config: DaemonConfig, tailscale_url: Option<String>) -> Arc<Self> {
        let (rpc_event_tx, mut rpc_event_rx) = mpsc::unbounded_channel::<RpcEvent>();
        let (broadcast_tx, _) = broadcast::channel::<ServerMessage>(1024);

        let pi_version = detect_pi_version(config.pi_binary.as_deref());

        let hub = Arc::new(Self {
            config: RwLock::new(config),
            tailscale_url: RwLock::new(tailscale_url),
            pi_version,
            pending_pairings: RwLock::new(Vec::new()),
            rpc_sessions: RwLock::new(HashMap::new()),
            tui_sessions: RwLock::new(HashMap::new()),
            rpc_event_tx,
            broadcast_tx,
        });

        let hub_bg = Arc::clone(&hub);
        tokio::spawn(async move {
            while let Some(ev) = rpc_event_rx.recv().await {
                match ev {
                    RpcEvent::StateChanged(summary) => {
                        {
                            let mut map = hub_bg.rpc_sessions.write().await;
                            if let Some(entry) = map.get_mut(&summary.id) {
                                entry.1 = summary;
                            }
                        }
                        hub_bg.broadcast_sessions().await;
                    }
                    RpcEvent::PiEvent { session_id, event } => {
                        let _ = hub_bg
                            .broadcast_tx
                            .send(ServerMessage::SessionEvent { session_id, event });
                    }
                    RpcEvent::Exited { session_id, .. } => {
                        info!("rpc session {session_id} exited");
                        hub_bg.rpc_sessions.write().await.remove(&session_id);
                        hub_bg.broadcast_sessions().await;
                    }
                }
            }
        });

        // Idle RPC auto-sleep: once a minute, stop RPC sessions that have been Idle
        // longer than `rpc_idle_timeout_minutes` so they move into `Saved Sessions`.
        let hub_idle = Arc::clone(&hub);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(std::time::Duration::from_secs(60)).await;
                let timeout_minutes = hub_idle.config.read().await.rpc_idle_timeout_minutes;
                if timeout_minutes == 0 {
                    continue;
                }
                let cutoff = Utc::now() - Duration::minutes(timeout_minutes as i64);
                let stale: Vec<String> = {
                    let map = hub_idle.rpc_sessions.read().await;
                    map.values()
                        .filter(|(_, s)| is_stale_idle(s, cutoff))
                        .map(|(_, s)| s.id.clone())
                        .collect()
                };
                for id in stale {
                    // Re-check right before stopping: a prompt may have woken the session.
                    let summary = hub_idle
                        .rpc_sessions
                        .read()
                        .await
                        .get(&id)
                        .map(|(_, s)| s.clone());
                    if !summary.is_some_and(|s| is_stale_idle(&s, cutoff)) {
                        continue;
                    }
                    if let Some((handle, _)) = hub_idle.rpc_sessions.write().await.remove(&id) {
                        info!("auto-sleeping idle rpc session {id} after {timeout_minutes} min");
                        handle.stop().await;
                        hub_idle.broadcast_sessions().await;
                    }
                }
            }
        });

        hub
    }

    pub async fn machine_info(&self) -> MachineInfo {
        let cfg = self.config.read().await;
        let ts = self.tailscale_url.read().await.clone();
        MachineInfo {
            machine_id: cfg.machine_id.clone(),
            hostname: cfg.hostname.clone(),
            os: std::env::consts::OS.to_string(),
            daemon_version: env!("CARGO_PKG_VERSION").to_string(),
            pi_version: self.pi_version.clone(),
            tailscale_url: ts,
            protocol_version: PROTOCOL_VERSION,
        }
    }

    pub async fn create_pairing_code(&self) -> String {
        let code = random_hex(12);
        let expires_at = Utc::now() + Duration::minutes(10);
        let mut list = self.pending_pairings.write().await;
        list.retain(|p| p.expires_at > Utc::now());
        list.push(PendingPairing {
            code: code.clone(),
            expires_at,
        });
        code
    }

    pub async fn complete_pairing(&self, code: &str, device_name: String) -> Result<PairResponse> {
        let now = Utc::now();
        {
            let mut list = self.pending_pairings.write().await;
            list.retain(|p| p.expires_at > now);
            let pos = list.iter().position(|p| p.code == code);
            match pos {
                Some(idx) => {
                    list.remove(idx);
                }
                None => anyhow::bail!("invalid or expired pairing code"),
            }
        }
        let (device, raw_token) = {
            let mut cfg = self.config.write().await;
            cfg.add_device(device_name)?
        };
        Ok(PairResponse {
            device_id: device.device_id,
            device_token: raw_token,
            machine: self.machine_info().await,
        })
    }

    pub async fn list_all_sessions(&self) -> Vec<SessionSummary> {
        let mut live: Vec<SessionSummary> = Vec::new();
        let mut seen_ids: HashSet<String> = HashSet::new();
        let mut seen_files: HashSet<String> = HashSet::new();

        // 1. Live TUI sessions (interactive terminal Pi)
        for handle in self.tui_sessions.read().await.values() {
            seen_ids.insert(handle.summary.id.clone());
            if let Some(ref f) = handle.summary.session_file {
                seen_files.insert(f.clone());
            }
            live.push(handle.summary.clone());
        }

        // 2. Live RPC sessions (managed by daemon)
        for (_, summary) in self.rpc_sessions.read().await.values() {
            if seen_ids.contains(&summary.id) {
                continue;
            }
            seen_ids.insert(summary.id.clone());
            if let Some(ref f) = summary.session_file {
                seen_files.insert(f.clone());
            }
            live.push(summary.clone());
        }

        // 3. Saved on-disk sessions (resumable even when Pi isn't running)
        let saved = tokio::task::spawn_blocking(|| scan_saved_sessions(&sessions_dir(), 80))
            .await
            .unwrap_or_default();

        for s in saved {
            if seen_ids.contains(&s.id) {
                continue;
            }
            if let Some(ref f) = s.session_file {
                if seen_files.contains(f) {
                    continue;
                }
            }
            live.push(s);
        }

        // Sort: NeedsInput -> Working -> Idle/TUI/RPC -> Saved (most recent first)
        live.sort_by(|a, b| {
            let rank = |s: &SessionSummary| match (s.source, s.status) {
                (_, SessionStatus::NeedsInput) => 0,
                (_, SessionStatus::Working) | (_, SessionStatus::Compacting) => 1,
                (SessionSource::Tui, _) => 2,
                (SessionSource::Rpc, _) => 3,
                (SessionSource::Saved, _) => 4,
            };
            rank(a)
                .cmp(&rank(b))
                .then_with(|| b.updated_at.cmp(&a.updated_at))
        });

        live
    }

    pub async fn broadcast_sessions(&self) {
        let sessions = self.list_all_sessions().await;
        let _ = self
            .broadcast_tx
            .send(ServerMessage::SessionsUpdated { sessions });
    }

    pub async fn start_rpc_session(
        &self,
        cwd: String,
        session_file: Option<String>,
        name: Option<String>,
        model: Option<String>,
    ) -> Result<SessionSummary> {
        // If this session_file is already running, just return it.
        if let Some(ref sf) = session_file {
            for (_, s) in self.rpc_sessions.read().await.values() {
                if s.session_file.as_deref() == Some(sf.as_str()) {
                    return Ok(s.clone());
                }
            }
            for t in self.tui_sessions.read().await.values() {
                if t.summary.session_file.as_deref() == Some(sf.as_str()) {
                    return Ok(t.summary.clone());
                }
            }
        }

        let resolved_cwd = if cwd.trim().is_empty() || !Path::new(&cwd).exists() {
            dirs::home_dir()
                .unwrap_or_else(|| PathBuf::from("."))
                .to_string_lossy()
                .to_string()
        } else {
            cwd
        };

        let pi_bin = self.config.read().await.pi_binary.clone();
        let (handle, summary) = RpcSessionHandle::spawn(
            pi_bin.as_deref(),
            resolved_cwd,
            session_file,
            name,
            model,
            self.rpc_event_tx.clone(),
        )
        .await?;

        self.rpc_sessions
            .write()
            .await
            .insert(summary.id.clone(), (handle, summary.clone()));
        self.broadcast_sessions().await;
        Ok(summary)
    }

    pub async fn stop_session(&self, session_id: &str) -> Result<()> {
        let removed = self.rpc_sessions.write().await.remove(session_id);
        if let Some((handle, _)) = removed {
            handle.stop().await;
            self.broadcast_sessions().await;
            return Ok(());
        }
        // A bridged TUI session can only be stopped by asking Pi to quit gracefully;
        // it then reappears from disk as a `Saved` session.
        let asked = if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            tui.tx
                .send(DaemonToTui::Shutdown { request_id: None })
                .is_ok()
        } else {
            false
        };
        if asked {
            return Ok(());
        }
        anyhow::bail!("session `{session_id}` is not an active session")
    }

    pub async fn get_messages(&self, session_id: &str) -> Result<Vec<Value>> {
        // 1. Live RPC session
        if let Some((handle, _)) = self.rpc_sessions.read().await.get(session_id).cloned() {
            return handle.get_messages().await;
        }
        // 2. Live TUI session
        if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            let req_id = Uuid::new_v4().to_string();
            let (tx, rx) = oneshot::channel();
            tui.pending_messages
                .write()
                .await
                .insert(req_id.clone(), tx);
            let _ = tui.tx.send(DaemonToTui::GetMessages { request_id: req_id });
            if let Ok(Ok(msgs)) = tokio::time::timeout(std::time::Duration::from_secs(5), rx).await
            {
                return Ok(msgs);
            }
            // Fallback to reading session file on disk if TUI didn't reply in time.
            if let Some(ref sf) = tui.summary.session_file {
                return read_saved_messages(Path::new(sf));
            }
        }
        // 3. Saved session on disk
        let all = self.list_all_sessions().await;
        if let Some(s) = all.into_iter().find(|s| s.id == session_id) {
            if let Some(sf) = s.session_file {
                return tokio::task::spawn_blocking(move || read_saved_messages(Path::new(&sf)))
                    .await?;
            }
        }
        Ok(Vec::new())
    }

    pub async fn send_prompt(
        &self,
        session_id: &str,
        message: String,
        images: Vec<ImageAttachment>,
        streaming_behavior: Option<String>,
    ) -> Result<()> {
        // 1. Live RPC
        if let Some((handle, _)) = self.rpc_sessions.read().await.get(session_id).cloned() {
            let _ = handle.prompt(message, images, streaming_behavior).await?;
            return Ok(());
        }
        // 2. Live TUI
        if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            tui.tx
                .send(DaemonToTui::Prompt {
                    request_id: None,
                    message,
                    images,
                    streaming_behavior,
                })
                .map_err(|_| anyhow::anyhow!("TUI session disconnected"))?;
            return Ok(());
        }
        // 3. Saved session on disk -> auto-resume via RPC and send prompt!
        let all = self.list_all_sessions().await;
        if let Some(saved) = all.into_iter().find(|s| s.id == session_id) {
            let resumed = self
                .start_rpc_session(saved.cwd, saved.session_file, saved.name, None)
                .await?;
            if let Some((handle, _)) = self.rpc_sessions.read().await.get(&resumed.id).cloned() {
                let _ = handle.prompt(message, images, streaming_behavior).await?;
                return Ok(());
            }
        }
        anyhow::bail!("session `{session_id}` not found")
    }

    pub async fn abort_session(&self, session_id: &str) -> Result<()> {
        if let Some((handle, _)) = self.rpc_sessions.read().await.get(session_id).cloned() {
            return handle.abort().await;
        }
        if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            tui.tx
                .send(DaemonToTui::Abort { request_id: None })
                .map_err(|_| anyhow::anyhow!("TUI session disconnected"))?;
            return Ok(());
        }
        anyhow::bail!("session `{session_id}` is not active")
    }

    pub async fn set_model(
        &self,
        session_id: &str,
        provider: String,
        model_id: String,
    ) -> Result<()> {
        if let Some((handle, _)) = self.rpc_sessions.read().await.get(session_id).cloned() {
            return handle.set_model(provider, model_id).await;
        }
        if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            tui.tx
                .send(DaemonToTui::SetModel {
                    request_id: None,
                    provider,
                    model_id,
                })
                .map_err(|_| anyhow::anyhow!("TUI session disconnected"))?;
            return Ok(());
        }
        anyhow::bail!("session `{session_id}` is not active")
    }

    pub async fn set_thinking_level(&self, session_id: &str, level: String) -> Result<()> {
        if let Some((handle, _)) = self.rpc_sessions.read().await.get(session_id).cloned() {
            return handle.set_thinking_level(level).await;
        }
        if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            tui.tx
                .send(DaemonToTui::SetThinkingLevel {
                    request_id: None,
                    level,
                })
                .map_err(|_| anyhow::anyhow!("TUI session disconnected"))?;
            return Ok(());
        }
        anyhow::bail!("session `{session_id}` is not active")
    }

    pub async fn rename_session(&self, session_id: &str, name: String) -> Result<()> {
        let name = name.trim().to_string();
        if name.is_empty() {
            anyhow::bail!("session name cannot be empty");
        }
        if let Some((handle, _)) = self.rpc_sessions.read().await.get(session_id).cloned() {
            handle.set_session_name(name.clone()).await?;
            if let Some(entry) = self.rpc_sessions.write().await.get_mut(session_id) {
                entry.1.name = Some(name);
            }
            self.broadcast_sessions().await;
            return Ok(());
        }
        if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            tui.tx
                .send(DaemonToTui::SetSessionName {
                    request_id: None,
                    name: name.clone(),
                })
                .map_err(|_| anyhow::anyhow!("TUI session disconnected"))?;
            self.update_tui(session_id, |s| s.name = Some(name)).await;
            return Ok(());
        }
        // 3. Saved session on disk: append a `session_info` record so the rename
        // persists even though no Pi process is running for it.
        let session_file = self
            .list_all_sessions()
            .await
            .into_iter()
            .find(|s| s.id == session_id)
            .and_then(|s| s.session_file);
        if let Some(sf) = session_file {
            tokio::task::spawn_blocking(move || append_saved_session_name(Path::new(&sf), &name))
                .await??;
            self.broadcast_sessions().await;
            return Ok(());
        }
        anyhow::bail!("session `{session_id}` not found")
    }

    pub async fn respond_ui(&self, session_id: &str, response: ExtensionUiResponse) -> Result<()> {
        if let Some((handle, _)) = self.rpc_sessions.read().await.get(session_id).cloned() {
            handle.respond_ui(response)?;
            if let Some(entry) = self.rpc_sessions.write().await.get_mut(session_id) {
                entry.1.pending_dialog = None;
                entry.1.status = SessionStatus::Working;
            }
            self.broadcast_sessions().await;
            return Ok(());
        }
        if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            tui.tx
                .send(DaemonToTui::RespondUi { response })
                .map_err(|_| anyhow::anyhow!("TUI session disconnected"))?;
            return Ok(());
        }
        anyhow::bail!("session `{session_id}` is not active")
    }

    // --- TUI bridge registration ---

    pub async fn register_tui(
        &self,
        summary: SessionSummary,
        tx: mpsc::UnboundedSender<DaemonToTui>,
    ) {
        info!(
            "registered live TUI session {} ({})",
            summary.id, summary.cwd
        );
        let id = summary.id.clone();
        self.tui_sessions.write().await.insert(
            id,
            TuiSessionHandle {
                summary,
                tx,
                pending_messages: Arc::new(RwLock::new(HashMap::new())),
            },
        );
        self.broadcast_sessions().await;
    }

    pub async fn update_tui(&self, session_id: &str, update: impl FnOnce(&mut SessionSummary)) {
        let mut changed = false;
        if let Some(tui) = self.tui_sessions.write().await.get_mut(session_id) {
            update(&mut tui.summary);
            tui.summary.updated_at = Utc::now().to_rfc3339();
            changed = true;
        }
        if changed {
            self.broadcast_sessions().await;
        }
    }

    pub async fn deliver_tui_messages(
        &self,
        session_id: &str,
        request_id: &str,
        messages: Vec<Value>,
    ) {
        if let Some(tui) = self.tui_sessions.read().await.get(session_id) {
            if let Some(tx) = tui.pending_messages.write().await.remove(request_id) {
                let _ = tx.send(messages);
            }
        }
    }

    pub async fn forward_tui_event(&self, session_id: String, event: Value) {
        let _ = self
            .broadcast_tx
            .send(ServerMessage::SessionEvent { session_id, event });
    }

    pub async fn unregister_tui(&self, session_id: &str) {
        let removed = self.tui_sessions.write().await.remove(session_id).is_some();
        if removed {
            info!("unregistered live TUI session {session_id}");
            self.broadcast_sessions().await;
        }
    }
}

/// True when an RPC session is idle and has not been touched since `cutoff`.
fn is_stale_idle(summary: &SessionSummary, cutoff: chrono::DateTime<Utc>) -> bool {
    summary.status == SessionStatus::Idle
        && chrono::DateTime::parse_from_rfc3339(&summary.updated_at)
            .map(|t| t.with_timezone(&Utc) < cutoff)
            .unwrap_or(false)
}

fn detect_pi_version(configured: Option<&str>) -> Option<String> {
    let bin = crate::config::resolve_pi_binary(configured);
    let out = std::process::Command::new(bin)
        .arg("--version")
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if s.is_empty() {
        warn!("pi --version returned empty stdout");
        None
    } else {
        Some(s)
    }
}
