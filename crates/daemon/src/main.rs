mod config;
mod hub;
mod rpc;
mod server;
mod service;
mod sessions;
mod tailscale;

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use std::future::IntoFuture;
use std::net::SocketAddr;
use std::sync::Arc;
use tracing::{info, warn};

use crate::config::DaemonConfig;
use crate::hub::Hub;
use pi_mesh_proto::PairingPayload;

#[derive(Parser)]
#[command(
    name = "pi-mesh-daemon",
    version,
    about = "Always-on Tailscale daemon for pi--mesh"
)]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// One-shot onboarding: create config, install the boot service, check Tailscale, print a pairing QR
    Setup {
        #[arg(long)]
        port: Option<u16>,
    },
    /// Run the daemon (binds strictly to 127.0.0.1 and configures private Tailscale Serve)
    Serve {
        #[arg(long)]
        port: Option<u16>,
        /// Skip automatic Tailscale Serve setup (loopback only)
        #[arg(long)]
        no_tailscale: bool,
    },
    /// Generate a one-time QR code and pairing link for the running daemon
    Pair {
        #[arg(long)]
        port: Option<u16>,
    },
    /// List paired devices
    Devices,
    /// Revoke a paired device by ID
    Revoke { device_id: String },
    /// Link this daemon to another machine (machine-to-machine pairing)
    Link {
        /// Target URL (e.g. https://host.tailnet.ts.net) or pimesh://pair?... link
        url_or_pimesh_link: String,
        /// Pairing code, when not embedded in the link
        #[arg(long)]
        code: Option<String>,
    },
    /// List machine-to-machine linked peers
    Peers,
    /// Install and start pi-mesh-daemon as a user boot service
    InstallService {
        #[arg(long)]
        port: Option<u16>,
    },
    /// Stop and remove the user boot service
    UninstallService,
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "pi_mesh_daemon=info".into()),
        )
        .init();

    let cli = Cli::parse();

    match cli.command {
        Commands::Setup { port } => run_setup(port).await,
        Commands::Serve { port, no_tailscale } => run_serve(port, no_tailscale).await,
        Commands::Pair { port } => run_pair(port).await,
        Commands::Devices => run_devices(),
        Commands::Revoke { device_id } => run_revoke(&device_id).await,
        Commands::Link {
            url_or_pimesh_link,
            code,
        } => run_link(&url_or_pimesh_link, code.as_deref()).await,
        Commands::Peers => run_peers().await,
        Commands::InstallService { port } => {
            let cfg = DaemonConfig::load_or_create(port)?;
            service::install_service(cfg.port)
        }
        Commands::UninstallService => run_uninstall_service(),
    }
}

