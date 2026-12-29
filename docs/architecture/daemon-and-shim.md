# Daemon, Shim Isolation, State SSOT, Pagination & Fleet Transport

Authoritative specification for `crates/orbit-daemon`, `crates/orbit-shim`, `crates/orbit-protocol`, `crates/orbit-store`, and `crates/orbit-relay-transport`. Provider driver internals, turn steer semantics, `/btw` sandboxing, and task routing live in [`providers-and-routing.md`](providers-and-routing.md).

---

## 1. Daemon & Shim Process Isolation

- **Detached process host (`crates/orbit-shim`)**: Every stateful agent CLI (`claude`, `codex`, `agy`, `pi`, ACP agents) and interactive user PTY runs inside a session-leader (`setsid`) `orbit shim` process communicating with `orbit daemon` over `$ORBIT_HOME/shims/<shim-id>.sock`.
- **Zero-downtime hot restarts**: `orbit daemon` holds `daemon.lock`, `daemon.pid`, and `daemon.relay`, preserves its binary path and `--listen` settings across restarts, and re-attaches to live shims using persisted sequence cursors without terminating running agents or shells.
- **PTY isolation**: `run_pty_shim` isolates blocking stdin writes on a dedicated writer thread so `ShimFrame::Kill` never starves, cleans up child trees on exit via `ORBIT_SHIM_SESSION_ID` + async `child.wait()`, and prefixes reattached binary `Snapshot` frames with a clear-screen reset at the wire boundary.
- **Unix PGID termination safety**: Under workspace-wide `unsafe_code = "deny"`, calling `/bin/kill` to signal a process group must validate `pid > 1` / `pgid > 1` and pass `--` before negative PGIDs (`/bin/kill -s TERM -- -<pgid>`), preventing `procps-ng` `getopt_long` from misparsing `-1xxxxxx` as `kill(-1, ...)` (guarded by `pitfall_07`).
- **Single static binary**: `crates/orbit-cli` bundles `daemon`, `shim`, `relay`, and all CLI subcommands with zero Node.js or Python runtime dependencies.

---

## 2. Shim Delivery, Cold Reattach & Control-Op Durability

### Confirmed Prompt Delivery & Attribution Boundaries

- **Confirmed stdin writes**: On shims advertising `write_stdin_ack_supported`, providers submit prompts via `write_stdin_line_confirmed_idempotent` and wait for `WriteStdinAck` (confirming `child_stdin.write_all + flush`). Broken pipes return `confirmed_failed = true` and roll back `'prepared'` dispatches cleanly so retries remain safe with zero duplicate `UserPrompt` rows.
- **Two-phase NDJSON write + stdout barrier**: `orbit-shim` writes the NDJSON payload body without trailing `\n`, synchronizes with the `child_stdout` reader to record the exact `dispatched_after_seq` boundary, then flushes `\n` and records `dispatched_completed_after_seq`. This guarantees pre-dispatch frames satisfy `frame_seq <= dispatched_after_seq` while responses satisfy `frame_seq > dispatched_after_seq`.
- **In-band write ledger & bounded attribution journals**:
  - `ShimClient::query_write_status_in_band` queries `WriteIdempotencyLedger` directly on the attached UDS stream even if the socket path on disk changes.
  - Live queries add `terminator_started: true` to `InFlight` after the stdout barrier and before the writer confirms the newline. Providers defer unbound frames during this interval. Older readers ignore the field, and an absent field defaults to false. The exit ledger keeps its existing serialization.
  - When write status is transiently `Unknown`, unattributed frames buffer in `PendingAttributionBuffer` (hard memory cap `<= 512` frames, mirrored immediately to `0600` cross-process `pending_attr_<hash>_<first_seq>.jsonl` journals tagged with `shim_instance_id` and `exit_ledger_path`). While non-empty, `last_seen_frame_seq` and `confirmed_shim_cursor` stay clamped strictly `< oldest_seq`.
