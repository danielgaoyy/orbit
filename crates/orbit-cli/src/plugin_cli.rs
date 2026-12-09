use std::time::Duration;

use anyhow::{Result, bail};
use clap::Subcommand;
use orbit_protocol::WireMessage;
use serde_json::Value;
use uuid::Uuid;

use crate::cli::connection::OrbitClient;

#[derive(Subcommand)]
pub enum PluginAction {
    /// List installed WASM plugins and their enabled state.
    List,
    /// Install from a directory on the target host or a public HTTPS GitHub repository.
    Install {
        /// Local plugin directory path or public HTTPS GitHub repository URL.
        source: String,
        /// Immediately enable the plugin after installation.
        #[arg(long)]
        enable: bool,
    },
    /// Enable an installed WASM plugin.
    Enable {
        /// Installed plugin ID.
        plugin: String,
    },
    /// Disable an installed WASM plugin without removing it.
    Disable {
        /// Installed plugin ID.
        plugin: String,
    },
    /// Uninstall and remove a WASM plugin.
    Remove {
        /// Installed plugin ID.
        plugin: String,
    },
    /// Invoke one declared operation. Use --cwd to grant access to a registered workspace.
    Invoke {
        /// Installed plugin ID.
        plugin: String,
        /// Operation name declared by the plugin manifest.
        op: String,
        /// JSON input payload passed to the plugin operation.
        #[arg(long, default_value = "null")]
        input: Value,
        /// Optional registered workspace directory to grant scoped access to.
        #[arg(long)]
        cwd: Option<String>,
    },
}

pub async fn run(client: &OrbitClient, action: PluginAction, json: bool) -> Result<()> {
    use WireMessage::*;
    let request_id = Uuid::new_v4();
    let req = match action {
        PluginAction::List => ListPlugins { request_id },
        PluginAction::Install { source, enable } => {
            let source = if source.contains("://") {
                source
            } else {
                std::path::absolute(source)?.to_string_lossy().into_owned()
            };
            InstallPlugin {
                request_id,
                source,
                enable,
            }
        }
        PluginAction::Enable { plugin } => SetPluginEnabled {
            request_id,
            plugin_id: plugin,
            enabled: true,
        },
        PluginAction::Disable { plugin } => SetPluginEnabled {
            request_id,
            plugin_id: plugin,
            enabled: false,
        },
        PluginAction::Remove { plugin } => UninstallPlugin {
            request_id,
            plugin_id: plugin,
        },
        PluginAction::Invoke {
            plugin,
            op,
            input,
            cwd,
        } => InvokePluginOp {
            request_id,
            plugin_id: plugin,
            op,
            input,
            cwd: cwd
                .map(std::path::absolute)
                .transpose()?
                .map(|p| p.to_string_lossy().into_owned()),
        },
    };
    let reply = client.rpc(request_id, req, Duration::from_secs(30)).await?;
    match reply {
        PluginsList { plugins, .. } if !json => {
            if plugins.is_empty() {
                println!("No plugins installed.");
            }
            for p in plugins {
                println!(
                    "{}\t{}\t{}",
                    p.manifest.id,
                    p.manifest.version,
                    if p.enabled { "enabled" } else { "disabled" }
                );
            }
        }
        PluginsList { plugins, .. } => println!("{}", serde_json::to_string_pretty(&plugins)?),
        PluginInstalled { plugin, .. } => println!("{}", serde_json::to_string_pretty(&plugin)?),
        PluginOpResult { result, .. } => println!("{}", serde_json::to_string_pretty(&result)?),
        Ack { .. } => println!("{}", if json { r#"{"ok":true}"# } else { "OK" }),
        _ => bail!("unexpected plugin RPC response"),
    }
    Ok(())
}