/// Guided first run: config, boot service, Tailscale check, then the pairing QR and link.
async fn run_setup(port: Option<u16>) -> Result<()> {
    let cfg = DaemonConfig::load_or_create(port)?;
    println!("\n=== pi--mesh setup ({}) ===\n", cfg.hostname);
    println!("Config: {}", config::config_path().display());

    service::install_service(cfg.port).context("could not install the user boot service")?;

    // Give the boot service a moment to bind loopback and configure Tailscale Serve.
    tokio::time::sleep(std::time::Duration::from_secs(2)).await;

    let mut serve_url: Option<String> = None;
    // Never fall back to `cfg.port`: Serve on the local listener would publish
    // `/tui` and `/api/local/*` to the tailnet.
    if cfg.tailnet_port_collides() {
        warn!(
            "configured tailnetPort {:?} collides with port {}; the daemon listens for Tailscale Serve on {}",
            cfg.tailnet_port,
            cfg.port,
            cfg.tailnet_port().unwrap_or_default()
        );
    }
    let tailnet_port = cfg.tailnet_port().unwrap_or_default();
    match tailscale::serve_status(tailnet_port) {
        tailscale::ServeStatus::Active(url) => {
            println!("Tailscale Serve: active (tailnet only) at {url}");
            serve_url = Some(url);
        }
        tailscale::ServeStatus::NeedsOperator(detail) => {
            println!(
                "Tailscale Serve: this user cannot manage Serve yet, so private HTTPS is off."
            );
            if cfg!(target_os = "linux") {
                println!("Run this once, then run `pi-mesh-daemon setup` again:");
                println!("  sudo tailscale set --operator=$USER");
            } else {
                println!("Run this once, then run `pi-mesh-daemon setup` again:");
                println!("  sudo tailscale set --operator=$(whoami)");
            }
            if !detail.is_empty() {
                println!("Detail: {detail}");
            }
        }
        tailscale::ServeStatus::NotConfigured => {
            println!(
                "Tailscale Serve: not forwarding 127.0.0.1:{tailnet_port} yet. The daemon retries on every start; check with `tailscale serve status`."
            );
        }
        tailscale::ServeStatus::NotInstalled => {
            println!(
                "Tailscale Serve: `tailscale` was not found. Install Tailscale (https://tailscale.com/download) to reach this machine from other devices."
            );
        }
    }

    // Poll loopback until the service answers, then print the pairing QR and link.
    let mut resp = None;
    for _ in 0..20 {
        if let Ok(json) = local_post_pair_code(cfg.port, &cfg.local_agent_token).await {
            resp = Some(json);
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    }
    let Some(resp) = resp else {
        anyhow::bail!(
            "pi-mesh-daemon did not answer on 127.0.0.1:{} after 10 seconds. Run `pi-mesh-daemon serve` in a terminal to see the error.",
            cfg.port
        );
    };

    let code = resp
        .get("code")
        .and_then(|v| v.as_str())
        .context("daemon did not return a pairing code")?
        .to_string();
    let hostname = resp
        .get("hostname")
        .and_then(|v| v.as_str())
        .unwrap_or(&cfg.hostname)
        .to_string();
    let connect_url = serve_url
        .or_else(|| {
            resp.get("tailscaleUrl")
                .and_then(|v| v.as_str())
                .map(str::to_string)
        })
        .unwrap_or_else(|| format!("http://127.0.0.1:{}", cfg.port));

    print_pairing(&hostname, &connect_url, &code);
    println!("Next: open the pi--mesh app, tap Pair Machine and paste the link above.");
    println!("In Pi, run `/mesh` any time for a fresh pairing code.");
    Ok(())
}

async fn run_serve(port: Option<u16>, no_tailscale: bool) -> Result<()> {
    let cfg = DaemonConfig::load_or_create(port)?;
    let bind_port = cfg.port;
    // Record the port this daemon binds so CLI commands and the Pi extension find it.
    cfg.sync_local_token_file()?;
    let use_tailscale = !no_tailscale && cfg.use_tailscale_serve;

    // Strictly bind to loopback so nothing is ever exposed on LAN.
    let addr = SocketAddr::from(([127, 0, 0, 1], bind_port));
    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .with_context(|| format!("failed to bind loopback {addr}"))?;

    // Tailscale Serve gets its own loopback listener that only carries the device
    // endpoints. Serve connects from 127.0.0.1, so a separate port is the only
    // reliable way to keep `/tui` and `/api/local/*` off the tailnet.
    // Older versions forwarded Serve straight to the local port. Drop that route
    // on every start, even with Serve disabled, so `/tui` and `/api/local/*`
    // never stay on the tailnet. Without tailscale installed this is a no-op.
    unpublish_local_port(bind_port);

    let mut tailnet_listener = None;
    let mut ts_url = None;
    if use_tailscale {
        if cfg.tailnet_port_collides() {
            let alternate = cfg.tailnet_port().unwrap_or_default();
            warn!(
                "configured tailnetPort {:?} collides with port {bind_port}; falling back to {alternate} for the tailnet listener",
                cfg.tailnet_port
            );
        }
        match cfg.tailnet_port() {
            Some(tp) if tp != bind_port => {
                let taddr = SocketAddr::from(([127, 0, 0, 1], tp));
                match tokio::net::TcpListener::bind(taddr).await {
                    Ok(l) => {
                        tailnet_listener = Some(l);
                        ts_url = configure_tailscale_serve(tp);
                    }
                    Err(e) => warn!(
                        "could not bind tailnet listener {taddr}: {e}. Tailscale Serve stays off; set `tailnetPort` in config.json to a free port"
                    ),
                }
            }
            _ => warn!("no tailnet port distinct from {bind_port}; Tailscale Serve stays off"),
        }
    }

    let hub = Hub::new(cfg, ts_url.clone());

    info!("pi-mesh-daemon listening on http://{addr} (loopback only)");
    if let Some(ref url) = ts_url {
        info!("Tailscale HTTPS active (tailnet only): {url}");
    } else {
        info!("Tailscale Serve not active; local loopback only");
    }

    let local = axum::serve(listener, server::build_router(Arc::clone(&hub))).into_future();
    match tailnet_listener {
        Some(tl) => {
            info!(
                "tailnet listener on http://{} (device endpoints only)",
                tl.local_addr()?
            );
            let tailnet = axum::serve(tl, server::build_tailnet_router(hub)).into_future();
            tokio::try_join!(local, tailnet)?;
        }
        None => local.await?,
    }
    Ok(())
}

/// Stop Tailscale Serve from forwarding to the local port (with `/tui` and
/// `/api/local/*`).
fn unpublish_local_port(local_port: u16) {
    match tailscale::remove_tailscale_serve(&[local_port]) {
        Ok(tailscale::RemoveServeOutcome::NotInstalled) => {}
        Ok(tailscale::RemoveServeOutcome::Done { removed, errors }) => {
            if !removed.is_empty() {
                info!(
                    "stopped publishing local port {local_port} through Tailscale Serve ({})",
                    removed.join(", ")
                );
            }
            for e in errors {
                warn!(
                    "could not stop Tailscale Serve handler {e}; it may still publish local port {local_port}"
                );
            }
        }
        Err(e) => {
            warn!("could not check whether Tailscale Serve publishes local port {local_port}: {e}")
        }
    }
}

/// Point Tailscale Serve at the device-only tailnet listener.
fn configure_tailscale_serve(tailnet_port: u16) -> Option<String> {
    match tailscale::ensure_tailscale_serve(tailnet_port) {
        Ok(url) => url,
        Err(e) => {
            warn!("Tailscale Serve setup skipped: {e}");
            None
        }
    }
}

/// Remove the boot service, then every Tailscale Serve listener that forwards to
/// the daemon's ports, so a later process on those ports is not exposed.
fn run_uninstall_service() -> Result<()> {
    service::uninstall_service()?;
    let ports: Vec<u16> = if config::config_path().exists() {
        let cfg = DaemonConfig::load_or_create(None)?;
        [Some(cfg.port), cfg.tailnet_port()]
            .into_iter()
            .flatten()
            .collect()
    } else {
        vec![7891, 7892]
    };
    match tailscale::remove_tailscale_serve(&ports) {
        Ok(tailscale::RemoveServeOutcome::NotInstalled) => {
            println!("Tailscale is not installed; nothing to remove from Tailscale Serve.");
        }
        Ok(tailscale::RemoveServeOutcome::Done { removed, errors }) => {
            if !removed.is_empty() {
                println!("Removed Tailscale Serve for {}", removed.join(", "));
            }
            if errors.is_empty() {
                if removed.is_empty() {
                    println!("Tailscale Serve: nothing forwards to the daemon ports");
                }
            } else {
                for e in &errors {
                    println!("Could not remove a Tailscale Serve handler: {e}");
                }
                println!(
                    "Check `tailscale serve status` and turn the remaining listeners off, for example `tailscale serve --https=443 --set-path=/ off`."
                );
            }
        }
        Err(e) => {
            println!("Could not remove Tailscale Serve automatically: {e}");
            println!(
                "Check `tailscale serve status` and turn off any listener forwarding to 127.0.0.1:{}, for example `tailscale serve --https=443 --set-path=/ off`.",
                ports
                    .iter()
                    .map(u16::to_string)
                    .collect::<Vec<_>>()
                    .join(" or 127.0.0.1:")
            );
        }
    }
    Ok(())
}

async fn run_pair(port: Option<u16>) -> Result<()> {
    let cfg = DaemonConfig::load_or_create(port)?;
    let p = port.unwrap_or_else(|| cfg.daemon_port());
    let url = format!("http://127.0.0.1:{p}/api/local/pair-code");

    // Minimal HTTP POST over TCP without pulling reqwest into daemon.
    let resp = local_post_pair_code(p, &cfg.local_agent_token)
        .await
        .with_context(|| {
            format!(
                "could not reach running pi-mesh-daemon at {url}. Start it first with `pi-mesh-daemon serve`"
            )
        })?;

    let code = resp
        .get("code")
        .and_then(|v| v.as_str())
        .context("missing code in daemon response")?
        .to_string();
    let hostname = resp
        .get("hostname")
        .and_then(|v| v.as_str())
        .unwrap_or(&cfg.hostname)
        .to_string();
    let connect_url = resp
        .get("tailscaleUrl")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .unwrap_or_else(|| format!("http://127.0.0.1:{p}"));

    print_pairing(&hostname, &connect_url, &code);
    Ok(())
}

/// Render the pairing QR code plus the copy-paste details every client needs.
fn print_pairing(hostname: &str, connect_url: &str, code: &str) {
    let payload = PairingPayload {
        url: connect_url.to_string(),
        code: code.to_string(),
        hostname: hostname.to_string(),
    };
    let link = format!("pimesh://pair?url={connect_url}&code={code}&host={hostname}");

    println!("\n=== pi--mesh pairing ({hostname}) ===\n");
    if let Ok(payload_json) = serde_json::to_string(&payload) {
        if let Some(rendered) = crate::server::render_pair_qr(&payload_json) {
            println!("{rendered}\n");
        }
    }
    println!("URL:  {connect_url}");
    println!("Code: {code}  (expires in 10 minutes)");
    println!("Link: {link}\n");
}

async fn local_post_pair_code(port: u16, token: &str) -> Result<serde_json::Value> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port)).await?;
    let req = format!(
        "POST /api/local/pair-code HTTP/1.1\r\n\
Host: 127.0.0.1:{port}\r\n\
Authorization: Bearer {token}\r\n\
Content-Length: 0\r\n\
Connection: close\r\n\r\n"
    );
    stream.write_all(req.as_bytes()).await?;
    let mut buf = Vec::new();
    stream.read_to_end(&mut buf).await?;
    let raw = String::from_utf8_lossy(&buf);
    let (_, body) = raw
        .split_once("\r\n\r\n")
        .context("malformed HTTP response from local daemon")?;
    Ok(serde_json::from_str(body.trim())?)
}

