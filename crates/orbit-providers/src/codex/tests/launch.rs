use super::*;
use crate::codex::requests::{
    CodexThreadOpenMode, build_codex_launch_args, build_codex_thread_open,
};

#[test]
fn launch_args_and_rpc_params_respect_fast_mode() {
    assert_eq!(
        build_codex_launch_args(false, &SessionMode::AcceptEdits),
        vec!["app-server"]
    );
    assert_eq!(
        build_codex_launch_args(true, &SessionMode::AcceptEdits),
        vec!["app-server", "-c", "service_tier=\"fast\""]
    );
    assert_eq!(
        build_codex_launch_args(false, &SessionMode::FullAccess),
        vec![
            "app-server",
            "-c",
            "approval_policy=\"never\"",
            "-c",
            "sandbox_mode=\"danger-full-access\"",
        ]
    );

    let off_thread = build_codex_thread_open(&sample_cfg(false), 1, CodexThreadOpenMode::Start);
    let off_thread = &off_thread["params"];
    assert!(off_thread.get("serviceTier").is_none());
    assert!(off_thread.get("service_tier").is_none());

    let on_thread = build_codex_thread_open(&sample_cfg(true), 2, CodexThreadOpenMode::Start);
    let on_thread = &on_thread["params"];
    assert_eq!(on_thread["serviceTier"], json!("fast"));
    assert!(on_thread.get("service_tier").is_none());

    let mut cfg = sample_cfg(false);
    cfg.model = None;
    let resume_off = build_codex_thread_open(&cfg, 3, CodexThreadOpenMode::Resume("thr_old"));
    let resume_off = &resume_off["params"];
    assert!(resume_off.get("model").is_none());
    assert!(resume_off.get("serviceTier").is_none());
    assert_eq!(resume_off["approvalPolicy"], json!("on-request"));
    assert_eq!(resume_off["sandbox"], json!("workspace-write"));
    cfg.model = Some("gpt-6.1-terra".into());
    cfg.fast_mode = true;
    cfg.mode = SessionMode::FullAccess;
    let resume_on = build_codex_thread_open(&cfg, 4, CodexThreadOpenMode::Resume("thr_old"));
    let resume_on = &resume_on["params"];
    assert_eq!(resume_on["model"], json!("gpt-6.1-terra"));
    assert_eq!(resume_on["serviceTier"], json!("fast"));
    assert_eq!(resume_on["approvalPolicy"], json!("never"));
    assert_eq!(resume_on["sandbox"], json!("danger-full-access"));

    let cfg = sample_cfg(false);
    let turn_uncontrolled_off = build_codex_turn_start_params(
        &cfg,
        "thr_1",
        &SessionMode::AcceptEdits,
        false,
        &Some("gpt-5.4".into()),
        Some(ReasoningEffort::High),
        false,
        false,
        json!([]),
    );
    assert!(turn_uncontrolled_off.get("serviceTier").is_none());

    let turn_on = build_codex_turn_start_params(
        &cfg,
        "thr_1",
        &SessionMode::AcceptEdits,
        false,
        &Some("gpt-5.4".into()),
        Some(ReasoningEffort::High),
        true,
        true,
        json!([]),
    );
    assert_eq!(turn_on["serviceTier"], json!("fast"));

    let turn_explicit_reset = build_codex_turn_start_params(
        &cfg,
        "thr_1",
        &SessionMode::AcceptEdits,
        false,
        &Some("gpt-5.4".into()),
        Some(ReasoningEffort::High),
        false,
        true,
        json!([]),
    );
    assert_eq!(
        turn_explicit_reset
            .as_object()
            .expect("object")
            .get("serviceTier"),
        Some(&Value::Null)
    );
}

