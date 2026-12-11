use anyhow::Result;
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use crate::config::random_hex;
use pi_mesh_proto::{SessionSource, SessionStatus, SessionSummary};

/// Longest title-style snippet kept from a session's first user message.
const FIRST_PROMPT_MAX_CHARS: usize = 60;

/// Parsed summaries of saved session files, keyed by path and reused while the
/// file's mtime and length are unchanged. Broadcasts fire on every TUI state
/// update, so without this every one of them re-read and re-parsed each file.
#[derive(Default)]
pub struct SummaryCache {
    entries: HashMap<PathBuf, CachedSummary>,
    /// Number of files actually parsed, for tests.
    parses: usize,
}

struct CachedSummary {
    mtime: SystemTime,
    len: u64,
    summary: Option<SessionSummary>,
}

impl SummaryCache {
    #[cfg(test)]
    pub fn parses(&self) -> usize {
        self.parses
    }
}

/// Scan `~/.pi/agent/sessions/` for persisted `.jsonl` Pi sessions, newest first.
/// Only files that changed since `cache` last saw them are parsed.
pub fn scan_saved_sessions_cached(
    sessions_root: &Path,
    limit: usize,
    cache: &mut SummaryCache,
) -> Vec<SessionSummary> {
    if !sessions_root.exists() {
        cache.entries.clear();
        return Vec::new();
    }

    let mut files: Vec<JsonlFile> = Vec::new();
    collect_jsonl_files(sessions_root, &mut files);
    // Forget files that were deleted so the cache cannot grow without bound.
    let present: HashSet<&Path> = files.iter().map(|f| f.path.as_path()).collect();
    cache.entries.retain(|p, _| present.contains(p.as_path()));
    // Most recently modified first.
    files.sort_by(|a, b| b.mtime.cmp(&a.mtime));

    let mut out = Vec::new();
    for file in files {
        if out.len() >= limit {
            break;
        }
        let fresh = cache
            .entries
            .get(&file.path)
            .is_some_and(|c| c.mtime == file.mtime && c.len == file.len);
        if !fresh {
            cache.parses += 1;
            let summary = parse_session_summary(&file.path, file.mtime).ok();
            cache.entries.insert(
                file.path.clone(),
                CachedSummary {
                    mtime: file.mtime,
                    len: file.len,
                    summary,
                },
            );
        }
        let Some(summary) = cache
            .entries
            .get(&file.path)
            .and_then(|c| c.summary.as_ref())
        else {
            continue;
        };
        // Header-only session files hold no conversation, so they never earn a row in the app.
        if summary.message_count == 0 {
            continue;
        }
        out.push(summary.clone());
    }
    out
}

struct JsonlFile {
    mtime: SystemTime,
    len: u64,
    path: PathBuf,
}

fn collect_jsonl_files(dir: &Path, out: &mut Vec<JsonlFile>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_jsonl_files(&path, out);
        } else if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            let meta = entry.metadata().ok();
            let mtime = meta
                .as_ref()
                .and_then(|m| m.modified().ok())
                .unwrap_or(std::time::UNIX_EPOCH);
            let len = meta.map(|m| m.len()).unwrap_or(0);
            out.push(JsonlFile { mtime, len, path });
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