/// Accept either a full pimesh://pair?... link or a plain daemon URL plus an
/// explicit --code.
fn parse_pair_target(input: &str, code: Option<&str>) -> Result<(String, String)> {
    let trimmed = input.trim();
    if let Some(rest) = trimmed.strip_prefix("pimesh://") {
        let query = rest.split_once('?').map(|(_, q)| q).unwrap_or("");
        let mut url: Option<String> = None;
        let mut link_code: Option<String> = None;
        for pair in query.split('&') {
            let Some((key, value)) = pair.split_once('=') else {
                continue;
            };
            let value = percent_decode(value);
            match key {
                "url" => url = Some(value),
                "code" => link_code = Some(value),
                _ => {}
            }
        }
        let url = url.context("pairing link is missing its url")?;
        let code = link_code
            .or_else(|| code.map(str::to_string))
            .context("pairing link is missing its code (pass --code)")?;
        return Ok((url.trim_end_matches('/').to_string(), code));
    }

    if !(trimmed.starts_with("http://") || trimmed.starts_with("https://")) {
        anyhow::bail!("expected an https:// URL or a pimesh://pair?... link, got {trimmed}");
    }
    let code = code
        .map(str::trim)
        .filter(|c| !c.is_empty())
        .context("a pairing code is required (pass --code)")?;
    Ok((trimmed.trim_end_matches('/').to_string(), code.to_string()))
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push(hi * 16 + lo);
                i += 3;
                continue;
            }
        }
        out.push(if bytes[i] == b'+' { b' ' } else { bytes[i] });
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