- **Lockstep ring/journal merge & fail-closed gap tracking**:
  - On cold reattach, `validate_attribution_journals_streaming_with_ring` and `ReattachJournalRingMerger` perform O(k)-memory k-way validation and lockstep SHA-256 verification against the live 256-frame shim ring.
  - Any missing interval or digest conflict persists atomically to `unrecovered_turn_frame_gaps` (capturing `shim_instance_id`, `reconcile_after_shim_seq`, `expected_frame_sha256` / `rejected_frame_sha256`, and three-state `confirmed_open_segment_json`), installs per-turn write fences (`conflict_blocked_turns`) blocking corrupted timeline writes while letting unrelated follow-up turns run normally, and broadcasts `[reattach_frame_gap_detected]`.
  - When verified evidence restores the missing interval, `commit_rebuilt_gap_turn_atomic` repairs damaged rows strictly at `source_shim_seq > reconcile_after_shim_seq` while preserving append-only `seq` invariants.
  - If a shim exits naturally with unconfirmed writes, `orbit-shim` writes a `0600` `.orbit-shim-exit-<shim_instance_id>.json` ledger so offline replay (`from_offline_replay_stream`) settles valid `[confirmed_cursor + 1 ..= exit_seq]` ranges cleanly with zero process respawn.

### Atomic Control Operations & Self-Sealed Ledgers

- **Monotonic RPC IDs & batched reservation**: Outbound control commands (`set_model`, `set_mode`, `set_config`, `turn/interrupt`, `turn/steer`) reserve monotonic IDs in `shim_rpc_id_watermarks` and `shim_rpc_bindings` before writing a single byte to `shim.stdin`. Multi-field updates (`DriverCommand::UpdateSettings`) reserve all sub-items atomically and check supersession (`claim_shim_control_op_item_for_dispatch`) before each write.
- **Self-sealed `0600` response & settlement ledgers**: `orbit-shim` persists matching control responses into single-file atomic self-sealed JSONL ledgers (`.orbit-shim-ctrl-resp-<shim_instance_id>.jsonl` with trailing SHA-256 `seal` frame via `.tmp` + `sync_all` + `rename`). If SQLite settlement fails, providers write `<db_path>.control-settlement.jsonl` and lock the cursor fence until recovery completes.
- **Monotonic field versions & status RPC**: `settle_shim_control_op_item` enforces monotonic `(rpc_id_num, op_seq)` and `agent_field_versions` so late stale replies never roll back newer settings. Clients inspect aggregate status (`reserved` / `dispatched` / `applied` / `partially_applied` / `rejected` / `write_failed` / `cancelled` / `not_found`) via `WireMessage::GetControlOperationStatus`.

---

## 3. Orthogonal Session Activity State Machine & Settlement SSOT

### Explicit Turn Lifecycle & Background Tracking

- SQLite maintains `turn_lifecycle` (`running` / `awaiting_permission` / `ended`, `provider_turn_id`, `foreground_since_ms`, `ended_shim_seq`, `end_reason`) and `provider_bg_tasks` (`(agent_id, call_id)` cross-turn background tool/timer tracking).
- `append_timeline_event_in_tx_with_shim_source` deduplicates `StatusChanged` strictly against the **immediately preceding** status event so `Idle@N -> Running@N -> Idle@N` never swallows the closing `Idle`.
- Cold reattach decouples frame attribution from live-turn activation (`hydrate_persisted_deferred_prompts_with_settlement`): settled sessions never resurrect historical turns, while legacy phantom-`Running` corruption self-heals to `Idle` only when all 5 mathematical preconditions hold (protecting silent long-thinking turns with zero output frames).

### First-Class Activity States

Protocol types separate foreground execution from passive background waits:

- **`AgentStatus::Waiting { turn_id, waiting_on }`**: Replaces legacy `AutonomousWakeup { source: "waiting:..." }` strings (deserializing legacy strings for compatibility).
- **`ForegroundTurnPhase`**: `Thinking` | `Working` | `Responding` | `Compacting` (emitted O(1) on phase change and cleared on leaving foreground).
- **`AgentActivityState`** (resolved via single SSOT `resolve_agent_activity_state` and shared `reconcile_agent_card_activity`): `Idle`, `Initializing`, `Thinking`, `Working`, `AwaitingPermission`, `WaitingForSubagent`, `WaitingForBackgroundTask`, `WaitingForTimer`, `WaitingForGoal`, `Error`, `Closed`.
- **`AgentSummary`** carries `waiting_on: Option<AgentWaitingSummary>` (timers / subagents / background tasks / goals), `foreground_phase`, and `foreground_started_at_ms` (paired with `StageTurnView.trailing_activity_started_at_ms` so tail-window slicing never distorts elapsed timers).

