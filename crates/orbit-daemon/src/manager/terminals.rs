//! Detached PTY terminal lifecycle and shim attachment.

#[allow(unused_imports)]
use super::*;

pub(super) struct LiveTerminal {
    pub(super) summary: TerminalSummary,
    pub(super) shim_tx: mpsc::Sender<PtyAction>,
    pub(super) out_tx: broadcast::Sender<PtyBroadcast>,
    pub(super) last_snapshot: Arc<RwLock<std::collections::VecDeque<u8>>>,
}

pub(super) enum PtyAction {
    Input(Vec<u8>),
    Resize { cols: u16, rows: u16 },
    Kill,
}

pub(super) fn decode_terminal_key_token(token: &str) -> &'static [u8] {
    match token.trim().to_ascii_lowercase().as_str() {
        "enter" | "return" | "cr" => b"\r",
        "tab" => b"\t",
        "esc" | "escape" => b"\x1b",
        "backspace" | "bs" => b"\x7f",
        "space" => b" ",
        "ctrl+c" | "c-c" => b"\x03",
        "ctrl+d" | "c-d" => b"\x04",
        "ctrl+z" | "c-z" => b"\x1a",
        "ctrl+l" | "c-l" => b"\x0c",
        "up" => b"\x1b[A",
        "down" => b"\x1b[B",
        "right" => b"\x1b[C",
        "left" => b"\x1b[D",
        _ => b"",
    }
}

impl AgentOrchestrator {
    /// Re-attach to any `orbit shim` PTY sockets that survived a Daemon restart.
    pub(super) async fn reattach_surviving_terminals(self: &Arc<Self>) {
        let Ok(saved) = self.try_store(|s| s.list_terminals()).await else {
            return;
        };
        for term in saved {
            let primary = self.shim_socket_path("p", &term.terminal_id).ok();
            let legacy = self.legacy_shim_socket_path("pty", &term.terminal_id);
            let connected = match primary {
                Some(ref p) if p.exists() => connect_existing_shim(p).await,
                _ => None,
            };
            let connected = match connected {
                Some(c) => Some(c),
                None if legacy.exists() => connect_existing_shim(&legacy).await,
                None => None,
            };
            if let Some(shim) = connected {
                self.bind_terminal_shim(term, shim).await;
            } else {
                let tid = term.terminal_id.clone();
                let _ = self.try_store(move |s| s.delete_terminal(&tid)).await;
            }
        }
    }

    pub async fn list_live_terminals(&self) -> Vec<TerminalSummary> {
        let mut live: Vec<TerminalSummary> = self
            .live_terminals
            .read()
            .await
            .values()
            .map(|t| t.summary.clone())
            .collect();
        live.sort_by_key(|b| std::cmp::Reverse(b.created_at));
        live
    }

    pub async fn create_terminal(
        self: &Arc<Self>,
        cwd: String,
        title: Option<String>,
        cols: u16,
        rows: u16,
    ) -> anyhow::Result<TerminalSummary> {
        self.create_terminal_with_command(cwd, title, cols, rows, None, HashMap::new())
            .await
    }

    pub async fn create_terminal_with_command(
        self: &Arc<Self>,
        cwd: String,
        title: Option<String>,
        cols: u16,
        rows: u16,
        initial_command: Option<String>,
        env: HashMap<String, String>,
    ) -> anyhow::Result<TerminalSummary> {
        let term_id = format!("term_{}", Uuid::new_v4().simple());
        let shell = crate::platform::default_shell_program();
        let sock_path = self.shim_socket_path("p", &term_id)?;
        let candidate_cwd = crate::expand_host_path(&cwd);
        let resolved_cwd = if candidate_cwd.is_dir() {
            candidate_cwd
        } else {
            crate::expand_host_path("~")
        };
        let resolved_cwd_str = resolved_cwd.to_string_lossy().to_string();

        let mut env = env;
        let (program, args) = if let Some(cmd_line) = initial_command {
            let has_cached_env = orbit_providers::merge_cached_shell_env_into_map(&mut env);
            crate::platform::terminal_initial_command_for_platform(&cmd_line, !has_cached_env)
        } else {
            (shell.clone(), Vec::new())
        };

        let boundary = crate::sandbox::Boundary::for_shim(&self.home_dir, None, false).await?;
        if boundary.policy.is_some() {
            env.insert("ORBIT_HOME".into(), self.home_dir.to_string_lossy().into());
        }
        let spec = ShimSpawnSpec {
            sandbox: boundary.policy.clone(),
            egress_proxy_url: None,
            shim_id: format!("pty_{term_id}"),
            mode: ShimMode::Pty { cols, rows },
            program,
            args,
            cwd: resolved_cwd,
            env,
            cleanup_paths: Vec::new(),
        };

        let shim = spawn_detached_shim(&self.effective_orbit_exe(), &sock_path, &spec).await?;
        let summary = TerminalSummary {
            terminal_id: term_id,
            cwd: resolved_cwd_str,
            title: title.unwrap_or_else(|| {
                Path::new(&shell)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("shell")
                    .to_string()
            }),
            cols,
            rows,
            created_at: Utc::now(),
        };
        let summary_db = summary.clone();
        self.try_store(move |s| s.upsert_terminal(&summary_db))
            .await?;
        self.bind_terminal_shim(summary.clone(), shim).await;
        Ok(summary)
    }

