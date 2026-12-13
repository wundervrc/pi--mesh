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

/// True when a Serve proxy target points at the daemon's loopback `port`.
fn proxies_to(proxy: &str, port: u16) -> bool {
    proxy == format!("http://127.0.0.1:{port}")
        || proxy == format!("http://localhost:{port}")
        || proxy == port.to_string()
}

/// One Serve web handler that forwards to a given loopback port.
#[derive(Debug, PartialEq, Eq)]
struct ServeEntry {
    host: String,
    port: String,
    https: bool,
    /// Mount path of the handler on that listener, such as `/`.
    path: String,
}

/// Every Serve web handler (any mount path) that proxies to `port`.
fn serve_handlers_for(status: &Value, port: u16) -> Vec<ServeEntry> {
    let Some(web) = status.get("Web").and_then(|w| w.as_object()) else {
        return Vec::new();
    };
    let tcp = status.get("TCP").and_then(|v| v.as_object());
    let mut out = Vec::new();
    for (host_port, cfg) in web {
        let Some((host, p)) = host_port.rsplit_once(':') else {
            continue;
        };
        let Some(handlers) = cfg.get("Handlers").and_then(|h| h.as_object()) else {
            continue;
        };
        let https = tcp
            .and_then(|t| t.get(p))
            .and_then(|entry| entry.get("HTTPS"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        for (path, handler) in handlers {
            // Handlers of another kind (files, text) are never ours.
            let Some(proxy) = handler.get("Proxy").and_then(|p| p.as_str()) else {
                continue;
            };
            if !proxies_to(proxy, port) {
                continue;
            }
            out.push(ServeEntry {
                host: host.to_string(),
                port: p.to_string(),
                https,
                path: path.clone(),
            });
        }
    }
    out.sort_by(|a, b| (&a.port, &a.path).cmp(&(&b.port, &b.path)));
    out
}

/// Every Serve web listener whose `/` handler proxies to `port`.
fn serve_entries_for(status: &Value, port: u16) -> Vec<ServeEntry> {
    serve_handlers_for(status, port)
        .into_iter()
        .filter(|e| e.path == "/")
        .collect()
}

/// Arguments that turn off just this handler. `--set-path` keeps any other
/// handler on the same listener; a bare `--https=<p> off` drops all of them.
fn serve_off_args(entry: &ServeEntry) -> Vec<String> {
    let listener = if entry.https {
        format!("--https={}", entry.port)
    } else {
        format!("--http={}", entry.port)
    };
    vec![
        "serve".to_string(),
        listener,
        format!("--set-path={}", entry.path),
        "off".to_string(),
    ]
}

fn find_existing_serve_url(status: &Value, port: u16) -> Option<String> {
    serve_entries_for(status, port)
        .into_iter()
        .find(|e| e.https)
        .map(|e| {
            if e.port == "443" {
                format!("https://{}", e.host)
            } else {
                format!("https://{}:{}", e.host, e.port)
            }
        })
}

/// Outcome of removing the Serve handlers that publish the daemon's ports.
#[derive(Debug)]
pub enum RemoveServeOutcome {
    /// The Tailscale CLI is not installed, so there is nothing we could remove.
    NotInstalled,
    /// Removal was attempted (maybe on zero handlers). Each handler is reported
    /// as `<host>:<port><path>`; a handler that failed is in `errors` and the
    /// remaining ones were still attempted, so both lists can be non-empty.
    Done {
        removed: Vec<String>,
        errors: Vec<String>,
    },
}

/// Turn off every Serve handler that forwards to one of `ports`, so nothing keeps
/// publishing a loopback port the daemon no longer owns (or should not expose).
/// Other handlers on the same listener are left alone.
pub fn remove_tailscale_serve(ports: &[u16]) -> Result<RemoveServeOutcome> {
    let Some(bin) = find_tailscale_bin() else {
        return Ok(RemoveServeOutcome::NotInstalled);
    };
    let out = Command::new(&bin)
        .args(["serve", "status", "--json"])
        .output()
        .with_context(|| format!("failed invoking {bin} serve status"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        anyhow::bail!("tailscale serve status failed: {}", stderr.trim());
    }
    // No config at all prints nothing (or non-JSON): nothing to remove.
    let status = serde_json::from_slice::<Value>(&out.stdout).unwrap_or_default();
    Ok(remove_serve_handlers(&status, ports, |entry| {
        let args = serve_off_args(entry);
        let shown = args.join(" ");
        match Command::new(&bin).args(&args).output() {
            Ok(res) if res.status.success() => Ok(()),
            Ok(res) => {
                let stderr = String::from_utf8_lossy(&res.stderr).trim().to_string();
                Err(if stderr.is_empty() {
                    format!("tailscale {shown} failed ({})", res.status)
                } else {
                    format!("tailscale {shown} failed: {stderr}")
                })
            }
            Err(e) => Err(format!("failed invoking {bin} {shown}: {e}")),
        }
    }))
}

/// Remove every handler of `status` that forwards to one of `ports` with `run_off`.
/// One failing handler is recorded rather than aborting the sweep: a listener we
/// cannot turn off must not leave the others published.
fn remove_serve_handlers<F>(status: &Value, ports: &[u16], mut run_off: F) -> RemoveServeOutcome
where
    F: FnMut(&ServeEntry) -> Result<(), String>,
{
    let mut removed = Vec::new();
    let mut errors = Vec::new();
    for &port in ports {
        for entry in serve_handlers_for(status, port) {
            let label = format!("{}:{}{}", entry.host, entry.port, entry.path);
            match run_off(&entry) {
                Ok(()) => removed.push(label),
                Err(e) => errors.push(format!("{label}: {e}")),
            }
        }
    }
    RemoveServeOutcome::Done { removed, errors }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn status() -> Value {
        json!({
            "TCP": { "443": { "HTTPS": true }, "8443": { "HTTPS": true } },
            "Web": {
                "host.tailnet.ts.net:8443": {
                    "Handlers": { "/": { "Path": "/srv/www" } }
                },
                "host.tailnet.ts.net:443": {
                    "Handlers": { "/": { "Proxy": "http://127.0.0.1:7892" } }
                }
            }
        })
    }

    #[test]
    fn non_proxy_handler_does_not_hide_a_matching_one() {
        assert_eq!(
            find_existing_serve_url(&status(), 7892).as_deref(),
            Some("https://host.tailnet.ts.net")
        );
        assert_eq!(find_existing_serve_url(&status(), 7891), None);
    }

    #[test]
    fn entries_only_match_the_requested_port() {
        let entries = serve_entries_for(&status(), 7892);
        assert_eq!(
            entries,
            vec![ServeEntry {
                host: "host.tailnet.ts.net".into(),
                port: "443".into(),
                https: true,
                path: "/".into(),
            }]
        );
        assert!(serve_entries_for(&status(), 7891).is_empty());
        assert!(serve_entries_for(&json!({}), 7892).is_empty());
    }

    #[test]
    fn non_default_https_port_keeps_its_port_in_the_url() {
        let s = json!({
            "TCP": { "8443": { "HTTPS": true } },
            "Web": { "h.ts.net:8443": { "Handlers": { "/": { "Proxy": "7892" } } } }
        });
        assert_eq!(
            find_existing_serve_url(&s, 7892).as_deref(),
            Some("https://h.ts.net:8443")
        );
    }

    /// Two root handlers for the same loopback port on different listeners.
    fn two_handlers() -> Value {
        json!({
            "TCP": { "443": { "HTTPS": true }, "80": { "HTTP": true } },
            "Web": {
                "h.ts.net:443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:7891" } } },
                "h.ts.net:80": { "Handlers": { "/": { "Proxy": "http://localhost:7891" } } }
            }
        })
    }

    #[test]
    fn removal_continues_past_a_failed_handler() {
        let mut attempted = Vec::new();
        let outcome = remove_serve_handlers(&two_handlers(), &[7891], |entry| {
            attempted.push(serve_off_args(entry).join(" "));
            if entry.https {
                Err("Access denied".to_string())
            } else {
                Ok(())
            }
        });
        // The HTTPS handler failed, yet the HTTP one was still turned off.
        assert_eq!(
            attempted,
            vec![
                "serve --https=443 --set-path=/ off",
                "serve --http=80 --set-path=/ off"
            ]
        );
        match outcome {
            RemoveServeOutcome::Done { removed, errors } => {
                assert_eq!(removed, vec!["h.ts.net:80/".to_string()]);
                assert_eq!(errors, vec!["h.ts.net:443/: Access denied".to_string()]);
            }
            other => panic!("expected Done, got {other:?}"),
        }
    }

    #[test]
    fn removal_reports_success_without_errors() {
        let outcome = remove_serve_handlers(&two_handlers(), &[7891], |_| Ok(()));
        match outcome {
            RemoveServeOutcome::Done { removed, errors } => {
                assert_eq!(removed.len(), 2);
                assert!(errors.is_empty());
            }
            other => panic!("expected Done, got {other:?}"),
        }
    }

    #[test]
    fn not_installed_is_distinct_from_nothing_to_remove() {
        // A missing binary never looks like "we checked and found nothing".
        let missing = RemoveServeOutcome::NotInstalled;
        assert!(!matches!(missing, RemoveServeOutcome::Done { .. }));
        let empty = remove_serve_handlers(&json!({}), &[7891, 7892], |_| Ok(()));
        assert!(!matches!(empty, RemoveServeOutcome::NotInstalled));
        match empty {
            RemoveServeOutcome::Done { removed, errors } => {
                assert!(removed.is_empty());
                assert!(errors.is_empty());
            }
            other => panic!("expected Done, got {other:?}"),
        }
    }

    #[test]
    fn removal_targets_only_our_handlers_by_path() {
        let s = json!({
            "TCP": { "443": { "HTTPS": true }, "80": { "HTTP": true } },
            "Web": {
                "h.ts.net:443": { "Handlers": {
                    "/": { "Proxy": "http://127.0.0.1:7891" },
                    "/grafana": { "Proxy": "http://127.0.0.1:3000" },
                    "/pi": { "Proxy": "7891" },
                    "/docs": { "Path": "/srv/docs" }
                } },
                "h.ts.net:80": { "Handlers": { "/": { "Proxy": "http://localhost:7891" } } }
            }
        });
        let entries = serve_handlers_for(&s, 7891);
        let args: Vec<String> = entries
            .iter()
            .map(|e| serve_off_args(e).join(" "))
            .collect();
        assert_eq!(
            args,
            vec![
                "serve --https=443 --set-path=/ off",
                "serve --https=443 --set-path=/pi off",
                "serve --http=80 --set-path=/ off",
            ]
        );
        // The other app's handler is never a removal target.
        assert!(
            serve_handlers_for(&s, 3000)
                .iter()
                .all(|e| e.path == "/grafana")
        );
        // Only root handlers count as the daemon's published URL.
        assert_eq!(serve_entries_for(&s, 7891).len(), 2);
    }
}
