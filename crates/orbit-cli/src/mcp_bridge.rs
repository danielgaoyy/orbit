//! `orbit mcp` — Stdio-to-HTTP JSON-RPC 2.0 MCP bridge for providers or external MCP clients
//! that only speak stdio transport.
//!
//! Reads newline-delimited JSON-RPC 2.0 frames (and also accepts LSP-style `Content-Length:`
//! headers for maximum client compatibility) from stdin, forwards each request concurrently to
//! the local Orbit Daemon's Streamable HTTP MCP server (`POST /mcp/agents`) with Bearer auth from
//! `$ORBIT_MCP_TOKEN` or `$ORBIT_HOME/mcp-token`, and writes framed responses through a bounded
//! writer task strictly to stdout.

use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use tokio::io::{
    AsyncBufRead, AsyncBufReadExt, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader,
};
use tokio::sync::{Semaphore, mpsc};
use tokio::task::JoinSet;

/// Hard upper bound on a single MCP JSON-RPC message (32 MiB) to prevent OOM DoS via
/// crafted `Content-Length` headers or unbounded newline-less lines.
pub const MAX_MCP_MESSAGE_BYTES: usize = 32 * 1024 * 1024;

/// Maximum number of concurrent in-flight HTTP JSON-RPC calls dispatched by the stdio bridge.
const MAX_IN_FLIGHT_MCP_REQUESTS: usize = 32;

/// Fast-path inline grace window before detaching a slow request (e.g. 360s `wait=true`) into
/// background concurrency: fast local metadata/tool RPCs finish deterministically in FIFO order
/// while blocking tool calls detach within 15ms so `ping` and parallel tools are never blocked.
const FAST_PATH_WAIT: Duration = Duration::from_millis(15);

fn sanitize_header_value(raw: Option<String>, max_len: usize) -> Option<String> {
    let val = raw?.trim().to_string();
    if val.is_empty()
        || val.len() > max_len
        || !val.bytes().all(|b| b.is_ascii_graphic() || b == b' ')
    {
        return None;
    }
    Some(val)
}

fn build_hook_origin_headers(
    hook_exec_env: Option<String>,
    hook_rule_env: Option<String>,
    hook_token_env: Option<String>,
) -> Vec<(&'static str, String)> {
    let mut headers = Vec::new();
    let is_hook = sanitize_header_value(hook_exec_env, 16).is_some();
    let token = sanitize_header_value(hook_token_env, 128);
    if is_hook || token.is_some() {
        headers.push((
            orbit_daemon::hooks::HOOK_ORIGIN_HTTP_HEADER,
            "1".to_string(),
        ));
        if let Some(rule_id) = sanitize_header_value(hook_rule_env, 128) {
            headers.push((orbit_daemon::hooks::HOOK_ORIGIN_RULE_HTTP_HEADER, rule_id));
        }
        if let Some(tok) = token {
            headers.push((orbit_daemon::hooks::HOOK_ORIGIN_TOKEN_HTTP_HEADER, tok));
        }
    }
    headers
}

/// Resolve the default local MCP HTTP endpoint using `$ORBIT_HOME/daemon.addr` (respecting
/// IPv6 / custom bind host), falling back to `127.0.0.1:<port>`.
fn resolve_default_mcp_url(home_dir: &Path) -> String {
    if let Some(addr) = orbit_daemon::read_live_daemon_addr(home_dir) {
        let ip = crate::service::connectable_ip_for_bind(addr.ip());
        let sock = SocketAddr::new(ip, addr.port());
        return format!("http://{sock}/mcp/agents");
    }
    let port = orbit_daemon::read_live_daemon_port(home_dir);
    format!("http://127.0.0.1:{port}/mcp/agents")
}

enum BoundedLine {
    Eof,
    Line(String),
    TooLong,
}