### Deferred Settlement, Restart Healing & Notification Gating

- **Deferred settlement & 1500 ms grace window**: Entering `Idle` or `Waiting` marks `AttentionState::Finished` immediately only when un-interrupted, queue-empty, and free of pending async dependencies (active managed subagents, running provider subagents, scoped `FinishSubscription`s, armed `ConditionalTimer`s, active `GoalRun`s, or `Waiting`). Otherwise `has_pending_async_work = true`; once the last dependency clears, a `1500 ms` grace window absorbs wakeup handoffs before emitting a single `DaemonBroadcast::SessionSettled` (top-level non-background sessions only).
- **Cycle-free finish subscriptions, activity-aware liveness & follow-up baseline gating**: `upsert_finish_subscription` replaces `(caller_agent_id, child_agent_id, target_host_id)` atomically in `IMMEDIATE` transactions and traverses dependency graphs via `agent_has_non_cyclic_pending_async_work_excluding` to prevent `A <-> B` deadlocks. Peer-to-peer sibling subscriptions keep async wakeups without marking an `Idle` sender as working. Follow-up prompts (`send_agent_prompt`, `message_peer`, `SendPrompt` RPC) persist a pre-prompt `min_settled_seq` baseline (shared with `wait_barrier`) and enqueue before watching so stale `Idle`/`Error`/`Closed`/archived states from prior turns never fire duplicate failure echoes or consume completion watches while drivers resume. `FinishSubscriptionManager` tracks activity-aware liveness (`liveness.rs`) across `TimelineLive` and `AgentUpdated` events (exempting `Initializing`, `AwaitingPermission`, `Waiting`, pending async work, and suspended wait-barrier slots), emitting non-destructive `<subagent-stall-advisory>` / `<subagent-loop-advisory>` parent notifications (`subagent_stall_warn_secs`, default `300s`; `subagent_loop_warn_threshold`, default `5`) and recoverable turn interrupts (`subagent_stall_pause_secs`, default `1800s`) without imposing preset wall-clock kills, while explicit programmatic `max_duration_secs` watchdogs pause during `AwaitingPermission`/`Waiting` and disarm once the initial turn settles cleanly.
- **Consistent completion checks**: When a finish subscription or wait barrier reads a timeline after observing an idle agent, a newer non-idle status in the timeline defers completion. A finalized assistant message can precede a turn failure. Both paths compare status sequence numbers within the observed agent on its own host.
- **Runtime liveness != task outcome**: Idle runtime hibernation (`close_idle_runtime`) and clean driver exits preserve settled `Idle` (`Finished`) and `Error` (`Failed`) outcomes rather than overwriting them to `Closed` (`Stopped`).
- **Hot-restart `AwaitingPermission` recovery**: Live `AwaitingPermission` shims with persisted `pending_permission_requests` routing reattach cleanly; legacy unrouted wedged `AwaitingPermission` shims are terminated individually without touching healthy sibling shims (`pitfall_16`).
- **Push & OS completion notifications**: Trigger strictly on top-level `SessionSettled`, excluding subagents, intermediate waits, and explicit user `Stop`.

---

## 4. Tail-First Pagination & Binary Multimodal Range Streaming

