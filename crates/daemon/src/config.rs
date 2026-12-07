use anyhow::{Context, Result};
use chrono::Utc;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use uuid::Uuid;

use pi_mesh_proto::{DEFAULT_PORT, LinkedPeer};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairedDevice {
    pub device_id: String,
    pub device_name: String,
    pub token_hash: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonConfig {
    pub machine_id: String,
    pub hostname: String,
    pub port: u16,
    /// Shared secret used only on 127.0.0.1 by the local Pi TUI bridge extension.
    pub local_agent_token: String,
    #[serde(default = "default_true")]
    pub use_tailscale_serve: bool,
    #[serde(default)]
    pub pi_binary: Option<String>,
    #[serde(default)]
    pub paired_devices: Vec<PairedDevice>,
    /// Machine-to-machine peers. Entries include the peer's device token, so this
    /// list must never be returned as-is over HTTP; use LinkedPeerEntry::public.
    #[serde(default)]
    pub linked_peers: Vec<LinkedPeerEntry>,
    /// Minutes an idle RPC session may sit untouched before the daemon stops it so
    /// it falls back into `Saved Sessions`. `0` disables the sweep.
    #[serde(
        default = "default_rpc_idle_timeout_minutes",
        rename = "rpc_idle_timeout_minutes"
    )]
    pub rpc_idle_timeout_minutes: u64,
}

/// Stored form of a linked peer, including the bearer token used to reach it.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkedPeerEntry {
    pub machine_id: String,
    pub hostname: String,
    pub url: String,
    pub os: String,
    pub linked_at: String,
    pub device_token: String,
}

impl LinkedPeerEntry {
    /// Strip the device token before handing the peer to clients.
    pub fn public(&self) -> LinkedPeer {
        LinkedPeer {
            machine_id: self.machine_id.clone(),
            hostname: self.hostname.clone(),
            url: self.url.clone(),
            os: self.os.clone(),
            linked_at: self.linked_at.clone(),
        }
    }
}

fn default_true() -> bool {
    true
}

fn default_rpc_idle_timeout_minutes() -> u64 {
    30
}

#[derive(Debug, Clone)]
pub struct PendingPairing {
    pub code: String,
    pub expires_at: chrono::DateTime<Utc>,
}

pub fn pi_agent_dir() -> PathBuf {
    if let Ok(custom) = std::env::var("PI_CODING_AGENT_DIR") {
        if !custom.trim().is_empty() {
            return PathBuf::from(custom);
        }
    }
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".pi")
        .join("agent")
}

pub fn mesh_dir() -> PathBuf {
    pi_agent_dir().join("pi-mesh")
}

pub fn config_path() -> PathBuf {
    mesh_dir().join("config.json")
}

pub fn local_token_path() -> PathBuf {
    mesh_dir().join("agent-token")
}

pub fn sessions_dir() -> PathBuf {
    if let Ok(custom) = std::env::var("PI_CODING_AGENT_SESSION_DIR") {
        if !custom.trim().is_empty() {
            return PathBuf::from(custom);
        }
    }
    pi_agent_dir().join("sessions")
}

pub fn random_hex(bytes: usize) -> String {
    let mut buf = vec![0u8; bytes];
    rand::rng().fill_bytes(&mut buf);
    hex::encode(buf)
}

pub fn hash_token(token: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(token.as_bytes());
    hex::encode(hasher.finalize())
}

fn write_restricted(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(path, content)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    }
    Ok(())
}

impl DaemonConfig {
    pub fn load_or_create(port_override: Option<u16>) -> Result<Self> {
        let path = config_path();
        if path.exists() {
            let raw = fs::read_to_string(&path)
                .with_context(|| format!("failed reading {}", path.display()))?;
            let mut cfg: DaemonConfig = serde_json::from_str(&raw)
                .with_context(|| format!("failed parsing {}", path.display()))?;
            if let Some(p) = port_override {
                cfg.port = p;
            }
            cfg.sync_local_token_file()?;
            return Ok(cfg);
        }

        let host = hostname::get()
            .ok()
            .and_then(|h| h.into_string().ok())
            .unwrap_or_else(|| "pi-host".to_string());

        let cfg = DaemonConfig {
            machine_id: Uuid::new_v4().to_string(),
            hostname: host,
            port: port_override.unwrap_or(DEFAULT_PORT),
            local_agent_token: random_hex(32),
            use_tailscale_serve: true,
            pi_binary: None,
            paired_devices: Vec::new(),
            linked_peers: Vec::new(),
            rpc_idle_timeout_minutes: default_rpc_idle_timeout_minutes(),
        };
        cfg.save()?;
        cfg.sync_local_token_file()?;
        Ok(cfg)
    }