async fn read_bounded_line<R: AsyncBufRead + Unpin>(
    reader: &mut R,
    max_bytes: usize,
) -> std::io::Result<BoundedLine> {
    let mut buf = Vec::new();
    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            if buf.is_empty() {
                return Ok(BoundedLine::Eof);
            }
            return Ok(BoundedLine::Line(
                String::from_utf8_lossy(&buf).into_owned(),
            ));
        }
        if let Some(nl_idx) = available.iter().position(|&b| b == b'\n') {
            let take = nl_idx + 1;
            if buf.len().saturating_add(take) > max_bytes {
                reader.consume(take);
                return Ok(BoundedLine::TooLong);
            }
            buf.extend_from_slice(&available[..take]);
            reader.consume(take);
            return Ok(BoundedLine::Line(
                String::from_utf8_lossy(&buf).into_owned(),
            ));
        }
        let chunk_len = available.len();
        if buf.len().saturating_add(chunk_len) > max_bytes {
            // Drain the remainder of the oversized line without retaining it in RAM.
            reader.consume(chunk_len);
            loop {
                let rem = reader.fill_buf().await?;
                if rem.is_empty() {
                    break;
                }
                if let Some(nl) = rem.iter().position(|&b| b == b'\n') {
                    reader.consume(nl + 1);
                    break;
                }
                let n = rem.len();
                reader.consume(n);
            }
            return Ok(BoundedLine::TooLong);
        }
        buf.extend_from_slice(available);
        reader.consume(chunk_len);
    }
}

fn compact_json_response(body: &str) -> String {
    let trimmed = body.trim();
    // Fast path: daemon Axum responses are already compact single-line JSON; skip DOM double-parse.
    if !trimmed.contains(['\n', '\r']) {
        return trimmed.to_string();
    }
    match serde_json::from_str::<serde_json::Value>(trimmed) {
        Ok(v) => serde_json::to_string(&v).unwrap_or_else(|_| trimmed.replace(['\r', '\n'], " ")),
        Err(_) => trimmed.replace(['\r', '\n'], " "),
    }
}

fn format_jsonrpc_error(id: serde_json::Value, code: i64, message: String) -> String {
    let err_resp = serde_json::json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": { "code": code, "message": message }
    });
    serde_json::to_string(&err_resp).unwrap_or_else(|_| {
        r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"serialization error"}}"#
            .to_string()
    })
}