- **Wire pagination**: `WireMessage::SubscribeTimeline` accepts `tail_limit`, returning only the tail window plus `has_older_history` (stale cursors jump directly to the tail window rather than replaying O(N) history, verified by `pitfall_03` / `pitfall_15`). `WireMessage::FetchTimelineBefore` loads earlier `TimelineHistoryPage` chunks on demand.
- Provider subagent catchup reads at most 1,000 decodable events per page in chronological order. In-place edits preserve the original event sequence and advance the update sequence. `SubscribeProviderSubagent.since_seq` selects changes since the initial subscription or reconnect. The optional `after_seq` skips event positions already returned during that catchup. If another page exists, `ProviderSubagentTimelineCatchup.page` echoes both bounds. Older requests omit `after_seq`, which defaults to zero. Incompatible payloads are skipped without consuming a page slot.
- Archiving an agent keeps its provider subagent timelines available for restore. Deleting the parent removes its provider events in the same transaction, including events received before a descriptor. Other parents may use the same subagent IDs.
- **Zero-Base64 binary Range streaming & server-side media acceleration**:
  - `WireMessage::ReadMediaRange`, `WireMessage::ReadMediaPreview` (`ImageThumbnail`, `VideoPoster`, `VideoFastStream`), `WireMessage::CancelMediaStream`, and `MediaBinaryFrame` (`DIRECT_BIN_MEDIA = 0x4D`, `E2EE_FRAME_MEDIA = 0x03`, `256 KiB` fast streaming chunk / `1 MiB` max chunk, up to 2 GiB media files) stream images, video, audio, and PDFs directly without Base64 expansion.
  - `ReadWorkspaceFile`, `ReadMediaRange`, and `ReadMediaPreview` are `RpcAccessPolicy::MasterOnly` (rejected for scoped peer/mesh tokens): authenticated Master clients may view any existing regular file accessible to the daemon OS user (with deleted-worktree fallback to `cwd`, 15 s media-auth cache so multi-chunk reads stay O(1), 4 KiB magic-byte sniffing on media endpoints, and O(1) `stat` ETag validation), while `writable` and all write/create/rename/delete RPCs remain strictly confined to non-symlink, non-`.git` paths inside the workspace directory.
  - `orbit-daemon/src/media_preview.rs` provides pure-Rust EXIF-aware on-demand image downscaling (`image`, zero C deps; opaque → JPEG, alpha → fast PNG, animated/SVG/small pass-through), pure-Rust MP4 box inspection, and opportunistic `ffmpeg` video poster extraction & faststart/720p proxy caching (32 MiB RAM + 512 MiB `0600` disk LRU with single-flight dedup), gated by `HostInfo::supports_media_preview` for full backward compatibility.
  - Full-duplex split Noise E2EE (`SecureSender` / `SecureReceiver`) and a 3-tier biased outbound writer (`Wire`/`Terminal` > fast preview/head media > bulk media, with pre-encryption `CancelMediaStream` drop) eliminate transport lock contention and head-of-line blocking over Relay; `orbit-relay-transport` tunes SSH Relay windows to 16 MiB for high-BDP links.
  - `orbit-client-core/src/media_server/` hosts a lazy loopback `127.0.0.1:0` HTTP/1.1 Keep-Alive + `206 Partial Content` server authenticated by a 256-bit per-launch token with a 96 MiB RAM chunk cache + 512 MiB `0600` persistent file & chunk disk LRU cache, single-flight chunk coalescing, pure-Rust MP4 tail `moov` speculative prefetch, a lazy 2-lane dedicated Relay E2EE media tunnel pool (`orbit-media-lane`), query-param variants (`?preview=1&w=&q=`, `?poster=1&w=`, `?stream=preview`, `?download=1`), and transparent fallback to `ReadMediaRange` / `ReadWorkspaceFile` on older daemons.

---

## 5. Off-LAN Relay, Keepalives & Auto-Scoped Fleet Mesh

### Supervised Quick Tunnels

Both CLI and compatible SSH installers launch one `orbit relay watch-quick-tunnel` per home. A file lock prevents duplicate supervisors. Each run binds cloudflared metrics to loopback, drains stderr in bounded chunks and reaps the previous child before retrying with backoff from 3 to 300 seconds. Named Tunnels, user-managed relay URLs and SSH forwarding retain their own lifecycles.

The supervisor correlates `/ready`, `/quicktunnel` and the relay's local and public `/healthz` instance headers. Three failed checks with registration loss or HTTP 530 can trigger replacement. Prolonged absence of all edge connections requires an independent edge API response. DNS failures alone, an unhealthy origin and individual client errors do not rotate a registered tunnel. A verified hostname and up to 16 previous names are recorded atomically without the admission token. The local daemon can adopt a verified successor even when hairpin fallback is connected. `--no-attach-daemon` disables this local adoption.

