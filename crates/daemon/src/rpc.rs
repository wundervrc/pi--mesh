use anyhow::{Context, Result};
use chrono::Utc;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::process::Stdio;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{Mutex, mpsc, oneshot};
use tracing::{error, info, warn};
use uuid::Uuid;

use crate::config::{build_pi_env, resolve_pi_binary};
use pi_mesh_proto::{
    ExtensionUiRequest, ExtensionUiResponse, ImageAttachment, SessionSource, SessionStatus,
    SessionSummary,
};

pub struct RpcSessionHandle {
    #[allow(dead_code)]
    pub id: String,
    #[allow(dead_code)]
    pub cwd: String,
    #[allow(dead_code)]
    pub session_file: Option<String>,
    stdin_tx: mpsc::UnboundedSender<String>,
    pending: Arc<Mutex<HashMap<String, oneshot::Sender<Value>>>>,
    child: Arc<Mutex<Option<Child>>>,
}

#[derive(Debug)]
pub enum RpcEvent {
    StateChanged(SessionSummary),
    PiEvent { session_id: String, event: Value },
    Exited { session_id: String },
}

impl RpcSessionHandle {
    pub async fn spawn(
        pi_binary_cfg: Option<&str>,
        cwd: String,
        session_file: Option<String>,
        name: Option<String>,
        model: Option<String>,
        event_tx: mpsc::UnboundedSender<RpcEvent>,
    ) -> Result<(Arc<Self>, SessionSummary)> {
        let bin = resolve_pi_binary(pi_binary_cfg);
        let mut cmd = Command::new(&bin);
        cmd.arg("--mode").arg("rpc");
        if let Some(ref sf) = session_file {
            cmd.arg("--session").arg(sf);
        }
        if let Some(ref n) = name {
            if !n.trim().is_empty() {
                cmd.arg("--name").arg(n);
            }
        }
        if let Some(ref m) = model {
            if !m.trim().is_empty() {
                cmd.arg("--model").arg(m);
            }
        }
        cmd.current_dir(&cwd)
            .envs(build_pi_env())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);

        let mut child = cmd
            .spawn()
            .with_context(|| format!("failed to spawn `{bin} --mode rpc` in `{cwd}`"))?;

        let stdin: ChildStdin = child.stdin.take().context("missing child stdin")?;
        let stdout = child.stdout.take().context("missing child stdout")?;
        let stderr = child.stderr.take().context("missing child stderr")?;

        let (stdin_tx, mut stdin_rx) = mpsc::unbounded_channel::<String>();
        let pending: Arc<Mutex<HashMap<String, oneshot::Sender<Value>>>> =
            Arc::new(Mutex::new(HashMap::new()));

        // Writer task: writes LF-terminated JSONL lines to Pi stdin.
        tokio::spawn(async move {
            let mut stdin = stdin;
            while let Some(line) = stdin_rx.recv().await {
                if let Err(e) = stdin.write_all(line.as_bytes()).await {
                    warn!("rpc stdin write error: {e}");
                    break;
                }
                if let Err(e) = stdin.write_all(b"\n").await {
                    warn!("rpc stdin newline error: {e}");
                    break;
                }
                let _ = stdin.flush().await;
            }
            let _ = stdin.shutdown().await;
        });

        // Stderr drain task so Pi never stalls on stderr pipe.
        tokio::spawn(async move {
            let mut reader = BufReader::new(stderr);
            let mut buf = Vec::new();
            loop {
                buf.clear();
                match reader.read_until(b'\n', &mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(_) => {
                        let line = String::from_utf8_lossy(&buf);
                        let trimmed = line.trim();
                        if !trimmed.is_empty() {
                            warn!(target: "pi_rpc_stderr", "{trimmed}");
                        }
                    }
                }
            }
        });

        let provisional_id = Uuid::new_v4().to_string();
        let state = Arc::new(Mutex::new(SessionSummary {
            id: provisional_id.clone(),
            session_file: session_file.clone(),
            name: name.clone(),
            cwd: cwd.clone(),
            source: SessionSource::Rpc,
            status: SessionStatus::Idle,
            model: model.clone(),
            thinking_level: None,
            message_count: 0,
            last_preview: None,
            first_user_prompt: None,
            updated_at: Utc::now().to_rfc3339(),
            pending_dialog: None,
        }));