async fn run_mcp_bridge_io<R, W>(
    reader_src: R,
    mut writer_dst: W,
    endpoint: String,
    token: String,
    hook_origin_headers: Vec<(&'static str, String)>,
) -> anyhow::Result<()>
where
    R: tokio::io::AsyncRead + Unpin,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let client = crate::cli::connection::loopback_http_client()?.clone();
    let endpoint = Arc::new(endpoint);
    let token = Arc::new(token);
    let hook_origin_headers = Arc::new(hook_origin_headers);
    let concurrency = Arc::new(Semaphore::new(MAX_IN_FLIGHT_MCP_REQUESTS));

    let (out_tx, mut out_rx) = mpsc::channel::<String>(64);
    let writer_task = tokio::spawn(async move {
        while let Some(frame) = out_rx.recv().await {
            if writer_dst.write_all(frame.as_bytes()).await.is_err() {
                break;
            }
            if writer_dst.write_all(b"\n").await.is_err() {
                break;
            }
            if writer_dst.flush().await.is_err() {
                break;
            }
        }
    });

    let mut reader = BufReader::new(reader_src);
    let mut in_flight: JoinSet<()> = JoinSet::new();

    loop {
        // Reap completed background tasks without blocking the reader loop.
        while in_flight.try_join_next().is_some() {}

        let line = match read_bounded_line(&mut reader, MAX_MCP_MESSAGE_BYTES).await? {
            BoundedLine::Eof => break,
            BoundedLine::TooLong => {
                let err = format_jsonrpc_error(
                    serde_json::Value::Null,
                    -32600,
                    format!(
                        "MCP message line exceeds maximum allowed {MAX_MCP_MESSAGE_BYTES} bytes"
                    ),
                );
                let _ = out_tx.send(err).await;
                continue;
            }
            BoundedLine::Line(s) => s,
        };

        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        // Support optional LSP Content-Length header framing in addition to newline-delimited JSON.
        let payload_str = if let Some(len_str) = trimmed
            .strip_prefix("Content-Length:")
            .or_else(|| trimmed.strip_prefix("content-length:"))
        {
            let parsed_len = len_str.trim().parse::<usize>();
            // Consume remaining header lines until blank line.
            loop {
                match read_bounded_line(&mut reader, 16 * 1024).await? {
                    BoundedLine::Eof => break,
                    BoundedLine::TooLong => {
                        let err = format_jsonrpc_error(
                            serde_json::Value::Null,
                            -32600,
                            "MCP header line too long".to_string(),
                        );
                        let _ = out_tx.send(err).await;
                        break;
                    }
                    BoundedLine::Line(h) => {
                        if h.trim().is_empty() {
                            break;
                        }
                    }
                }
            }
            let content_len = match parsed_len {
                Ok(n) => n,
                Err(e) => {
                    let err = format_jsonrpc_error(
                        serde_json::Value::Null,
                        -32700,
                        format!("Invalid Content-Length header: {e}"),
                    );
                    let _ = out_tx.send(err).await;
                    break;
                }
            };
            if content_len == 0 {
                continue;
            }
            if content_len > MAX_MCP_MESSAGE_BYTES {
                let err = format_jsonrpc_error(
                    serde_json::Value::Null,
                    -32600,
                    format!(
                        "MCP message Content-Length ({content_len} bytes) exceeds maximum allowed {MAX_MCP_MESSAGE_BYTES} bytes"
                    ),
                );
                let _ = out_tx.send(err).await;
                // Stop reading the stream because the oversized unconsumed body cannot be
                // allocated safely and framing is lost.
                break;
            }
            let mut buf = vec![0u8; content_len];
            reader.read_exact(&mut buf).await?;
            String::from_utf8_lossy(&buf).into_owned()
        } else {
            trimmed.to_string()
        };

        let req_val: serde_json::Value = match serde_json::from_str(&payload_str) {
            Ok(v) => v,
            Err(e) => {
                let err = format_jsonrpc_error(
                    serde_json::Value::Null,
                    -32700,
                    format!("Parse error: {e}"),
                );
                let _ = out_tx.send(err).await;
                continue;
            }
        };

        let req_id = req_val.get("id").cloned();
        let is_initialize = req_val
            .get("method")
            .and_then(|v| v.as_str())
            .is_some_and(|m| m == "initialize");

        let Ok(permit) = Arc::clone(&concurrency).acquire_owned().await else {
            break;
        };
        let (done_tx, done_rx) = tokio::sync::oneshot::channel::<()>();
        let client_task = client.clone();
        let endpoint_task = Arc::clone(&endpoint);
        let token_task = Arc::clone(&token);
        let headers_task = Arc::clone(&hook_origin_headers);
        let out_tx_task = out_tx.clone();

        in_flight.spawn(async move {
            let _permit = permit;
            let mut req_builder = client_task
                .post(endpoint_task.as_str())
                .timeout(Duration::from_secs(1920))
                .bearer_auth(token_task.as_str())
                .header("Content-Type", "application/json")
                .header("Accept", "application/json");
            for (h_name, h_val) in headers_task.iter() {
                req_builder = req_builder.header(*h_name, h_val.as_str());
            }
            let http_res = req_builder.body(payload_str).send().await;

            match http_res {
                Ok(resp) => {
                    let status = resp.status();
                    let body = resp.text().await.unwrap_or_default();
                    if status != reqwest::StatusCode::ACCEPTED && !body.trim().is_empty() {
                        if !status.is_success() {
                            if let Some(id_val) = req_id {
                                let out_line =
                                    match serde_json::from_str::<serde_json::Value>(&body) {
                                        Ok(v) => serde_json::to_string(&v).unwrap_or_else(|_| {
                                            format_jsonrpc_error(
                                                id_val,
                                                -32000,
                                                format!("Orbit MCP HTTP {status}: {body}"),
                                            )
                                        }),
                                        Err(_) => format_jsonrpc_error(
                                            id_val,
                                            -32000,
                                            format!("Orbit MCP HTTP {status}: {body}"),
                                        ),
                                    };
                                let _ = out_tx_task.send(out_line).await;
                            }
                        } else {
                            let compact = compact_json_response(&body);
                            let _ = out_tx_task.send(compact).await;
                        }
                    }
                }
                Err(e) => {
                    if let Some(id_val) = req_id {
                        let err = format_jsonrpc_error(
                            id_val,
                            -32002,
                            format!(
                                "Failed to reach Orbit Daemon MCP server ({endpoint_task}): {e}"
                            ),
                        );
                        let _ = out_tx_task.send(err).await;
                    }
                }
            }
            let _ = done_tx.send(());
        });

        // `initialize` completes inline per MCP lifecycle; other requests get a tiny fast-path
        // window so rapid bursts stay ordered while slow/blocking calls detach concurrently!
        if is_initialize {
            let _ = done_rx.await;
        } else {
            let _ = tokio::time::timeout(FAST_PATH_WAIT, done_rx).await;
        }
    }

    // Drain all in-flight HTTP tasks cleanly on stdin EOF before closing stdout.
    while in_flight.join_next().await.is_some() {}
    drop(out_tx);
    let _ = writer_task.await;
    Ok(())
}