    pub fn save(&self) -> Result<()> {
        let json = serde_json::to_string_pretty(self)?;
        write_restricted(&config_path(), &json)
    }

    pub fn sync_local_token_file(&self) -> Result<()> {
        let meta = serde_json::json!({
            "port": self.port,
            "token": self.local_agent_token,
        });
        write_restricted(&local_token_path(), &serde_json::to_string_pretty(&meta)?)
    }

    pub fn verify_device_token(&self, token: &str) -> Option<&PairedDevice> {
        let h = hash_token(token);
        self.paired_devices.iter().find(|d| d.token_hash == h)
    }

    pub fn add_device(&mut self, device_name: String) -> Result<(PairedDevice, String)> {
        let raw_token = random_hex(32);
        let device = PairedDevice {
            device_id: Uuid::new_v4().to_string(),
            device_name,
            token_hash: hash_token(&raw_token),
            created_at: Utc::now().to_rfc3339(),
        };
        self.paired_devices.push(device.clone());
        self.save()?;
        Ok((device, raw_token))
    }

    pub fn revoke_device(&mut self, device_id: &str) -> Result<bool> {
        let before = self.paired_devices.len();
        self.paired_devices.retain(|d| d.device_id != device_id);
        let removed = self.paired_devices.len() < before;
        if removed {
            self.save()?;
        }
        Ok(removed)
    }

    /// Insert or replace a linked peer (keyed by machine_id) and persist the config.
    pub fn add_linked_peer(&mut self, peer: LinkedPeerEntry) -> Result<()> {
        self.linked_peers
            .retain(|p| p.machine_id != peer.machine_id);
        self.linked_peers.push(peer);
        self.save()
    }

    pub fn remove_linked_peer(&mut self, machine_id: &str) -> Result<bool> {
        let before = self.linked_peers.len();
        self.linked_peers.retain(|p| p.machine_id != machine_id);
        let removed = self.linked_peers.len() < before;
        if removed {
            self.save()?;
        }
        Ok(removed)
    }
}

pub fn resolve_pi_binary(configured: Option<&str>) -> String {
    if let Some(bin) = configured {
        if !bin.trim().is_empty() {
            return bin.to_string();
        }
    }
    if let Ok(env_bin) = std::env::var("PI_MESH_PI_BIN") {
        if !env_bin.trim().is_empty() {
            return env_bin;
        }
    }
    // Check common install locations if PATH is minimal (e.g. systemd/launchd/Windows Task).
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Some(home) = dirs::home_dir() {
        #[cfg(windows)]
        {
            candidates.push(home.join("scoop").join("shims").join("pi.cmd"));
            candidates.push(home.join("scoop").join("shims").join("pi.exe"));
            candidates.push(home.join(".pi").join("agent").join("bin").join("pi.cmd"));
            candidates.push(
                home.join("AppData")
                    .join("Roaming")
                    .join("npm")
                    .join("pi.cmd"),
            );
        }
        #[cfg(not(windows))]
        {
            candidates.push(home.join(".pi").join("agent").join("bin").join("pi"));
            candidates.push(home.join(".local").join("bin").join("pi"));
            candidates.push(PathBuf::from("/opt/homebrew/bin/pi"));
            candidates.push(PathBuf::from("/usr/local/bin/pi"));
        }
    }
    for c in candidates {
        if c.exists() {
            return c.to_string_lossy().to_string();
        }
    }
    "pi".to_string()
}

pub fn build_pi_env() -> HashMap<String, String> {
    // The PATH tweak below compiles out on Windows, so `env` is returned unmodified there.
    #[allow(unused_mut)]
    let mut env: HashMap<String, String> = std::env::vars().collect();
    // Ensure common user binary dirs are on PATH under systemd/launchd.
    #[cfg(not(windows))]
    if let Some(home) = dirs::home_dir() {
        let extra = [
            home.join(".pi/agent/bin"),
            home.join(".local/bin"),
            PathBuf::from("/opt/homebrew/bin"),
            PathBuf::from("/usr/local/bin"),
        ];
        let existing = env.get("PATH").cloned().unwrap_or_default();
        let mut parts: Vec<String> = extra
            .into_iter()
            .filter(|p| p.exists())
            .map(|p| p.to_string_lossy().to_string())
            .collect();
        if !existing.is_empty() {
            parts.push(existing);
        }
        env.insert("PATH".to_string(), parts.join(":"));
    }
    env
}