#[test]
fn thread_open_preserves_fork_fields_and_resume_overrides() {
    let mut cfg = sample_cfg(true);
    cfg.model = Some("  ".into());
    cfg.system_prompt_append = Some("instructions".into());
    cfg.extra_env
        .insert("ORBIT_STRICT_TOOL_GATING".into(), "1".into());
    let fork = build_codex_thread_open(&cfg, 5, CodexThreadOpenMode::Fork("parent"));
    let start = build_codex_thread_open(&cfg, 6, CodexThreadOpenMode::Start);
    let resume = build_codex_thread_open(&cfg, 7, CodexThreadOpenMode::Resume("parent"));
    assert_eq!(fork["method"], "thread/fork");
    assert_eq!(fork["id"], 5);
    let mut expected = start["params"].clone();
    expected["threadId"] = json!("parent");
    assert_eq!(fork["params"], expected);
    assert_eq!(expected["cwd"], "/repo");
    assert_eq!(expected["ephemeral"], false);
    assert_eq!(expected["model"], "  ");
    assert_eq!(resume["method"], "thread/resume");
    assert_eq!(resume["params"]["excludeTurns"], true);
    for key in ["model", "cwd", "ephemeral"] {
        assert!(resume["params"].get(key).is_none());
    }
    for request in [start, fork, resume] {
        let params = &request["params"];
        assert_eq!(params["approvalPolicy"], "untrusted");
        assert_eq!(params["config"]["developer_instructions"], "instructions");
        assert_eq!(params["serviceTier"], "fast");
    }
}

#[test]
fn codex_plan_mode_turn_start_params_require_model_and_include_effort() {
    let mut cfg = sample_cfg(false);
    cfg.mode = SessionMode::Plan;
    cfg.effort = Some(ReasoningEffort::High);

    // With model + effort: collaborationMode includes required `settings.model` + `reasoning_effort`
    let with_model = build_codex_turn_start_params(
        &cfg,
        "thr_1",
        &SessionMode::Plan,
        false,
        &Some("gpt-5.4".to_string()),
        Some(ReasoningEffort::High),
        false,
        false,
        json!([]),
    );
    assert_eq!(with_model["collaborationMode"]["mode"], json!("plan"));
    assert_eq!(
        with_model["collaborationMode"]["settings"]["model"],
        json!("gpt-5.4")
    );
    assert_eq!(
        with_model["collaborationMode"]["settings"]["reasoning_effort"],
        json!("high")
    );
    assert_eq!(with_model["sandboxPolicy"]["type"], json!("readOnly"));

    // Exiting Plan mode -> Default MUST explicitly emit `collaborationMode: "default"` so
    // Codex app-server does not keep the thread stuck in Plan collaboration mode.
    let exiting_plan = build_codex_turn_start_params(
        &cfg,
        "thr_1",
        &SessionMode::Default,
        true,
        &Some("gpt-5.4".to_string()),
        Some(ReasoningEffort::High),
        false,
        false,
        json!([]),
    );
    assert_eq!(exiting_plan["collaborationMode"]["mode"], json!("default"));
    assert_eq!(
        exiting_plan["collaborationMode"]["settings"]["model"],
        json!("gpt-5.4")
    );
    assert_eq!(
        exiting_plan["collaborationMode"]["settings"]["reasoning_effort"],
        json!("high")
    );
    assert_eq!(
        exiting_plan["sandboxPolicy"]["type"],
        json!("workspaceWrite")
    );

    // With model but no effort: omits `reasoning_effort`, keeps `model`
    let with_model_no_effort = build_codex_turn_start_params(
        &cfg,
        "thr_1",
        &SessionMode::Plan,
        false,
        &Some("gpt-5.4".to_string()),
        None,
        false,
        false,
        json!([]),
    );
    assert_eq!(
        with_model_no_effort["collaborationMode"]["settings"]["model"],
        json!("gpt-5.4")
    );
    assert!(
        with_model_no_effort["collaborationMode"]["settings"]
            .get("reasoning_effort")
            .is_none()
    );

    // Without model (None or empty): omit `collaborationMode` so app-server never rejects with missing `model`
    for empty_model in [None, Some(String::new()), Some("   ".to_string())] {
        let without_model = build_codex_turn_start_params(
            &cfg,
            "thr_1",
            &SessionMode::Plan,
            false,
            &empty_model,
            Some(ReasoningEffort::Medium),
            false,
            false,
            json!([]),
        );
        assert!(
            without_model.get("collaborationMode").is_none(),
            "must omit collaborationMode when model is unset/empty"
        );
        assert_eq!(without_model["sandboxPolicy"]["type"], json!("readOnly"));
    }
}