/// Append a `session_info` rename record to a saved `.jsonl` session file.
///
/// The record chains onto the file's last entry id as its `parentId`, so the
/// rename is picked up by `parse_session_summary` (and by Pi when resumed)
/// without the session having to be running.
pub fn append_saved_session_name(path: &Path, name: &str) -> Result<()> {
    // The newest entry id becomes the parent of the rename record.
    let mut parent_id: Option<String> = None;
    {
        let file = File::open(path)?;
        for line_res in BufReader::new(file).lines() {
            let Ok(line) = line_res else { continue };
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
                continue;
            };
            if let Some(id) = val.get("id").and_then(|v| v.as_str()) {
                parent_id = Some(id.to_string());
            }
        }
    }

    let entry = serde_json::json!({
        "type": "session_info",
        "id": random_hex(4),
        "parentId": parent_id,
        "timestamp": Utc::now().to_rfc3339(),
        "name": name,
    });
    let mut line = serde_json::to_string(&entry)?;
    line.push('\n');

    let mut file = OpenOptions::new().read(true).append(true).open(path)?;
    // Keep the new record on its own line even when the file did not end with LF.
    if file.metadata()?.len() > 0 {
        file.seek(SeekFrom::End(-1))?;
        let mut last = [0u8; 1];
        file.read_exact(&mut last)?;
        if last[0] != b'\n' {
            file.write_all(b"\n")?;
        }
    }
    file.write_all(line.as_bytes())?;
    Ok(())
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn append_saved_session_name_updates_summary() {
        let dir = std::env::temp_dir().join(format!("pi-mesh-rename-test-{}", random_hex(8)));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("session.jsonl");

        let header = serde_json::json!({
            "type": "session",
            "id": "root",
            "cwd": "/tmp",
            "timestamp": "2024-01-01T00:00:00Z",
        });
        let message = serde_json::json!({
            "type": "message",
            "id": "m1",
            "parentId": "root",
            "message": { "role": "user", "content": "hello" },
        });
        {
            let mut file = File::create(&path).unwrap();
            writeln!(file, "{header}").unwrap();
            writeln!(file, "{message}").unwrap();
        }

        append_saved_session_name(&path, "renamed session").unwrap();

        let summary = parse_session_summary(&path, std::time::SystemTime::now()).unwrap();
        assert_eq!(summary.id, "root");
        assert_eq!(summary.name.as_deref(), Some("renamed session"));
        assert_eq!(summary.message_count, 1);

        let _ = fs::remove_dir_all(&dir);
    }

    fn write_session(path: &Path, id: &str, text: &str) {
        let header = serde_json::json!({ "type": "session", "id": id, "cwd": "/tmp" });
        let message = serde_json::json!({
            "type": "message",
            "id": "m1",
            "parentId": id,
            "message": { "role": "user", "content": text },
        });
        let mut file = File::create(path).unwrap();
        writeln!(file, "{header}").unwrap();
        writeln!(file, "{message}").unwrap();
    }

    #[test]
    fn cached_scan_only_reparses_changed_files() {
        let dir = std::env::temp_dir().join(format!("pi-mesh-cache-test-{}", random_hex(8)));
        fs::create_dir_all(dir.join("nested")).unwrap();
        let a = dir.join("a.jsonl");
        let b = dir.join("nested").join("b.jsonl");
        write_session(&a, "a", "first");
        write_session(&b, "b", "second");

        let mut cache = SummaryCache::default();
        assert_eq!(scan_saved_sessions_cached(&dir, 80, &mut cache).len(), 2);
        assert_eq!(cache.parses(), 2);

        // Nothing changed: no file is parsed again.
        assert_eq!(scan_saved_sessions_cached(&dir, 80, &mut cache).len(), 2);
        assert_eq!(cache.parses(), 2);

        // A rename appends to one file, which changes its length (and mtime).
        append_saved_session_name(&a, "renamed").unwrap();
        let sessions = scan_saved_sessions_cached(&dir, 80, &mut cache);
        assert_eq!(cache.parses(), 3);
        let renamed = sessions.iter().find(|s| s.id == "a").unwrap();
        assert_eq!(renamed.name.as_deref(), Some("renamed"));

        // Deleted files drop out of both the result and the cache.
        fs::remove_file(&b).unwrap();
        let sessions = scan_saved_sessions_cached(&dir, 80, &mut cache);
        assert_eq!(sessions.len(), 1);
        assert_eq!(cache.entries.len(), 1);

        let _ = fs::remove_dir_all(&dir);
    }
}