A single maintenance future lives with the CLI daemon and is cancelled on shutdown. Connected daemons publish a sealed hostname for existing pairings after a public admission probe. Disconnected daemons look up the exact prior tunnel and can also use the encrypted account vault, with bounded backoff. They check their own identity, route mode, token, primary URL and relay admission before replacing a matching live and persisted URL under the relay task lock. This changes the outbound registration without restarting the daemon or its shims. See [Cloud Sync](cloud-sync.md) for provisioning and conflict handling.


- **Happy-Eyeballs & interface hygiene**: Direct and mesh probes filter out synthetic TUN ranges (`198.18.0.0/15`) and virtual bridge interfaces (`virbr*`/`incusbr*`/`cni*`/`vmnet*`/`tun*`), advertise LAN addresses only when bound non-loopback, and stagger candidates at 60 ms across a 2.2–2.5 s direct window before falling back to Relay.
- **Bounded handshakes & preemptive reconnects**: `RelayConnector::open_ws` enforces a 12 s handshake timeout, Direct WS enforces 10 s, and `OrbitAppCore` applies a 30 s outer cap with `connect_attempt_gen` + `AbortHandle` preemption.
- **Inbound keepalive watchdogs**: Client sessions run `10 s Ping / 35 s inbound timeout`; daemon mesh links run `15 s Ping / 50 s timeout`. `on_network_changed` preempts stalled dials and probes live sessions with a 4 s Ping check.
- **Fleet relay propagation**: `WireMessage::ConfigureHostRelay` / `apply_relay_to_fleet` synchronize relay routes across hosts and the encrypted Cloud Vault (`pitfall_04`).
- **Auto-Scoped Fleet Mesh**:
  - `connected_hosts`, LWW tombstones (`mesh_tombstones`), `PersonalRouterManager` caches, and `FinishSubscriptionManager` routes are partitioned by `(mesh_id, host_id)`.
  - A peer RPC may spend up to half its timeout (at most 3 seconds) waiting for a connecting host. Sending through the queue and waiting for the reply share the remaining time. Cancelling a call releases the local waiter. The peer may still execute a request it has already received. Disconnecting or replacing a link closes its outstanding calls. A full outbound queue skips the periodic ping so the reader can still receive replies.
  - An incomplete member update that fails validation leaves the deletion tombstone in place. A late connection report can update the cached hostname and providers only for an enabled row matching both the registration ID and the host ID. It cannot restore a deleted row or overwrite registration settings.
  - `MeshScope` propagates monotonically (`parent.attenuate(requested)`) across spawns, forks, and schedules; `orbit.mesh_id` / `orbit.mesh_hosts` are immutable under `UpdateAgent`.
  - Clients converge participating hosts declaratively via `SyncMeshMembers { mesh_id, members, removed_hosts }`, while peer daemons authenticate via revocable `StoredMeshToken` secrets (see [`security-architecture.md`](security-architecture.md)). When `active_mesh_id` transitions (e.g. Cloud Sync `fleet_id` convergence), Master clients persist and flush `MigrateMeshScope { from_mesh_id, to_mesh_id }` (strictly `MasterOnly`) to migrate existing agents and schedules onto the active mesh, and human `SendPrompt`/`EnqueuePrompt` on a `Master` session adopts the active mesh onto existing threads whenever the mesh has at least one enabled peer.
  - `IssueMeshToken` reuses an existing active token for `(mesh_id, peer_host_id)` when `allowed_host_ids` is unchanged and updates it in place (refreshing live peer scope without rotating the secret) when the fleet expands, while strictly revoking and rotating a new secret whenever hosts are removed or TTL tightens. `connect_to_peer_daemon` surfaces peer auth rejections immediately instead of masking them behind SSH fallback, and `orbit-client-core` tracks `allowed_host_ids` in `CachedMeshToken` and self-heals auth-rejected peer links with bounded cooldown re-reconciliation.

---

## 6. Host Subsystems & Modular Core Baselines

### Retrying agent and workspace creation

`CreateAgent` and `CreateWorkspace` keep separate SQLite receipts for nonblank idempotency keys. A matching retry returns the saved result with the new request ID. Agent replies still require visibility in the requesting session. A pending request returns `idempotency_pending`, and a different request hash returns `idempotency_conflict`. If a committed result contains unreadable or incompatible JSON, the daemon returns `store_error` and keeps the receipt. The original operation may already have created a resource, so clients should check existing agents or workspaces before using a new key.

