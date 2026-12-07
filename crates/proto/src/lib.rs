use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const PROTOCOL_VERSION: u32 = 1;
pub const DEFAULT_PORT: u16 = 7891;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MachineInfo {
    pub machine_id: String,
    pub hostname: String,
    pub os: String,
    pub daemon_version: String,
    pub pi_version: Option<String>,
    pub tailscale_url: Option<String>,
    pub protocol_version: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionSource {
    /// Spawned and managed directly by `pi-mesh-daemon` via `pi --mode rpc`.
    Rpc,
    /// Interactive `pi` terminal session bridged over loopback by the Pi extension.
    Tui,
    /// Historical `.jsonl` session discovered in `~/.pi/agent/sessions/`.
    Saved,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionStatus {
    Idle,
    Working,
    NeedsInput,
    Compacting,
    Stopped,
    Error,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtensionUiRequest {
    pub id: String,
    pub method: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub options: Option<Vec<String>>,
    #[serde(default)]
    pub placeholder: Option<String>,
    #[serde(default)]
    pub prefill: Option<String>,
    #[serde(default)]
    pub timeout: Option<u64>,
    #[serde(default)]
    pub notify_type: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtensionUiResponse {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub confirmed: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cancelled: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSummary {
    pub id: String,
    #[serde(default)]
    pub session_file: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    pub cwd: String,
    pub source: SessionSource,
    pub status: SessionStatus,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub thinking_level: Option<String>,
    #[serde(default)]
    pub message_count: usize,
    #[serde(default)]
    pub last_preview: Option<String>,
    /// Short snippet of the session's first user message, shown when a session has no name.
    #[serde(default)]
    pub first_user_prompt: Option<String>,
    pub updated_at: String,
    #[serde(default)]
    pub pending_dialog: Option<ExtensionUiRequest>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImageAttachment {
    pub data: String,
    pub mime_type: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientMessage {
    Ping,
    ListSessions,
    GetMessages {
        session_id: String,
    },
    StartSession {
        #[serde(default)]
        request_id: Option<String>,
        cwd: String,
        #[serde(default)]
        session_file: Option<String>,
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        model: Option<String>,
    },
    StopSession {
        #[serde(default)]
        request_id: Option<String>,
        session_id: String,
    },
    SendPrompt {
        #[serde(default)]
        request_id: Option<String>,
        session_id: String,
        message: String,
        #[serde(default)]
        images: Vec<ImageAttachment>,
        /// Optional `"steer"` or `"followUp"` when session is already working.
        #[serde(default)]
        streaming_behavior: Option<String>,
    },
    Abort {
        #[serde(default)]
        request_id: Option<String>,
        session_id: String,
    },
    SetModel {
        #[serde(default)]
        request_id: Option<String>,
        session_id: String,
        provider: String,
        model_id: String,
    },
    SetThinkingLevel {
        #[serde(default)]
        request_id: Option<String>,
        session_id: String,
        level: String,
    },
    RespondUi {
        #[serde(default)]
        request_id: Option<String>,
        session_id: String,
        response: ExtensionUiResponse,
    },
    /// Rename a live session (RPC-managed or bridged TUI) so the title changes in Pi too.
    RenameSession {
        #[serde(default)]
        request_id: Option<String>,
        session_id: String,
        name: String,
    },
    ListDirs {
        #[serde(default)]
        request_id: Option<String>,
        #[serde(default)]
        path: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerMessage {
    Pong,
    Hello {
        machine: MachineInfo,
        sessions: Vec<SessionSummary>,
    },
    SessionsUpdated {
        sessions: Vec<SessionSummary>,
    },
    SessionMessages {
        session_id: String,
        messages: Vec<Value>,
    },
    SessionEvent {
        session_id: String,
        event: Value,
    },
    CommandResult {
        #[serde(default)]
        request_id: Option<String>,
        ok: bool,
        #[serde(default)]
        error: Option<String>,
        #[serde(default)]
        data: Option<Value>,
    },
    DirsResult {
        #[serde(default)]
        request_id: Option<String>,
        path: String,
        entries: Vec<String>,
    },
}

/// Local loopback protocol between the Pi TUI extension and `pi-mesh-daemon`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TuiToDaemon {
    Register {
        session_id: String,
        #[serde(default)]
        session_file: Option<String>,
        cwd: String,
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        thinking_level: Option<String>,
        #[serde(default)]
        is_streaming: bool,
        #[serde(default)]
        message_count: usize,
        #[serde(default)]
        last_preview: Option<String>,
    },
    StateUpdate {
        #[serde(default)]
        session_file: Option<String>,
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        thinking_level: Option<String>,
        #[serde(default)]
        is_streaming: bool,
        #[serde(default)]
        message_count: usize,
        #[serde(default)]
        last_preview: Option<String>,
        #[serde(default)]
        pending_dialog: Option<ExtensionUiRequest>,
    },
    Event {
        event: Value,
    },
    Messages {
        request_id: String,
        messages: Vec<Value>,
    },
    CommandResult {
        request_id: Option<String>,
        ok: bool,
        #[serde(default)]
        error: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DaemonToTui {
    Prompt {
        #[serde(default)]
        request_id: Option<String>,
        message: String,
        #[serde(default)]
        images: Vec<ImageAttachment>,
        #[serde(default)]
        streaming_behavior: Option<String>,
    },
    Abort {
        #[serde(default)]
        request_id: Option<String>,
    },
    GetMessages {
        request_id: String,
    },
    RespondUi {
        response: ExtensionUiResponse,
    },
    SetModel {
        #[serde(default)]
        request_id: Option<String>,
        provider: String,
        model_id: String,
    },
    SetThinkingLevel {
        #[serde(default)]
        request_id: Option<String>,
        level: String,
    },
    /// Gracefully quit the Pi TUI; the session moves into `Saved Sessions`.
    Shutdown {
        #[serde(default)]
        request_id: Option<String>,
    },
    SetSessionName {
        #[serde(default)]
        request_id: Option<String>,
        name: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairRequest {
    pub code: String,
    pub device_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairResponse {
    pub device_id: String,
    pub device_token: String,
    pub machine: MachineInfo,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairingPayload {
    pub url: String,
    pub code: String,
    pub hostname: String,
}

/// A paired peer machine, safe to expose to clients (never carries its device token).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkedPeer {
    pub machine_id: String,
    pub hostname: String,
    pub url: String,
    pub os: String,
    pub linked_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkPeerRequest {
    pub url: String,
    pub code: String,
}
