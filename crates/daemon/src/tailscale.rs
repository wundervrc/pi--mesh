use anyhow::{Context, Result};
use serde_json::Value;
use std::process::Command;

const SERVE_PORTS: [u16; 3] = [443, 8443, 10000];

/// Result of checking whether private Tailscale Serve already forwards the loopback port.
#[derive(Debug)]
pub enum ServeStatus {
    /// Serve is configured and private (tailnet only), with its canonical HTTPS URL.
    Active(String),
    /// Serve is not forwarding the daemon port yet.
    NotConfigured,
    /// The `tailscale` command was refused because this user is not the operator.
    NeedsOperator(String),
    /// The Tailscale CLI could not be found.
    NotInstalled,
}

/// Read-only check of the current Serve configuration, used by `pi-mesh-daemon setup`.
pub fn serve_status(port: u16) -> ServeStatus {
    let Some(bin) = find_tailscale_bin() else {
        return ServeStatus::NotInstalled;
    };
    let Ok(out) = Command::new(&bin)
        .args(["serve", "status", "--json"])
        .output()
    else {
        return ServeStatus::NotInstalled;
    };
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return if is_operator_error(&stderr) {
            ServeStatus::NeedsOperator(stderr)
        } else {
            ServeStatus::NotConfigured
        };
    }
    match serde_json::from_slice::<Value>(&out.stdout) {
        Ok(json) => match find_existing_serve_url(&json, port) {
            Some(url) => ServeStatus::Active(url),
            None => ServeStatus::NotConfigured,
        },
        Err(_) => ServeStatus::NotConfigured,
    }
}

fn is_operator_error(stderr: &str) -> bool {
    let lower = stderr.to_lowercase();
    lower.contains("access denied")
        || lower.contains("operator")
        || lower.contains("permission denied")
}

fn find_tailscale_bin() -> Option<String> {
    #[cfg(target_os = "macos")]
    let candidates = [
        "tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ];
    #[cfg(target_os = "windows")]
    let candidates = [
        "tailscale.exe",
        "tailscale",
        r"C:\Program Files\Tailscale\tailscale.exe",
    ];
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    let candidates = [
        "tailscale",
        "/usr/bin/tailscale",
        "/usr/local/bin/tailscale",
    ];

    for bin in candidates {
        if Command::new(bin).arg("version").output().is_ok() {
            return Some(bin.to_string());
        }
    }
    None
}

/// Returns the private Tailscale HTTPS URL forwarding to `port` if already configured,
/// or configures `tailscale serve --bg --https=<p> http://127.0.0.1:<port>` (never Funnel).
pub fn ensure_tailscale_serve(port: u16) -> Result<Option<String>> {
    let Some(bin) = find_tailscale_bin() else {
        return Ok(None);
    };

    // Check existing serve status first.
    if let Ok(out) = Command::new(&bin)
        .args(["serve", "status", "--json"])
        .output()
    {
        if out.status.success() {
            if let Ok(json) = serde_json::from_slice::<Value>(&out.stdout) {
                if let Some(url) = find_existing_serve_url(&json, port) {
                    return Ok(Some(url));
                }
            }
        }
    }

    // Try configuring private tailnet-only HTTPS serve on 443, 8443 or 10000.
    let target = format!("http://127.0.0.1:{port}");
    for https_port in SERVE_PORTS {
        let flag = format!("--https={https_port}");
        let out = Command::new(&bin)
            .args(["serve", "--bg", &flag, &target])
            .output()
            .with_context(|| format!("failed invoking {bin} serve"))?;
        if out.status.success() {
            // Re-read status to get the canonical *.ts.net URL.
            if let Ok(status_out) = Command::new(&bin)
                .args(["serve", "status", "--json"])
                .output()
            {
                if let Ok(json) = serde_json::from_slice::<Value>(&status_out.stdout) {
                    if let Some(url) = find_existing_serve_url(&json, port) {
                        return Ok(Some(url));
                    }
                }
            }
        } else {
            let stderr = String::from_utf8_lossy(&out.stderr);
            if is_operator_error(&stderr) {
                anyhow::bail!(
                    "Tailscale permission error: run `sudo tailscale set --operator=$USER` once on Linux, then retry.\nDetail: {}",
                    stderr.trim()
                );
            }
        }
    }

    Ok(None)
}

fn find_existing_serve_url(status: &Value, port: u16) -> Option<String> {
    let web = status.get("Web")?.as_object()?;
    let tcp = status.get("TCP").and_then(|v| v.as_object());
    let needle_1 = format!("http://127.0.0.1:{port}");
    let needle_2 = format!("http://localhost:{port}");

    for (host_port, cfg) in web {
        let proxy = cfg
            .get("Handlers")
            .and_then(|h| h.get("/"))
            .and_then(|r| r.get("Proxy"))
            .and_then(|p| p.as_str())?;
        if proxy != needle_1 && proxy != needle_2 && proxy != port.to_string() {
            continue;
        }
        let (host, p) = host_port.rsplit_once(':')?;
        let is_https = tcp
            .and_then(|t| t.get(p))
            .and_then(|entry| entry.get("HTTPS"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        if !is_https {
            continue;
        }
        return Some(if p == "443" {
            format!("https://{host}")
        } else {
            format!("https://{host}:{p}")
        });
    }
    None
}