### Cross-Provider Project Memory (`crates/orbit-store/src/memory.rs`)

- Scoped per canonical workspace under `<workspace>/.orbit/memory/<id>.md` with YAML frontmatter (`id`, `category`, `status`, `confidence`, `bound_paths`, `tags`, `source`, timestamps). File watchers automatically mark confirmed entries `needs_revalidation` when bound source files change.
- Hybrid offline indexing in SQLite (`user_version = 6`) combines FTS5 BM25 + 256-dim feature-hash cosine similarity via Reciprocal Rank Fusion (`k = 60`), merging entries above `0.92` similarity. Only `confirmed` memories auto-inject into first turns (`<orbit_project_memory>`).
- Optional external embeddings (`memory_embedding` in `$ORBIT_HOME/config.json`, e.g., local Ollama) enforce a 3 s timeout with automatic fallback to local vectors.
- Exposed to all providers via the Core Pack `orbit_memory` tool (`recall`, `remember`, `confirm`, `forget`) and to clients via `*ProjectMemory` RPCs.

### Voice, Direct Push, FIM, PR Patrol & Host Operations

- **Voice RPCs (`$ORBIT_HOME/voice.json`)**: Disabled by default; accepts base64 mono PCM16 (up to 10 MiB, 120 s, 8–96 kHz), resamples to 16 kHz with built-in VAD (300 ms onset ring, 750 ms silence hangover). Local catalog pins SHA-256 weights for Whisper.cpp (`whisper-base-q5`), SenseVoice (`sensevoice-small-int8`), and Kokoro (`kokoro-82m-q8`), falling back to OpenAI-compatible audio endpoints or client STT/TTS. See [`security-architecture.md`](security-architecture.md) for approval and credential binding rules.
- **Direct Mobile Push (`$ORBIT_HOME/push.json` / `ORBIT_*` env)**:

| Platform | Configuration Fields | Transport |
| --- | --- | --- |
| APNs | `apns_key_path`, `apns_key_id`, `apns_team_id`, `apns_bundle_id`, `apns_sandbox` | HTTP/2 ES256 token (50 min refresh) + ActivityKit Live Activity updates |
| FCM | `fcm_service_account_path` | RS256 OAuth token exchange + HTTP v1 endpoint |
| HarmonyOS | `hms_service_account_path` (or `hms_client_id`/`hms_client_secret`/`hms_project_id`) | PS256 JWT + v3 notification endpoint (`push-type: 0`, `WORK`) |

