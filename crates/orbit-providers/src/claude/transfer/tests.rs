use super::*;
use crate::claude::probe_claude_quota_in_dir;
use uuid::Uuid;

#[tokio::test]
async fn claude_transfer_strips_thinking_drops_empty_envelopes_detects_mid_tool_loop_and_blocks_cwd_collision()
 {
    let root =
        std::env::temp_dir().join(format!("orbit_claude_transfer_{}", Uuid::new_v4().simple()));
    let src_dir = root.join("src_slot");
    let dst_dir = root.join("dst_slot");
    let real_cwd = root.join("work").join("a_b");
    let fake_cwd = root.join("work").join("a-b");
    std::fs::create_dir_all(&real_cwd).expect("mkdir cwd");
    let proj_dir = src_dir
        .join("projects")
        .join(encode_claude_project_dir_name(&real_cwd));
    std::fs::create_dir_all(&proj_dir).expect("mkdir proj");

    let lines = [
        serde_json::json!({
            "uuid": "u1",
            "parentUuid": null,
            "cwd": real_cwd.to_string_lossy(),
            "type": "user",
            "message": {"role": "user", "content": [{"type": "text", "text": "fix bug"}]}
        }),
        serde_json::json!({
            "uuid": "u2_thinking_only",
            "parentUuid": "u1",
            "cwd": real_cwd.to_string_lossy(),
            "type": "assistant",
            "message": {"role": "assistant", "content": [{"type": "thinking", "thinking": "secret"}]}
        }),
        serde_json::json!({
            "uuid": "u3_tool_use",
            "parentUuid": "u2_thinking_only",
            "cwd": real_cwd.to_string_lossy(),
            "type": "assistant",
            "message": {"role": "assistant", "content": [
                {"type": "redacted_thinking", "data": "xyz"},
                {"type": "tool_use", "id": "tool_1", "name": "Bash", "input": {"command": "ls"}}
            ]}
        }),
    ];
    std::fs::write(
        proj_dir.join("sess_1.jsonl"),
        lines
            .iter()
            .map(|v| serde_json::to_string(v).expect("json"))
            .collect::<Vec<_>>()
            .join("\n"),
    )
    .expect("write jsonl");

    // C4: colliding encoded dir (`a_b` vs `a-b`) MUST be blocked by stored `cwd` check!
    let collision = transfer_claude_session(&src_dir, &dst_dir, "sess_1", &fake_cwd);
    assert!(
        collision.is_err(),
        "colliding cwd encoding must be rejected"
    );

    // C1-C3: empty thinking-only envelope dropped, child reparented to u1, mid_tool_loop = true.
    let report =
        transfer_claude_session(&src_dir, &dst_dir, "sess_1", &real_cwd).expect("transfer");
    assert_eq!(report.dropped_empty_envelopes, 1);
    assert_eq!(report.reparented_links, 1);
    assert!(report.mid_tool_loop);

    let out_raw = std::fs::read_to_string(&report.target_jsonl_path).expect("read out");
    assert!(!out_raw.contains("u2_thinking_only") || out_raw.contains("\"parentUuid\":\"u1\""));
    assert!(!out_raw.contains("\"type\":\"thinking\""));
    assert!(!out_raw.contains("redacted_thinking"));
    let out_lines: Vec<Value> = out_raw
        .lines()
        .map(|l| serde_json::from_str(l).expect("parse"))
        .collect();
    assert_eq!(out_lines.len(), 2);
    assert_eq!(out_lines[1]["parentUuid"], json!("u1"));

    // Read-only quota probe reports missing file cleanly without writing anything.
    let empty_probe = probe_claude_quota_in_dir(&dst_dir, Some("slot_2")).await;
    assert_eq!(empty_probe.account_slot_id.as_deref(), Some("slot_2"));
    assert!(empty_probe.error.is_some());

    let _ = std::fs::remove_dir_all(&root);
}
