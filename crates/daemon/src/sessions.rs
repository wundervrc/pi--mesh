use anyhow::Result;
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use pi_mesh_proto::{SessionSource, SessionStatus, SessionSummary};

/// Longest title-style snippet kept from a session's first user message.
const FIRST_PROMPT_MAX_CHARS: usize = 60;

/// Scan `~/.pi/agent/sessions/` for persisted `.jsonl` Pi sessions.
pub fn scan_saved_sessions(sessions_root: &Path, limit: usize) -> Vec<SessionSummary> {
    if !sessions_root.exists() {
        return Vec::new();
    }

    let mut files: Vec<(std::time::SystemTime, PathBuf)> = Vec::new();
    collect_jsonl_files(sessions_root, &mut files);
    // Most recently modified first.
    files.sort_by(|a, b| b.0.cmp(&a.0));

    let mut out = Vec::new();
    for (mtime, path) in files {
        if out.len() >= limit {
            break;
        }
        if let Ok(summary) = parse_session_summary(&path, mtime) {
            // Header-only session files hold no conversation, so they never earn a row in the app.
            if summary.message_count == 0 {
                continue;
            }
            out.push(summary);
        }
    }
    out
}

fn collect_jsonl_files(dir: &Path, out: &mut Vec<(std::time::SystemTime, PathBuf)>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_jsonl_files(&path, out);
        } else if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            let mtime = entry
                .metadata()
                .and_then(|m| m.modified())
                .unwrap_or(std::time::UNIX_EPOCH);
            out.push((mtime, path));
        }
    }
}

pub fn parse_session_summary(path: &Path, mtime: std::time::SystemTime) -> Result<SessionSummary> {
    let file = File::open(path)?;
    let reader = BufReader::new(file);

    let mut session_id: Option<String> = None;
    let mut cwd = String::new();
    let mut name: Option<String> = None;
    let mut model: Option<String> = None;
    let mut thinking_level: Option<String> = None;
    let mut message_count: usize = 0;
    let mut last_preview: Option<String> = None;
    let mut first_user_prompt: Option<String> = None;
    let mut header_ts: Option<String> = None;

    for line_res in reader.lines() {
        let Ok(line) = line_res else { continue };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let kind = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        match kind {
            "session" => {
                if let Some(id) = val.get("id").and_then(|v| v.as_str()) {
                    session_id = Some(id.to_string());
                }
                if let Some(c) = val.get("cwd").and_then(|v| v.as_str()) {
                    cwd = c.to_string();
                }
                if let Some(ts) = val.get("timestamp").and_then(|v| v.as_str()) {
                    header_ts = Some(ts.to_string());
                }
            }
            // Pi records renames as session_info entries: the latest one wins, and an
            // empty name explicitly clears the title back to the folder fallback.
            "session_info" => {
                if let Some(raw) = val.get("name") {
                    name = raw
                        .as_str()
                        .map(str::trim)
                        .filter(|n| !n.is_empty())
                        .map(str::to_string);
                }
            }
            "model_change" => {
                if let Some(m) = val.get("modelId").and_then(|v| v.as_str()) {
                    model = Some(m.to_string());
                }
            }
            "thinking_level_change" => {
                if let Some(t) = val.get("thinkingLevel").and_then(|v| v.as_str()) {
                    thinking_level = Some(t.to_string());
                }
            }
            "message" => {
                if let Some(msg) = val.get("message") {
                    let role = msg.get("role").and_then(|v| v.as_str()).unwrap_or("");
                    if role == "user" || role == "assistant" {
                        message_count += 1;
                        if role == "user" && first_user_prompt.is_none() {
                            first_user_prompt = first_user_prompt_snippet(msg);
                        }
                        if let Some(text) = extract_message_preview(msg) {
                            last_preview = Some(text);
                        }
                        if role == "assistant" {
                            if let Some(m) = msg.get("model").and_then(|v| v.as_str()) {
                                model = Some(m.to_string());
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }

    let id = session_id.unwrap_or_else(|| {
        path.file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("unknown")
            .to_string()
    });
    let updated_at = DateTime::<Utc>::from(mtime).to_rfc3339();

    Ok(SessionSummary {
        id,
        session_file: Some(path.to_string_lossy().to_string()),
        name,
        cwd: if cwd.is_empty() {
            header_ts.unwrap_or_else(|| ".".to_string())
        } else {
            cwd
        },
        source: SessionSource::Saved,
        status: SessionStatus::Stopped,
        model,
        thinking_level,
        message_count,
        last_preview,
        first_user_prompt,
        updated_at,
        pending_dialog: None,
    })
}

/// Read all conversation messages from a saved `.jsonl` session file (for instant preview before resuming).
pub fn read_saved_messages(path: &Path) -> Result<Vec<Value>> {
    let file = File::open(path)?;
    let reader = BufReader::new(file);
    let mut messages = Vec::new();
    for line_res in reader.lines() {
        let Ok(line) = line_res else { continue };
        let Ok(val) = serde_json::from_str::<Value>(line.trim()) else {
            continue;
        };
        if val.get("type").and_then(|v| v.as_str()) == Some("message") {
            if let Some(msg) = val.get("message") {
                let role = msg.get("role").and_then(|v| v.as_str()).unwrap_or("");
                if matches!(
                    role,
                    "user" | "assistant" | "toolResult" | "bashExecution" | "custom"
                ) {
                    messages.push(msg.clone());
                }
            }
        }
    }
    Ok(messages)
}

pub fn extract_message_preview(msg: &Value) -> Option<String> {
    message_text(msg).map(|s| truncate_preview(&s))
}

/// Short title-style snippet of a user message, capped at 60 characters.
pub fn first_user_prompt_snippet(msg: &Value) -> Option<String> {
    message_text(msg).map(|s| snippet(&s, FIRST_PROMPT_MAX_CHARS))
}

/// First non-empty text block of a message, trimmed but otherwise untouched.
fn message_text(msg: &Value) -> Option<String> {
    if let Some(s) = msg.get("content").and_then(|v| v.as_str()) {
        let trimmed = s.trim();
        return (!trimmed.is_empty()).then(|| trimmed.to_string());
    }
    if let Some(arr) = msg.get("content").and_then(|v| v.as_array()) {
        for block in arr {
            if block.get("type").and_then(|v| v.as_str()) == Some("text") {
                if let Some(t) = block.get("text").and_then(|v| v.as_str()) {
                    let trimmed = t.trim();
                    if !trimmed.is_empty() {
                        return Some(trimmed.to_string());
                    }
                }
            }
        }
    }
    None
}

fn truncate_preview(s: &str) -> String {
    snippet(s, 140)
}

/// Collapse whitespace, then cut at `max` characters. The result never exceeds `max`.
fn snippet(s: &str, max: usize) -> String {
    let single: String = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if single.chars().count() <= max {
        return single;
    }
    let head: String = single.chars().take(max.saturating_sub(1)).collect();
    format!("{head}\u{2026}")
}