- **FIM & PR Patrol**: FIM (`$ORBIT_HOME/fim-config.json`, off by default) accepts up to 16 KiB prefix + 8 KiB suffix via Ollama, OpenAI-compatible endpoints, or isolated CLI fallback. `RunPrPatrol` diffs immutable base/head commits, runs offline static checks plus optional zero-tool Claude verification, and optionally posts idempotent inline PR comments.
- **Pricing, Budgets, Compaction & Migration**: Built-in per-million-token estimates can be overridden via `$ORBIT_HOME/model-pricing.json`; `config.json` supports UTC `daily_budget_usd` / `monthly_budget_usd` and `auto_compact_threshold_pct` (`50`–`95`). `usage_ledger` persists `is_estimated`, `last_call_cache_hit_pct`, and `cache_reset_count` without bumping `user_version`; empty zero-activity aborted turns never write synthetic zero-cache fallback rows, and `SessionTelemetryStats.{cache_hit_pct,latest_cache_hit_pct,cache_reset_count}` compute authoritative measured cache hit rates and per-step prefix cache resets (excluding estimated fallbacks). `orbit migrate` previews/applies MCP and rules imports from Claude Code, Codex, Antigravity, Cursor, and VS Code.
- **Server-Side Slash Expansion, `@every` Heartbeats, Multi-IDE Commands & Hardened Rewind**:
  - `server/command_expansion.rs` expands `SlashCommandInvocation` on `CreateAgent`, `SendPrompt`, and `EnqueuePrompt` (`supports_command_kernel_v2 = true`): multi-IDE file commands (`.orbit/commands`, `$ORBIT_HOME/commands`, `.claude/commands`, `~/.claude/commands`, `.cursor/commands`, `~/.cursor/commands`, `.windsurf/workflows`, `.github/prompts/*.prompt.md`, `.opencode/commands`, `~/.config/opencode/commands`, `~/.codex/prompts`) with `$ARGUMENTS` / positional `$1..$9` substitution and safe workspace-confined `@file` inlining (never auto-executing `!` shell fragments), stacked `<SKILL_INSTRUCTIONS>`, external MCP `prompts/list` & `prompts/get` templates (`mcp:<server>:<prompt>`, scrubbing reserved Orbit XML envelope tags against prompt injection), and `48 KiB`-bounded `<review_diff_bundle>` Git inspection for `/review`.
  - `ScheduleEngine` supports both 5-field POSIX cron and sub-minute `@every <secs>s` (`30s..=86400s`) intervals with `±10%` anti-herd jitter on `ScheduleKind::Heartbeat`, preserving valid future cursors across restarts and skipping busy-session heartbeat ticks without consuming `run_count` / `max_runs`.
  - `preview_rewind_agent` computes `RewindSafetyWarnings` (shared-`cwd` Mission Workspace peers, executed shell command count, active child subagents), and `rewind_agent` stops running turns before snapshot rollback, restores persisted pre-plan `SessionMode` when rewinding `/plan` turns, terminates child subagents spawned at/after the cutoff, and cancels post-cutoff `GoalRunRecord`s.
- **Host Supervision & Observability**: `orbit daemon up` registers a user `launchd` LaunchAgent on macOS or a `systemd --user` service on Linux (`orbit relay up` supervises the blind relay similarly), keeping shims alive across daemon restarts. `GET /metrics` (loopback + Origin + Bearer), `OTEL_EXPORTER_OTLP_ENDPOINT` / `telemetry_endpoint` (`/v1/logs`), `ORBIT_LOG_FORMAT=json`, `ExportAuditChain`, and `ExportDiagnosticBundle` provide host observability.
- **WASM Plugins**: Run in bounded blocking tasks via `wasmi`; see [`plugins.md`](plugins.md).
- **Modular Core Performance Baselines**:
  - `orbit-protocol`: `size_of::<WireMessage>() <= 160` bytes, exhaustive `response_request_id()`, macro-driven `define_ui_prefs!`.
  - `orbit-shim`: Single-mutex `ShimLedgerState`, single-sequencer `StdioOutputState`, O(N) `LineBuffer` (64 MiB cap), zero-DOM-parse fast path in `ControlResponseDiskLedger`.
  - `orbit-store`: `WriteConn` (`16 MiB` cache) + 4-connection WAL `ReadPool` (`4 MiB` cache paired with `256 MiB` `mmap_size`), `TransactionBehavior::Immediate`, single-CTE recursive `list_local_descendant_subagents`, transient `ToolCallStatus::Running` FTS5 write-skipping, `run_idle_maintenance` orphan subagent sweep + bounded FTS5 `'merge', 400`, host-scoped client replica keys, and targeted indexes eliminating full-table scans.
  - `orbit-daemon`: Exhaustive `server/policy.rs::classify_wire_rpc` (`RefreshHostCapabilities`, `InstallCliHarness`, `CancelCliHarnessInstall`, and `UninstallCliHarness` enforced `MasterOnly`), `CliInstallerManager` (`harness_installer.rs`) with concurrent-job deduplication, streaming `CliHarnessInstallUpdated` broadcasts, and tamper-evident audit logging, on-demand active-session `WorkspaceWatcherManager` registration (`reconcile_workspace_watch` + nested `.orbit-dev` exclusion), unified `provider_auth_watcher` + CLI discovery watcher (zero extra inotify instances), live `effective_host_info()` / `available_providers`, explicit `--listen` fail-fast (`explicit_listen`), `SessionTaskTracker` instant revocation cancellation, `notify`-driven `PairingSecretCache`, event-driven `Notify` + `sleep_until` schedulers, and `spawn_blocking` SQLite offload (`with_store`).