async fn run_link(input: &str, code: Option<&str>) -> Result<()> {
    let cfg = DaemonConfig::load_or_create(None)?;
    let (url, code) = parse_pair_target(input, code)?;
    let endpoint = format!("http://127.0.0.1:{}/api/peers/link", cfg.daemon_port());

    let resp = reqwest::Client::new()
        .post(&endpoint)
        .bearer_auth(&cfg.local_agent_token)
        .json(&serde_json::json!({ "url": url, "code": code }))
        .send()
        .await
        .with_context(|| {
            format!(
                "could not reach running pi-mesh-daemon at {endpoint}. Start it first with: pi-mesh-daemon serve"
            )
        })?;

    let status = resp.status();
    let body: serde_json::Value = resp.json().await.unwrap_or_default();
    if !status.is_success() {
        let detail = body
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap_or("unknown error");
        anyhow::bail!("pairing failed ({status}): {detail}");
    }

    let peer = body.get("peer").cloned().unwrap_or_default();
    let hostname = peer
        .get("hostname")
        .and_then(|v| v.as_str())
        .unwrap_or(&url);
    let machine_id = peer
        .get("machineId")
        .and_then(|v| v.as_str())
        .unwrap_or("unknown");
    println!("Linked with {hostname} ({machine_id}) at {url}");
    Ok(())
}

