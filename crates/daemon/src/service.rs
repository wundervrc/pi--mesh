use anyhow::{Context, Result};
use std::process::Command;

pub fn install_service(port: u16) -> Result<()> {
    let exe = std::env::current_exe().context("cannot determine current executable path")?;
    let exe_str = exe.to_string_lossy().to_string();

    #[cfg(target_os = "linux")]
    {
        let unit_dir = dirs::config_dir()
            .context("cannot locate ~/.config")?
            .join("systemd")
            .join("user");
        std::fs::create_dir_all(&unit_dir)?;
        let unit_path = unit_dir.join("pi-mesh-daemon.service");
        let unit = format!(
            "[Unit]\n\
Description=pi--mesh always-on daemon\n\
After=network-online.target\n\
\n\
[Service]\n\
ExecStart={exe_str} serve --port {port}\n\
Restart=always\n\
RestartSec=3\n\
\n\
[Install]\n\
WantedBy=default.target\n"
        );
        std::fs::write(&unit_path, unit)?;
        let _ = Command::new("systemctl")
            .args(["--user", "daemon-reload"])
            .status();
        let st = Command::new("systemctl")
            .args(["--user", "enable", "--now", "pi-mesh-daemon.service"])
            .status()
            .context("failed to run systemctl --user")?;
        if !st.success() {
            anyhow::bail!("systemctl --user enable --now failed");
        }
        let _ = Command::new("systemctl")
            .args(["--user", "restart", "pi-mesh-daemon.service"])
            .status();
        println!(
            "Installed and started systemd user service: {}",
            unit_path.display()
        );
        Ok(())
    }

    #[cfg(target_os = "macos")]
    {
        let agents_dir = dirs::home_dir()
            .context("cannot locate home dir")?
            .join("Library")
            .join("LaunchAgents");
        std::fs::create_dir_all(&agents_dir)?;
        let plist_path = agents_dir.join("dev.wundervrc.pi-mesh-daemon.plist");
        let plist = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>dev.wundervrc.pi-mesh-daemon</string>
  <key>ProgramArguments</key>
  <array>
    <string>{exe_str}</string>
    <string>serve</string>
    <string>--port</string>
    <string>{port}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
</dict>
</plist>
"#
        );
        std::fs::write(&plist_path, plist)?;
        let _ = Command::new("launchctl")
            .args(["unload", &plist_path.to_string_lossy()])
            .status();
        let st = Command::new("launchctl")
            .args(["load", "-w", &plist_path.to_string_lossy()])
            .status()
            .context("failed to run launchctl load")?;
        if !st.success() {
            anyhow::bail!("launchctl load failed");
        }
        println!(
            "Installed and started launchd agent: {}",
            plist_path.display()
        );
        Ok(())
    }

    #[cfg(target_os = "windows")]
    {
        let task_cmd = format!("\"{exe_str}\" serve --port {port}");
        let st = Command::new("schtasks")
            .args([
                "/Create",
                "/F",
                "/SC",
                "ONLOGON",
                "/TN",
                "PiMeshDaemon",
                "/TR",
                &task_cmd,
            ])
            .status()
            .context("failed to run schtasks")?;
        if !st.success() {
            anyhow::bail!("schtasks /Create failed");
        }
        let _ = Command::new("schtasks")
            .args(["/Run", "/TN", "PiMeshDaemon"])
            .status();
        println!("Installed and started Windows Scheduled Task: PiMeshDaemon");
        Ok(())
    }
}

pub fn uninstall_service() -> Result<()> {
    #[cfg(target_os = "linux")]
    {
        let _ = Command::new("systemctl")
            .args(["--user", "disable", "--now", "pi-mesh-daemon.service"])
            .status();
        if let Some(cfg) = dirs::config_dir() {
            let _ = std::fs::remove_file(cfg.join("systemd/user/pi-mesh-daemon.service"));
        }
        let _ = Command::new("systemctl")
            .args(["--user", "daemon-reload"])
            .status();
        println!("Removed systemd user service pi-mesh-daemon.service");
        Ok(())
    }

    #[cfg(target_os = "macos")]
    {
        if let Some(home) = dirs::home_dir() {
            let plist = home.join("Library/LaunchAgents/dev.wundervrc.pi-mesh-daemon.plist");
            let _ = Command::new("launchctl")
                .args(["unload", &plist.to_string_lossy()])
                .status();
            let _ = std::fs::remove_file(plist);
        }
        println!("Removed launchd agent dev.wundervrc.pi-mesh-daemon");
        Ok(())
    }

    #[cfg(target_os = "windows")]
    {
        let _ = Command::new("schtasks")
            .args(["/End", "/TN", "PiMeshDaemon"])
            .status();
        let _ = Command::new("schtasks")
            .args(["/Delete", "/F", "/TN", "PiMeshDaemon"])
            .status();
        println!("Removed Windows Scheduled Task PiMeshDaemon");
        Ok(())
    }
}
