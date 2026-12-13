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
    /// Loopback port of the device-only listener that Tailscale Serve publishes.
    /// Defaults to `port + 1`. The main `port` (with `/tui` and `/api/local/*`) is
    /// never published.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tailnet_port: Option<u16>,
    /// Where `save()` writes. `None` means the default `config_path()`; tests point
    /// it at a scratch file so they never touch the real config.
    #[serde(skip)]
    pub save_path: Option<PathBuf>,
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

/// `(port, token)` from an agent-token file, if it parses.
fn read_token_file(path: &Path) -> Option<(u16, String)> {
    let raw = fs::read_to_string(path).ok()?;
    let v: serde_json::Value = serde_json::from_str(&raw).ok()?;
    let port = u16::try_from(v.get("port")?.as_u64()?).ok()?;
    let token = v.get("token")?.as_str()?.to_string();
    Some((port, token))
}

/// The port in the agent-token file at `path`, when its token is `token`.
fn daemon_port_from(path: &Path, token: &str) -> Option<u16> {
    read_token_file(path)
        .filter(|(_, t)| t == token)
        .map(|(p, _)| p)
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

/// Force an existing directory to mode 0700. A `pi-mesh` directory left behind
/// with 0755 (an older install, a manual `mkdir`) must not stay world-readable
/// just because it predates this code.
#[cfg(unix)]
pub(crate) fn tighten_dir_mode(dir: &Path) {
    use std::os::unix::fs::PermissionsExt;
    if let Ok(meta) = fs::metadata(dir) {
        if meta.permissions().mode() & 0o777 != 0o700 {
            let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
        }
    }
}

/// Write `content` to `path` atomically with owner-only permissions.
///
/// The data goes to a temp file in the same directory that is created with mode
/// 0600 from the start (so it is never world-readable), is fsynced, and then
/// renamed over the target. A crash mid-write leaves the old file intact. The
/// parent directory is tightened to 0700 and fsynced after the rename.
pub(crate) fn write_restricted(path: &Path, content: &str) -> Result<()> {
    use std::io::Write;

    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    if !parent.exists() {
        if let Some(grandparent) = parent.parent() {
            fs::create_dir_all(grandparent)?;
        }
        let mut builder = fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        match builder.create(parent) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e.into()),
        }
    }
    #[cfg(unix)]
    tighten_dir_mode(parent);

    let file_name = path
        .file_name()
        .context("config path has no file name")?
        .to_string_lossy();
    let tmp = parent.join(format!(".{file_name}.tmp-{}", random_hex(6)));

    let mut opts = fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let result = (|| -> Result<()> {
        let mut f = opts
            .open(&tmp)
            .with_context(|| format!("failed creating {}", tmp.display()))?;
        f.write_all(content.as_bytes())?;
        f.sync_all()?;
        drop(f);
        fs::rename(&tmp, path).with_context(|| format!("failed replacing {}", path.display()))?;
        // The rename itself is only durable once the directory entry is on disk.
        #[cfg(unix)]
        if let Ok(dir) = fs::File::open(parent) {
            let _ = dir.sync_all();
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

impl DaemonConfig {
    pub fn load_or_create(port_override: Option<u16>) -> Result<Self> {
        let path = config_path();
        if path.exists() {
            let raw = fs::read_to_string(&path)
                .with_context(|| format!("failed reading {}", path.display()))?;
            let mut cfg: DaemonConfig = serde_json::from_str(&raw)
                .with_context(|| format!("failed parsing {}", path.display()))?;
            // The token file carries the port the running daemon bound. A plain
            // CLI command (no port given) must not reset it to config.json's
            // port, or it hides a daemon started with `--port`.
            let file_token = read_token_file(&local_token_path()).map(|(_, t)| t);
            if let Some(p) = port_override {
                cfg.port = p;
                cfg.sync_local_token_file()?;
            } else if file_token.as_deref() != Some(cfg.local_agent_token.as_str()) {
                cfg.sync_local_token_file()?;
            }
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
            tailnet_port: None,
            save_path: None,
        };
        cfg.save()?;
        cfg.sync_local_token_file()?;
        Ok(cfg)
    }

    /// Port of the device-only listener behind Tailscale Serve. Always distinct
    /// from `port`, so Serve never publishes the local listener (`/tui`,
    /// `/api/local/*`): a configured `tailnetPort` is used unless it is unset,
    /// zero, or collides with `port`; otherwise `port + 1` (or `port - 1` when
    /// that overflows) is used. Zero is filtered out, so this is always `Some`.
    pub fn tailnet_port(&self) -> Option<u16> {
        match self.tailnet_port {
            Some(tp) if tp != 0 && tp != self.port => Some(tp),
            _ => self
                .port
                .checked_add(1)
                .or_else(|| self.port.checked_sub(1)),
        }
    }

    /// True when a `tailnetPort` is configured but unusable (collides with `port`
    /// or is zero), so `tailnet_port()` uses the alternate port instead.
    pub fn tailnet_port_collides(&self) -> bool {
        matches!(self.tailnet_port, Some(tp) if tp == 0 || tp == self.port)
    }

    pub fn save(&self) -> Result<()> {
        let json = serde_json::to_string_pretty(self)?;
        let path = self.save_path.clone().unwrap_or_else(config_path);
        write_restricted(&path, &json)
    }

    pub fn sync_local_token_file(&self) -> Result<()> {
        let meta = serde_json::json!({
            "port": self.port,
            "token": self.local_agent_token,
        });
        write_restricted(&local_token_path(), &serde_json::to_string_pretty(&meta)?)
    }

    /// Port of the running daemon as it recorded it in the agent-token file,
    /// falling back to `port` when the file is missing or belongs to another
    /// config. The daemon may run with `--port` while config.json keeps another.
    pub fn daemon_port(&self) -> u16 {
        daemon_port_from(&local_token_path(), &self.local_agent_token).unwrap_or(self.port)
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn write_restricted_is_atomic_and_owner_only() {
        let dir = std::env::temp_dir()
            .join(format!("pi-mesh-write-test-{}", random_hex(8)))
            .join("pi-mesh");
        let path = dir.join("config.json");
        write_restricted(&path, "first").unwrap();
        write_restricted(&path, "second").unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "second");

        // No temp files left behind.
        let leftovers: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .filter(|e| e.file_name() != "config.json")
            .collect();
        assert!(leftovers.is_empty());

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
            let dir_mode = fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
            assert_eq!(dir_mode, 0o700);
        }
        let _ = fs::remove_dir_all(dir.parent().unwrap());
    }

    #[test]
    fn tailnet_port_defaults_above_the_local_port() {
        let mut cfg: DaemonConfig = serde_json::from_value(serde_json::json!({
            "machineId": "m",
            "hostname": "h",
            "port": 7891,
            "localAgentToken": "t",
        }))
        .unwrap();
        assert_eq!(cfg.tailnet_port(), Some(7892));
        assert!(!cfg.tailnet_port_collides());
        // Unset stays out of the saved file.
        assert!(!serde_json::to_string(&cfg).unwrap().contains("tailnetPort"));

        // An explicit, distinct port wins.
        cfg.tailnet_port = Some(9000);
        assert_eq!(cfg.tailnet_port(), Some(9000));
        assert!(!cfg.tailnet_port_collides());

        // A configured port that collides with the local one falls back above it.
        cfg.tailnet_port = Some(7891);
        assert_eq!(cfg.tailnet_port(), Some(7892));
        assert!(cfg.tailnet_port_collides());

        // Zero means "unset", not port 0.
        cfg.tailnet_port = Some(0);
        assert_eq!(cfg.tailnet_port(), Some(7892));
        assert!(cfg.tailnet_port_collides());

        // A local port at the top of the range falls back below it.
        cfg.tailnet_port = None;
        cfg.port = u16::MAX;
        assert_eq!(cfg.tailnet_port(), Some(u16::MAX - 1));
        assert!(!cfg.tailnet_port_collides());
    }

    /// A pre-existing world-readable config directory is tightened on write.
    #[cfg(unix)]
    #[test]
    fn write_restricted_tightens_an_existing_parent() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("pi-mesh-tighten-test-{}", random_hex(8)));
        let dir = root.join("pi-mesh");
        fs::create_dir_all(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(
            fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
            0o755
        );

        let path = dir.join("config.json");
        write_restricted(&path, "secret").unwrap();

        let file_mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(file_mode, 0o600);
        let dir_mode = fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
        assert_eq!(dir_mode, 0o700);

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn daemon_port_comes_from_a_matching_token_file() {
        let dir = std::env::temp_dir().join(format!("pi-mesh-port-test-{}", random_hex(8)));
        let path = dir.join("agent-token");
        assert_eq!(daemon_port_from(&path, "tok"), None);

        write_restricted(&path, r#"{"port": 9123, "token": "tok"}"#).unwrap();
        assert_eq!(daemon_port_from(&path, "tok"), Some(9123));
        // A file written for another config is not trusted.
        assert_eq!(daemon_port_from(&path, "other"), None);

        write_restricted(&path, r#"{"port": 70000, "token": "tok"}"#).unwrap();
        assert_eq!(daemon_port_from(&path, "tok"), None);
        write_restricted(&path, "not json").unwrap();
        assert_eq!(daemon_port_from(&path, "tok"), None);
        let _ = fs::remove_dir_all(&dir);
    }
}