async fn run_peers() -> Result<()> {
    let cfg = DaemonConfig::load_or_create(None)?;
    let endpoint = format!("http://127.0.0.1:{}/api/peers", cfg.daemon_port());

    let remote = reqwest::Client::new()
        .get(&endpoint)
        .bearer_auth(&cfg.local_agent_token)
        .send()
        .await
        .ok()
        .filter(|r| r.status().is_success());

    let peers: Vec<pi_mesh_proto::LinkedPeer> = match remote {
        Some(resp) => {
            let body: serde_json::Value = resp.json().await.unwrap_or_default();
            serde_json::from_value(body.get("peers").cloned().unwrap_or_default())
                .unwrap_or_default()
        }
        None => cfg.linked_peers.iter().map(|p| p.public()).collect(),
    };

    if peers.is_empty() {
        println!("No linked peers.");
        return Ok(());
    }
    for p in peers {
        println!(
            "{}  {}  {}  {}  (linked {})",
            p.machine_id, p.hostname, p.url, p.os, p.linked_at
        );
    }
    Ok(())
}

fn run_devices() -> Result<()> {
    let cfg = DaemonConfig::load_or_create(None)?;
    if cfg.paired_devices.is_empty() {
        println!("No paired devices.");
        return Ok(());
    }
    for d in &cfg.paired_devices {
        println!(
            "{}  {}  (paired {})",
            d.device_id, d.device_name, d.created_at
        );
    }
    Ok(())
}

/// Revoke through the running daemon so its in-memory config changes and the
/// device's sockets close. Editing config.json behind a running daemon does not
/// work: the daemon keeps accepting the token and its next save restores it.
async fn run_revoke(device_id: &str) -> Result<()> {
    let mut cfg = DaemonConfig::load_or_create(None)?;
    let endpoint = format!(
        "http://127.0.0.1:{}/api/local/devices/{}",
        cfg.daemon_port(),
        percent_encode_path(device_id)
    );
    let resp = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(10))
        .build()?
        .delete(&endpoint)
        .bearer_auth(&cfg.local_agent_token)
        .send()
        .await;

    match resp {
        Ok(r) => {
            let status = r.status();
            let body: serde_json::Value = r.json().await.unwrap_or_default();
            let error = body
                .get("error")
                .and_then(|v| v.as_str())
                .map(str::to_string);
            if status.is_success() {
                println!("Revoked device {device_id}");
            } else if status == reqwest::StatusCode::NOT_FOUND && error.is_some() {
                println!("Device {device_id} not found");
            } else if status == reqwest::StatusCode::NOT_FOUND {
                // An older daemon without the revoke endpoint. Edit the file and
                // tell the user to restart, otherwise the old daemon undoes it.
                if cfg.revoke_device(device_id)? {
                    println!(
                        "Revoked device {device_id} in config.json. The running daemon is too old to apply it live: restart pi-mesh-daemon now, before pairing or linking anything."
                    );
                } else {
                    println!("Device {device_id} not found");
                }
            } else {
                anyhow::bail!(
                    "daemon refused the revoke ({status}): {}",
                    error.unwrap_or_else(|| "unknown error".to_string())
                );
            }
        }
        Err(e) if e.is_connect() => {
            // No daemon answered, so the file is most likely the only copy of the
            // config. A daemon we could not find would undo the edit on its next
            // save, so say so.
            if cfg.revoke_device(device_id)? {
                println!(
                    "Revoked device {device_id} in config.json (no daemon answered at {endpoint}). If pi-mesh-daemon is running, restart it now so the device is locked out."
                );
            } else {
                println!("Device {device_id} not found");
            }
        }
        Err(e) => {
            return Err(e).with_context(|| format!("could not reach pi-mesh-daemon at {endpoint}"));
        }
    }
    Ok(())
}

fn percent_encode_path(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}
