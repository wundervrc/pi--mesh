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
use crate::sessions::{
    SummaryCache, append_saved_session_name, read_saved_messages, scan_saved_sessions_cached,
};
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
    /// Fires with a device id whenever that device is revoked, so its open sockets close.
    pub revoked_tx: broadcast::Sender<String>,
    /// Root scanned for saved `.jsonl` sessions.
    sessions_root: PathBuf,
    /// Parsed saved-session summaries, reused until a file's mtime or size changes.
    saved_cache: Arc<std::sync::Mutex<SummaryCache>>,
}

impl Hub {
    pub fn new(config: DaemonConfig, tailscale_url: Option<String>) -> Arc<Self> {
        Self::with_sessions_root(config, tailscale_url, sessions_dir())
    }

    pub(crate) fn with_sessions_root(
        config: DaemonConfig,
        tailscale_url: Option<String>,
        sessions_root: PathBuf,
    ) -> Arc<Self> {
        let (rpc_event_tx, mut rpc_event_rx) = mpsc::unbounded_channel::<RpcEvent>();
        let (broadcast_tx, _) = broadcast::channel::<ServerMessage>(1024);
        let (revoked_tx, _) = broadcast::channel::<String>(16);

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
            revoked_tx,
            sessions_root,
            saved_cache: Arc::new(std::sync::Mutex::new(SummaryCache::default())),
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
                hub_idle.sweep_idle_rpc(cutoff, timeout_minutes).await;
            }
        });

        hub
    }

    /// Stop every RPC session that has been idle since before `cutoff`.
    ///
    /// No lock guard may be alive across `stop()` or `broadcast_sessions()`: the latter
    /// takes `rpc_sessions.read()`, which would deadlock against a held write guard.
    async fn sweep_idle_rpc(&self, cutoff: chrono::DateTime<Utc>, timeout_minutes: u64) {
        let stale: Vec<String> = {
            let map = self.rpc_sessions.read().await;
            map.values()
                .filter(|(_, s)| is_stale_idle(s, cutoff))
                .map(|(_, s)| s.id.clone())
                .collect()
        };
        for id in stale {
            // Re-check under the write lock: a prompt may have woken the session.
            let removed = {
                let mut map = self.rpc_sessions.write().await;
                if map.get(&id).is_some_and(|(_, s)| is_stale_idle(s, cutoff)) {
                    map.remove(&id)
                } else {
                    None
                }
            };
            if let Some((handle, _)) = removed {
                info!("auto-sleeping idle rpc session {id} after {timeout_minutes} min");
                handle.stop().await;
                self.broadcast_sessions().await;
            }
        }
    }

    /// Clone the handle of a live RPC session out of the map so no guard is held
    /// while the caller awaits Pi or takes the lock again.
    async fn rpc_handle(&self, session_id: &str) -> Option<Arc<RpcSessionHandle>> {
        let map = self.rpc_sessions.read().await;
        map.get(session_id).map(|(h, _)| Arc::clone(h))
    }

    /// Clone the bridge sender of a live TUI session out of the map.
    async fn tui_tx(&self, session_id: &str) -> Option<mpsc::UnboundedSender<DaemonToTui>> {
        let map = self.tui_sessions.read().await;
        map.get(session_id).map(|t| t.tx.clone())
    }

    /// Remove a paired device from the in-memory config, persist it and close the
    /// device's open sockets. Returns false when the device does not exist.
    pub async fn revoke_device(&self, device_id: &str) -> Result<bool> {
        let removed = self.config.write().await.revoke_device(device_id)?;
        if removed {
            let _ = self.revoked_tx.send(device_id.to_string());
        }
        Ok(removed)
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
        let root = self.sessions_root.clone();
        let cache = Arc::clone(&self.saved_cache);
        let saved = tokio::task::spawn_blocking(move || {
            // A poisoned lock only means an earlier scan panicked; the cache is still usable.
            let mut cache = cache.lock().unwrap_or_else(|e| e.into_inner());
            scan_saved_sessions_cached(&root, 80, &mut cache)
        })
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
        let asked = match self.tui_tx(session_id).await {
            Some(tx) => tx.send(DaemonToTui::Shutdown { request_id: None }).is_ok(),
            None => false,
        };
        if asked {
            return Ok(());
        }
        anyhow::bail!("session `{session_id}` is not an active session")
    }

    pub async fn get_messages(&self, session_id: &str) -> Result<Vec<Value>> {
        // 1. Live RPC session
        if let Some(handle) = self.rpc_handle(session_id).await {
            return handle.get_messages().await;
        }
        // 2. Live TUI session. Copy what we need out of the map first: holding the
        // read guard across the 5s wait would block `update_tui` from the same bridge.
        let tui = {
            let map = self.tui_sessions.read().await;
            map.get(session_id).map(|t| {
                (
                    t.tx.clone(),
                    Arc::clone(&t.pending_messages),
                    t.summary.session_file.clone(),
                )
            })
        };
        if let Some((tui_tx, pending, session_file)) = tui {
            let req_id = Uuid::new_v4().to_string();
            let (tx, rx) = oneshot::channel();
            pending.write().await.insert(req_id.clone(), tx);
            let _ = tui_tx.send(DaemonToTui::GetMessages {
                request_id: req_id.clone(),
            });
            if let Ok(Ok(msgs)) = tokio::time::timeout(std::time::Duration::from_secs(5), rx).await
            {
                return Ok(msgs);
            }
            pending.write().await.remove(&req_id);
            // Fallback to reading session file on disk if TUI didn't reply in time.
            if let Some(sf) = session_file {
                return tokio::task::spawn_blocking(move || read_saved_messages(Path::new(&sf)))
                    .await?;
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
        if let Some(handle) = self.rpc_handle(session_id).await {
            let _ = handle.prompt(message, images, streaming_behavior).await?;
            return Ok(());
        }
        // 2. Live TUI
        if let Some(tui_tx) = self.tui_tx(session_id).await {
            tui_tx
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
            if let Some(handle) = self.rpc_handle(&resumed.id).await {
                let _ = handle.prompt(message, images, streaming_behavior).await?;
                return Ok(());
            }
        }
        anyhow::bail!("session `{session_id}` not found")
    }

    pub async fn abort_session(&self, session_id: &str) -> Result<()> {
        if let Some(handle) = self.rpc_handle(session_id).await {
            return handle.abort().await;
        }
        if let Some(tui_tx) = self.tui_tx(session_id).await {
            tui_tx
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
        if let Some(handle) = self.rpc_handle(session_id).await {
            return handle.set_model(provider, model_id).await;
        }
        if let Some(tui_tx) = self.tui_tx(session_id).await {
            tui_tx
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
        if let Some(handle) = self.rpc_handle(session_id).await {
            return handle.set_thinking_level(level).await;
        }
        if let Some(tui_tx) = self.tui_tx(session_id).await {
            tui_tx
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
        if let Some(handle) = self.rpc_handle(session_id).await {
            handle.set_session_name(name.clone()).await?;
            {
                let mut map = self.rpc_sessions.write().await;
                if let Some(entry) = map.get_mut(session_id) {
                    entry.1.name = Some(name);
                }
            }
            self.broadcast_sessions().await;
            return Ok(());
        }
        if let Some(tui_tx) = self.tui_tx(session_id).await {
            tui_tx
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
        if let Some(handle) = self.rpc_handle(session_id).await {
            handle.respond_ui(response)?;
            {
                let mut map = self.rpc_sessions.write().await;
                if let Some(entry) = map.get_mut(session_id) {
                    entry.1.pending_dialog = None;
                    entry.1.status = SessionStatus::Working;
                }
            }
            self.broadcast_sessions().await;
            return Ok(());
        }
        if let Some(tui_tx) = self.tui_tx(session_id).await {
            tui_tx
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
        let changed = {
            let mut map = self.tui_sessions.write().await;
            match map.get_mut(session_id) {
                Some(tui) => {
                    update(&mut tui.summary);
                    tui.summary.updated_at = Utc::now().to_rfc3339();
                    true
                }
                None => false,
            }
        };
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
        let pending = {
            let map = self.tui_sessions.read().await;
            map.get(session_id).map(|t| Arc::clone(&t.pending_messages))
        };
        if let Some(pending) = pending {
            let tx = pending.write().await.remove(request_id);
            if let Some(tx) = tx {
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

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::time::Duration as StdDuration;

    /// Upper bound for any single hub call. Before the guard-scope fixes these calls
    /// never returned, so a timeout turns a hang into a test failure.
    const LIMIT: StdDuration = StdDuration::from_secs(5);

    pub(crate) fn scratch_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("pi-mesh-{tag}-{}", random_hex(8)));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A stand-in for `pi --mode rpc` that answers every command with success.
    #[cfg(unix)]
    fn fake_pi(dir: &Path) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let path = dir.join("fake-pi");
        std::fs::write(
            &path,
            r#"#!/bin/sh
[ "$1" = "--version" ] && exit 0
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":"\(req-[^"]*\)".*/\1/p')
  [ -n "$id" ] && printf '{"type":"response","id":"%s","success":true}\n' "$id"
done
"#,
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    pub(crate) fn test_config(dir: &Path, pi_binary: Option<String>) -> DaemonConfig {
        DaemonConfig {
            machine_id: "test-machine".into(),
            hostname: "test-host".into(),
            port: 0,
            local_agent_token: "local-token".into(),
            use_tailscale_serve: false,
            // Never run the real pi from tests.
            pi_binary: Some(pi_binary.unwrap_or_else(|| "/nonexistent/pi".into())),
            paired_devices: Vec::new(),
            linked_peers: Vec::new(),
            rpc_idle_timeout_minutes: 30,
            tailnet_port: None,
            save_path: Some(dir.join("config.json")),
        }
    }

    pub(crate) fn test_hub(dir: &Path, pi_binary: Option<String>) -> Arc<Hub> {
        let sessions = dir.join("sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        Hub::with_sessions_root(test_config(dir, pi_binary), None, sessions)
    }

    fn tui_summary(id: &str) -> SessionSummary {
        SessionSummary {
            id: id.into(),
            session_file: None,
            name: None,
            cwd: "/".into(),
            source: SessionSource::Tui,
            status: SessionStatus::Idle,
            model: None,
            thinking_level: None,
            message_count: 0,
            last_preview: None,
            first_user_prompt: None,
            updated_at: Utc::now().to_rfc3339(),
            pending_dialog: None,
        }
    }

    #[cfg(unix)]
    async fn start_fake_rpc(dir: &Path) -> (Arc<Hub>, String) {
        let pi = fake_pi(dir);
        let hub = test_hub(dir, Some(pi.to_string_lossy().into_owned()));
        let summary = tokio::time::timeout(
            LIMIT,
            hub.start_rpc_session(dir.to_string_lossy().into_owned(), None, None, None),
        )
        .await
        .expect("start_rpc_session hung")
        .expect("start_rpc_session failed");
        (hub, summary.id)
    }

    async fn rpc_summary(hub: &Hub, id: &str) -> Option<SessionSummary> {
        hub.rpc_sessions
            .read()
            .await
            .get(id)
            .map(|(_, s)| s.clone())
    }

    #[tokio::test]
    async fn rename_tui_session_does_not_deadlock() {
        let dir = scratch_dir("rename-tui");
        let hub = test_hub(&dir, None);
        let (tx, mut rx) = mpsc::unbounded_channel();
        hub.register_tui(tui_summary("tui-1"), tx).await;

        tokio::time::timeout(LIMIT, hub.rename_session("tui-1", "New name".into()))
            .await
            .expect("rename_session on a TUI session deadlocked")
            .unwrap();

        assert!(matches!(
            rx.try_recv(),
            Ok(DaemonToTui::SetSessionName { name, .. }) if name == "New name"
        ));
        let sessions = tokio::time::timeout(LIMIT, hub.list_all_sessions())
            .await
            .expect("hub still wedged after rename");
        assert_eq!(sessions[0].name.as_deref(), Some("New name"));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn rename_rpc_session_does_not_deadlock() {
        let dir = scratch_dir("rename-rpc");
        let (hub, id) = start_fake_rpc(&dir).await;

        tokio::time::timeout(LIMIT, hub.rename_session(&id, "Renamed".into()))
            .await
            .expect("rename_session on an RPC session deadlocked")
            .unwrap();

        let s = rpc_summary(&hub, &id).await.unwrap();
        assert_eq!(s.name.as_deref(), Some("Renamed"));
        hub.stop_session(&id).await.unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn respond_ui_rpc_does_not_deadlock() {
        let dir = scratch_dir("respond-ui");
        let (hub, id) = start_fake_rpc(&dir).await;
        {
            let mut map = hub.rpc_sessions.write().await;
            map.get_mut(&id).unwrap().1.status = SessionStatus::NeedsInput;
        }

        let response = ExtensionUiResponse {
            id: "dialog-1".into(),
            value: None,
            confirmed: Some(true),
            cancelled: None,
        };
        tokio::time::timeout(LIMIT, hub.respond_ui(&id, response))
            .await
            .expect("respond_ui on an RPC session deadlocked")
            .unwrap();

        let s = rpc_summary(&hub, &id).await.unwrap();
        assert_eq!(s.status, SessionStatus::Working);
        assert!(s.pending_dialog.is_none());
        hub.stop_session(&id).await.unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn idle_sweep_does_not_deadlock() {
        let dir = scratch_dir("idle-sweep");
        let (hub, id) = start_fake_rpc(&dir).await;
        {
            let mut map = hub.rpc_sessions.write().await;
            let s = &mut map.get_mut(&id).unwrap().1;
            s.status = SessionStatus::Idle;
            s.updated_at = (Utc::now() - Duration::hours(2)).to_rfc3339();
        }

        let cutoff = Utc::now() - Duration::minutes(30);
        tokio::time::timeout(LIMIT, hub.sweep_idle_rpc(cutoff, 30))
            .await
            .expect("idle sweep deadlocked");

        assert!(rpc_summary(&hub, &id).await.is_none());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn get_messages_does_not_block_tui_updates() {
        let dir = scratch_dir("get-messages");
        let hub = test_hub(&dir, None);
        // Keep the receiver alive but never answer, so get_messages waits its full 5s.
        let (tx, _rx) = mpsc::unbounded_channel();
        hub.register_tui(tui_summary("tui-1"), tx).await;

        let waiting = {
            let hub = Arc::clone(&hub);
            tokio::spawn(async move { hub.get_messages("tui-1").await })
        };
        tokio::time::sleep(StdDuration::from_millis(100)).await;

        tokio::time::timeout(
            StdDuration::from_secs(2),
            hub.update_tui("tui-1", |s| s.message_count = 7),
        )
        .await
        .expect("update_tui blocked behind get_messages");
        waiting.abort();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn revoke_updates_in_memory_config_and_notifies_sockets() {
        let dir = scratch_dir("revoke");
        let hub = test_hub(&dir, None);
        let (device, token) = hub.config.write().await.add_device("phone".into()).unwrap();
        let mut revoked_rx = hub.revoked_tx.subscribe();

        assert!(hub.revoke_device(&device.device_id).await.unwrap());
        assert!(!hub.revoke_device(&device.device_id).await.unwrap());

        assert!(
            hub.config
                .read()
                .await
                .verify_device_token(&token)
                .is_none()
        );
        assert_eq!(revoked_rx.try_recv().unwrap(), device.device_id);

        // A later save (e.g. a new pairing) must not bring the device back.
        hub.config
            .write()
            .await
            .add_device("tablet".into())
            .unwrap();
        let on_disk = std::fs::read_to_string(dir.join("config.json")).unwrap();
        assert!(!on_disk.contains(&device.device_id));
        assert!(on_disk.contains("tablet"));
        let _ = std::fs::remove_dir_all(dir);
    }
}