#[derive(clap::Args)]
pub struct McpArgs {
    /// Optional caller agent ID for agent-scoped MCP policy enforcement.
    #[arg(long)]
    pub caller_agent_id: Option<String>,
    /// Optional explicit daemon HTTP MCP endpoint URL override.
    #[arg(long)]
    pub url: Option<String>,
}

pub async fn run_mcp_stdio_bridge(
    home_dir: &Path,
    caller_agent_id: Option<String>,
    url_override: Option<String>,
) -> anyhow::Result<()> {
    let base_url = url_override
        .or_else(|| std::env::var("ORBIT_MCP_URL").ok())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| resolve_default_mcp_url(home_dir));

    let effective_caller = caller_agent_id
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .or_else(|| {
            crate::cli::connection::resolve_cli_caller_context(home_dir, &base_url).agent_id
        });

    let endpoint = if let Some(ref cid) = effective_caller {
        if base_url.contains("caller_agent_id=") || base_url.contains("callerAgentId=") {
            base_url
        } else if base_url.contains('?') {
            format!("{base_url}&caller_agent_id={cid}")
        } else {
            format!("{base_url}?caller_agent_id={cid}")
        }
    } else {
        base_url
    };

    let token = match std::env::var("ORBIT_MCP_TOKEN")
        .ok()
        .filter(|s| !s.trim().is_empty())
    {
        Some(env_tok) => env_tok,
        None => {
            // SECURITY: Agent-mode stdio bridges (`--caller-agent-id` / `$ORBIT_AGENT_ID`) MUST
            // receive their daemon-issued per-agent bound credential via `$ORBIT_MCP_TOKEN` and
            // fail closed if missing, rather than falling back to the operator master token on disk.
            if let Some(ref cid) = effective_caller {
                anyhow::bail!(
                    "Agent-mode Orbit MCP bridge for `{cid}` requires bound $ORBIT_MCP_TOKEN (refusing to fall back to {})",
                    home_dir.join("mcp-token").display()
                );
            }
            std::fs::read_to_string(home_dir.join("mcp-token"))
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    anyhow::anyhow!(
                        "Orbit MCP token not found in $ORBIT_MCP_TOKEN or {}",
                        home_dir.join("mcp-token").display()
                    )
                })?
        }
    };

    let hook_origin_headers = build_hook_origin_headers(
        std::env::var(orbit_daemon::hooks::HOOK_RECURSION_ENV_KEY).ok(),
        std::env::var(orbit_daemon::hooks::HOOK_ORIGIN_RULE_ENV_KEY).ok(),
        std::env::var(orbit_daemon::hooks::HOOK_ORIGIN_TOKEN_ENV_KEY).ok(),
    );

    run_mcp_bridge_io(
        tokio::io::stdin(),
        tokio::io::stdout(),
        endpoint,
        token,
        hook_origin_headers,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Json, Router, routing::post};
    use uuid::Uuid;

    #[test]
    fn build_hook_origin_headers_propagates_provenance_only_from_hook_env() {
        assert!(build_hook_origin_headers(None, None, None).is_empty());
        assert!(build_hook_origin_headers(Some("  ".into()), None, None).is_empty());

        let hdrs = build_hook_origin_headers(
            Some("1".into()),
            Some("hk_post_all".into()),
            Some("tok_abc123456789012345678901234567890".into()),
        );
        assert_eq!(hdrs.len(), 3);
        assert_eq!(
            hdrs[0],
            (orbit_daemon::hooks::HOOK_ORIGIN_HTTP_HEADER, "1".into())
        );
        assert_eq!(
            hdrs[1],
            (
                orbit_daemon::hooks::HOOK_ORIGIN_RULE_HTTP_HEADER,
                "hk_post_all".into()
            )
        );
        assert_eq!(
            hdrs[2],
            (
                orbit_daemon::hooks::HOOK_ORIGIN_TOKEN_HTTP_HEADER,
                "tok_abc123456789012345678901234567890".into()
            )
        );

        let bad = build_hook_origin_headers(
            Some("1".into()),
            Some("hk_bad\r\ninjected".into()),
            Some("tok\nbad".into()),
        );
        assert_eq!(bad.len(), 1);
        assert_eq!(bad[0].0, orbit_daemon::hooks::HOOK_ORIGIN_HTTP_HEADER);
    }

    #[test]
    fn resolve_default_mcp_url_honors_daemon_addr_ipv6_and_wildcard() {
        let tmp = std::env::temp_dir().join(format!("orbit_mcp_addr_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).expect("mkdir");

        std::fs::write(tmp.join("daemon.addr"), "[::1]:7777\n").expect("write ipv6");
        assert_eq!(
            resolve_default_mcp_url(&tmp),
            "http://[::1]:7777/mcp/agents"
        );

        std::fs::write(tmp.join("daemon.addr"), "0.0.0.0:7879\n").expect("write wildcard");
        assert_eq!(
            resolve_default_mcp_url(&tmp),
            "http://127.0.0.1:7879/mcp/agents"
        );

        std::fs::write(tmp.join("daemon.addr"), "127.0.0.2:7880\n").expect("write custom ip");
        assert_eq!(
            resolve_default_mcp_url(&tmp),
            "http://127.0.0.2:7880/mcp/agents"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn mcp_bridge_rejects_oversized_content_length_without_oom() {
        let input = b"Content-Length: 999999999999\r\n\r\n";
        let (mut out_read, out_write) = tokio::io::duplex(4096);
        run_mcp_bridge_io(
            &input[..],
            out_write,
            "http://127.0.0.1:1/mcp/agents".into(),
            "tok".into(),
            Vec::new(),
        )
        .await
        .expect("bridge exits cleanly on oversized Content-Length");

        let mut out_str = String::new();
        out_read.read_to_string(&mut out_str).await.expect("read");
        let parsed: serde_json::Value =
            serde_json::from_str(out_str.trim()).expect("valid json-rpc error");
        assert_eq!(parsed["error"]["code"], -32600);
        assert!(
            parsed["error"]["message"]
                .as_str()
                .unwrap_or("")
                .contains("exceeds maximum allowed")
        );
    }

    #[tokio::test]
    async fn mcp_bridge_dispatches_concurrently_without_head_of_line_blocking() {
        async fn mock_mcp(Json(req): Json<serde_json::Value>) -> Json<serde_json::Value> {
            let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
            let id = req.get("id").cloned().unwrap_or(serde_json::Value::Null);
            if method == "slow_tool" {
                tokio::time::sleep(Duration::from_millis(160)).await;
            }
            Json(serde_json::json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": { "method": method }
            }))
        }

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let srv = tokio::spawn(async move {
            let app = Router::new().route("/mcp/agents", post(mock_mcp));
            let _ = axum::serve(listener, app).await;
        });

        let input = concat!(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"slow_tool\"}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n"
        );
        let (mut out_read, out_write) = tokio::io::duplex(8192);
        run_mcp_bridge_io(
            input.as_bytes(),
            out_write,
            format!("http://{addr}/mcp/agents"),
            "tok".into(),
            Vec::new(),
        )
        .await
        .expect("concurrent bridge run");

        let mut out_str = String::new();
        out_read.read_to_string(&mut out_str).await.expect("read");
        let replies: Vec<serde_json::Value> = out_str
            .lines()
            .filter(|l| !l.trim().is_empty())
            .map(|l| serde_json::from_str(l).expect("valid json line"))
            .collect();
        assert_eq!(replies.len(), 2);
        // `ping` (id=2) MUST finish BEFORE `slow_tool` (id=1), proving zero HoL blocking!
        assert_eq!(replies[0]["id"], 2);
        assert_eq!(replies[1]["id"], 1);
        srv.abort();
    }
}