    pub(super) async fn bind_terminal_shim(
        self: &Arc<Self>,
        summary: TerminalSummary,
        mut shim: ShimClient,
    ) {
        let (shim_tx, mut shim_rx) = mpsc::channel::<PtyAction>(256);
        let (out_tx, _) = broadcast::channel::<PtyBroadcast>(512);
        let last_snapshot = Arc::new(RwLock::new(std::collections::VecDeque::with_capacity(
            64 * 1024,
        )));

        let live = Arc::new(LiveTerminal {
            summary: summary.clone(),
            shim_tx,
            out_tx: out_tx.clone(),
            last_snapshot: last_snapshot.clone(),
        });
        self.live_terminals
            .write()
            .await
            .insert(summary.terminal_id.clone(), live);

        let mgr = Arc::clone(self);
        let tid = summary.terminal_id;
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    maybe_act = shim_rx.recv() => {
                        let Some(act) = maybe_act else { break; };
                        match act {
                            PtyAction::Input(bytes) => {
                                let _ = shim.write_pty_input(&bytes).await;
                            }
                            PtyAction::Resize { cols, rows } => {
                                let _ = shim.resize_pty(cols, rows).await;
                            }
                            PtyAction::Kill => {
                                let _ = shim.kill().await;
                                break;
                            }
                        }
                    }
                    maybe_frame = shim.rx.recv() => {
                        let Some(frame) = maybe_frame else { break; };
                        match frame {
                            ShimFrame::PtySnapshot { data_b64 } => {
                                if let Ok(bytes) = B64.decode(data_b64) {
                                    {
                                        let mut sb = last_snapshot.write().await;
                                        sb.clear();
                                        let start = bytes.len().saturating_sub(64 * 1024);
                                        sb.extend(bytes[start..].iter().copied());
                                    }
                                    let _ = out_tx.send(PtyBroadcast::Snapshot(bytes));
                                }
                            }
                            ShimFrame::PtyOutput { data_b64 } => {
                                if let Ok(bytes) = B64.decode(data_b64) {
                                    {
                                        let mut sb = last_snapshot.write().await;
                                        if bytes.len() >= 64 * 1024 {
                                            sb.clear();
                                            let start = bytes.len() - 64 * 1024;
                                            sb.extend(bytes[start..].iter().copied());
                                        } else {
                                            let total = sb.len() + bytes.len();
                                            if total > 64 * 1024 {
                                                let excess = total - 64 * 1024;
                                                for _ in 0..excess {
                                                    sb.pop_front();
                                                }
                                            }
                                            sb.extend(bytes.iter().copied());
                                        }
                                    }
                                    let _ = out_tx.send(PtyBroadcast::Output(bytes));
                                }
                            }
                            ShimFrame::Exited { .. } => break,
                            _ => {}
                        }
                    }
                }
            }
            let _ = out_tx.send(PtyBroadcast::Closed);
            mgr.live_terminals.write().await.remove(&tid);
            let tid_del = tid.clone();
            let _ = mgr.try_store(move |s| s.delete_terminal(&tid_del)).await;
            for mut stopped in mgr.scripts.unregister_by_terminal_id(&tid).await {
                stopped.info.status = WorkspaceScriptStatus::Stopped;
                stopped.info.terminal_id = None;
                let _ = mgr
                    .broadcast_tx
                    .send(DaemonBroadcast::WorkspaceScriptUpdated(stopped.info));
            }
        });
    }

    pub async fn attach_terminal(
        &self,
        terminal_id: &str,
    ) -> Option<(TerminalSummary, Vec<u8>, broadcast::Receiver<PtyBroadcast>)> {
        let live = self.live_terminals.read().await.get(terminal_id).cloned()?;
        let snap: Vec<u8> = live.last_snapshot.read().await.iter().copied().collect();
        Some((live.summary.clone(), snap, live.out_tx.subscribe()))
    }

    pub async fn terminal_snapshot(&self, terminal_id: &str) -> Option<Vec<u8>> {
        let live = self.live_terminals.read().await.get(terminal_id).cloned()?;
        let snap: Vec<u8> = live.last_snapshot.read().await.iter().copied().collect();
        Some(snap)
    }

    pub async fn write_terminal_input(&self, terminal_id: &str, data: Vec<u8>) {
        if let Some(live) = self.live_terminals.read().await.get(terminal_id).cloned() {
            let _ = live.shim_tx.send(PtyAction::Input(data)).await;
        }
    }

    /// Capture clean plain-text terminal screen + scrollback using `vt100` (strips raw ANSI escapes).
    pub async fn capture_terminal_text(
        &self,
        terminal_id: &str,
        max_lines: Option<u32>,
    ) -> anyhow::Result<String> {
        let live = self
            .live_terminals
            .read()
            .await
            .get(terminal_id)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("terminal `{terminal_id}` not found"))?;
        let raw: Vec<u8> = live.last_snapshot.read().await.iter().copied().collect();
        let rows = live.summary.rows.max(24);
        let cols = live.summary.cols.max(80);
        let nz_rows = std::num::NonZeroU16::new(rows.max(1)).unwrap_or(std::num::NonZeroU16::MIN);
        let nz_cols = std::num::NonZeroU16::new(cols.max(1)).unwrap_or(std::num::NonZeroU16::MIN);
        let mut parser = vt100::Parser::new(nz_rows, nz_cols, 2000);
        parser.process(&raw);
        let screen = parser.screen();
        let contents = screen.contents();
        let lines: Vec<&str> = contents.lines().collect();
        let limit = max_lines.unwrap_or(200) as usize;
        let slice = if lines.len() > limit {
            &lines[lines.len() - limit..]
        } else {
            &lines[..]
        };
        Ok(slice.join("\n"))
    }

    /// Send raw text and/or symbolic key tokens (`Enter`, `Ctrl+C`, `Tab`, `Esc`, etc.) to a PTY.
    pub async fn send_terminal_keys(
        &self,
        terminal_id: &str,
        text: Option<&str>,
        keys: &[String],
    ) -> anyhow::Result<()> {
        let live = self
            .live_terminals
            .read()
            .await
            .get(terminal_id)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("terminal `{terminal_id}` not found"))?;
        let mut bytes = Vec::new();
        if let Some(t) = text {
            bytes.extend_from_slice(t.as_bytes());
        }
        for key in keys {
            bytes.extend_from_slice(decode_terminal_key_token(key));
        }
        if !bytes.is_empty() {
            live.shim_tx
                .send(PtyAction::Input(bytes))
                .await
                .map_err(|_| anyhow::anyhow!("terminal `{terminal_id}` closed"))?;
        }
        Ok(())
    }

    pub async fn resize_terminal(&self, terminal_id: &str, cols: u16, rows: u16) {
        if let Some(live) = self.live_terminals.read().await.get(terminal_id).cloned() {
            let _ = live.shim_tx.send(PtyAction::Resize { cols, rows }).await;
        }
    }

    pub async fn kill_terminal(&self, terminal_id: &str) -> anyhow::Result<()> {
        if let Some(live) = self.live_terminals.write().await.remove(terminal_id) {
            let _ = live.shim_tx.send(PtyAction::Kill).await;
        }
        // Fallback: ensure any detached PTY shim/shell not present in `live_terminals`
        // (e.g. mid-reconnect or post-restart) is still reaped cleanly.
        if let Ok(sock) = self.shim_socket_path("p", terminal_id) {
            kill_existing_shim(&sock).await;
        }
        kill_existing_shim(&self.legacy_shim_socket_path("pty", terminal_id)).await;
        for mut stopped in self.scripts.unregister_by_terminal_id(terminal_id).await {
            stopped.info.status = WorkspaceScriptStatus::Stopped;
            stopped.info.terminal_id = None;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceScriptUpdated(stopped.info));
        }
        let tid = terminal_id.to_string();
        self.try_store(move |s| s.delete_terminal(&tid)).await?;
        Ok(())
    }
}