        // Stdout reader task: strict LF-only framing (per Pi docs/rpc.md).
        let pending_reader = Arc::clone(&pending);
        let state_reader = Arc::clone(&state);
        let event_tx_reader = event_tx.clone();
        tokio::spawn(async move {
            let mut reader = BufReader::new(stdout);
            let mut buf = Vec::new();
            loop {
                buf.clear();
                match reader.read_until(b'\n', &mut buf).await {
                    Ok(0) => break,
                    Err(e) => {
                        error!("rpc stdout read error: {e}");
                        break;
                    }
                    Ok(_) => {
                        if buf.last() == Some(&b'\n') {
                            buf.pop();
                        }
                        if buf.last() == Some(&b'\r') {
                            buf.pop();
                        }
                        if buf.is_empty() {
                            continue;
                        }
                        let Ok(val) = serde_json::from_slice::<Value>(&buf) else {
                            warn!(
                                "ignoring non-JSON line from pi rpc: {}",
                                String::from_utf8_lossy(&buf)
                            );
                            continue;
                        };
                        let rec_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                        if rec_type == "response" {
                            if let Some(id) = val.get("id").and_then(|v| v.as_str()) {
                                if let Some(tx) = pending_reader.lock().await.remove(id) {
                                    let _ = tx.send(val);
                                    continue;
                                }
                            }
                        }

                        // Update summary state from Pi events and forward raw event.
                        let (sid, changed) = {
                            let mut st = state_reader.lock().await;
                            let changed = apply_event_to_summary(&mut st, &val);
                            (st.id.clone(), changed.then(|| st.clone()))
                        };
                        if let Some(summary) = changed {
                            let _ = event_tx_reader.send(RpcEvent::StateChanged(summary));
                        }
                        let _ = event_tx_reader.send(RpcEvent::PiEvent {
                            session_id: sid,
                            event: val,
                        });
                    }
                }
            }

            let sid = state_reader.lock().await.id.clone();
            let _ = event_tx_reader.send(RpcEvent::Exited { session_id: sid });
        });

        let handle = Arc::new(Self {
            id: provisional_id,
            cwd,
            session_file,
            stdin_tx,
            pending,
            child: Arc::new(Mutex::new(Some(child))),
        });

        // Query initial get_state so we obtain Pi's authoritative sessionId & sessionFile.
        if let Ok(resp) = handle.send_command(json!({"type": "get_state"})).await {
            if let Some(data) = resp.get("data") {
                let mut st = state.lock().await;
                if let Some(sid) = data.get("sessionId").and_then(|v| v.as_str()) {
                    if !sid.is_empty() {
                        st.id = sid.to_string();
                    }
                }
                if let Some(sf) = data.get("sessionFile").and_then(|v| v.as_str()) {
                    st.session_file = Some(sf.to_string());
                }
                if let Some(n) = data.get("sessionName").and_then(|v| v.as_str()) {
                    st.name = Some(n.to_string());
                }
                if let Some(m) = data
                    .get("model")
                    .and_then(|m| m.get("id"))
                    .and_then(|v| v.as_str())
                {
                    st.model = Some(m.to_string());
                }
                if let Some(tl) = data.get("thinkingLevel").and_then(|v| v.as_str()) {
                    st.thinking_level = Some(tl.to_string());
                }
                if let Some(mc) = data.get("messageCount").and_then(|v| v.as_u64()) {
                    st.message_count = mc as usize;
                }
                st.status = if data
                    .get("isStreaming")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false)
                {
                    SessionStatus::Working
                } else {
                    SessionStatus::Idle
                };
            }
        }

        let summary = state.lock().await.clone();
        // Rebuild handle with authoritative session id.
        let final_handle = Arc::new(Self {
            id: summary.id.clone(),
            cwd: summary.cwd.clone(),
            session_file: summary.session_file.clone(),
            stdin_tx: handle.stdin_tx.clone(),
            pending: Arc::clone(&handle.pending),
            child: Arc::clone(&handle.child),
        });
        info!("spawned pi rpc session {} in {}", summary.id, summary.cwd);
        Ok((final_handle, summary))
    }

    pub async fn send_command(&self, mut cmd: Value) -> Result<Value> {
        let req_id = format!("req-{}", Uuid::new_v4());
        if let Some(obj) = cmd.as_object_mut() {
            obj.insert("id".to_string(), Value::String(req_id.clone()));
        }
        let (tx, rx) = oneshot::channel();
        self.pending.lock().await.insert(req_id.clone(), tx);
        let line = serde_json::to_string(&cmd)?;
        self.stdin_tx
            .send(line)
            .map_err(|_| anyhow::anyhow!("pi rpc process stdin closed"))?;
        let resp = tokio::time::timeout(std::time::Duration::from_secs(30), rx)
            .await
            .context("timed out waiting for pi rpc response")?
            .context("pi rpc response channel dropped")?;
        if resp.get("success").and_then(|v| v.as_bool()) == Some(false) {
            let err = resp
                .get("error")
                .and_then(|v| v.as_str())
                .unwrap_or("unknown pi rpc error");
            anyhow::bail!("{err}");
        }
        Ok(resp)
    }

    pub async fn get_messages(&self) -> Result<Vec<Value>> {
        let resp = self.send_command(json!({"type": "get_messages"})).await?;
        let msgs = resp
            .get("data")
            .and_then(|d| d.get("messages"))
            .and_then(|m| m.as_array())
            .cloned()
            .unwrap_or_default();
        Ok(msgs)
    }

    pub async fn prompt(
        &self,
        message: String,
        images: Vec<ImageAttachment>,
        streaming_behavior: Option<String>,
    ) -> Result<Value> {
        let mut cmd = json!({
            "type": "prompt",
            "message": message,
        });
        if !images.is_empty() {
            let imgs: Vec<Value> = images
                .into_iter()
                .map(|i| json!({"type": "image", "data": i.data, "mimeType": i.mime_type}))
                .collect();
            cmd["images"] = Value::Array(imgs);
        }
        if let Some(sb) = streaming_behavior {
            cmd["streamingBehavior"] = Value::String(sb);
        }
        self.send_command(cmd).await
    }

    pub async fn abort(&self) -> Result<()> {
        let _ = self.send_command(json!({"type": "abort"})).await?;
        Ok(())
    }

    pub async fn set_model(&self, provider: String, model_id: String) -> Result<()> {
        let _ = self
            .send_command(json!({"type": "set_model", "provider": provider, "modelId": model_id}))
            .await?;
        Ok(())
    }

    pub async fn set_thinking_level(&self, level: String) -> Result<()> {
        let _ = self
            .send_command(json!({"type": "set_thinking_level", "level": level}))
            .await?;
        Ok(())
    }

    /// Set Pi's display name for the session so the rename persists in its session file.
    pub async fn set_session_name(&self, name: String) -> Result<()> {
        let _ = self
            .send_command(json!({"type": "set_session_name", "name": name}))
            .await?;
        Ok(())
    }

    pub fn respond_ui(&self, response: ExtensionUiResponse) -> Result<()> {
        let mut payload = json!({
            "type": "extension_ui_response",
            "id": response.id,
        });
        if let Some(v) = response.value {
            payload["value"] = Value::String(v);
        }
        if let Some(c) = response.confirmed {
            payload["confirmed"] = Value::Bool(c);
        }
        if let Some(x) = response.cancelled {
            payload["cancelled"] = Value::Bool(x);
        }
        let line = serde_json::to_string(&payload)?;
        self.stdin_tx
            .send(line)
            .map_err(|_| anyhow::anyhow!("pi rpc stdin closed"))?;
        Ok(())
    }

    pub async fn stop(&self) {
        let child = self.child.lock().await.take();
        if let Some(mut child) = child {
            let _ = child.start_kill();
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), child.wait()).await;
        }
    }
}

fn apply_event_to_summary(st: &mut SessionSummary, val: &Value) -> bool {
    let kind = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    st.updated_at = Utc::now().to_rfc3339();
    match kind {
        "agent_start" => {
            st.status = SessionStatus::Working;
            true
        }
        "agent_settled" => {
            st.status = SessionStatus::Idle;
            st.pending_dialog = None;
            true
        }
        "compaction_start" => {
            st.status = SessionStatus::Compacting;
            true
        }
        "compaction_end" => {
            st.status = SessionStatus::Idle;
            true
        }
        "session_info_changed" => {
            // An empty name clears the title, matching Pi's own latest-entry-wins rule.
            st.name = val
                .get("name")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            true
        }
        "thinking_level_changed" => {
            st.thinking_level = val
                .get("level")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());
            true
        }
        "message_end" => {
            if let Some(msg) = val.get("message") {
                let role = msg.get("role").and_then(|v| v.as_str()).unwrap_or("");
                if role == "user" || role == "assistant" {
                    st.message_count += 1;
                    if role == "user" && st.first_user_prompt.is_none() {
                        st.first_user_prompt = crate::sessions::first_user_prompt_snippet(msg);
                    }
                    if let Some(preview) = crate::sessions::extract_message_preview(msg) {
                        st.last_preview = Some(preview);
                    }
                    if role == "assistant" {
                        if let Some(m) = msg.get("model").and_then(|v| v.as_str()) {
                            st.model = Some(m.to_string());
                        }
                    }
                    return true;
                }
            }
            false
        }
        "extension_ui_request" => {
            let method = val.get("method").and_then(|v| v.as_str()).unwrap_or("");
            if matches!(method, "select" | "confirm" | "input" | "editor") {
                if let Ok(req) = serde_json::from_value::<ExtensionUiRequest>(val.clone()) {
                    st.pending_dialog = Some(req);
                    st.status = SessionStatus::NeedsInput;
                    return true;
                }
            }
            false
        }
        _ => false,
    }
}
