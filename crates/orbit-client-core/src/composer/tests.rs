use super::*;

#[test]
fn slash_commands_filters_platform_and_query() {
    let desktop = slash_commands(ClientPlatform::Desktop);
    let ios = slash_commands(ClientPlatform::Ios);
    let android = slash_commands(ClientPlatform::Android);
    assert!(
        desktop
            .iter()
            .any(|c| c.id == "files" && c.shortcut_key.is_none())
    );
    assert!(
        desktop
            .iter()
            .any(|c| c.id == "auto" && c.command == "/auto" && c.icon_key == "shield_check")
    );
    assert!(
        desktop
            .iter()
            .any(|c| c.id == "edits" && c.command == "/edits" && c.icon_key == "file_pen")
    );
    assert!(ios.iter().any(|c| c.id == "files"));
    assert!(!ios.iter().any(|c| c.id == "browser"));
    assert!(!android.iter().any(|c| c.id == "files"));
    assert!(ios.iter().any(|c| c.id == "btw"));

    let rev = filter_slash_commands("audit", ClientPlatform::Harmony);
    assert_eq!(rev.len(), 2);
    assert_eq!(rev[0].id, "review");
    assert_eq!(rev[1].id, "orbit-advisor");
}

#[test]
fn compose_prompt_handles_btw_plan_review_compact_and_inline_badges() {
    let btw = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text: "  /btw how does cache work? ".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(btw.is_btw);
    assert_eq!(btw.btw_question.as_deref(), Some("how does cache work?"));

    let compact_claude = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text: "/compact focus on auth".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(compact_claude.is_compact);
    assert_eq!(compact_claude.wire_prompt, "/compact focus on auth");

    let compact_codex = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Codex,
            raw_text: "/compact".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(compact_codex.is_compact);
    assert_eq!(compact_codex.wire_prompt, "/compact");

    let compact_codex_focus = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Codex,
            raw_text: "/compact preserve auth schema".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(compact_codex_focus.is_compact);
    assert_eq!(
        compact_codex_focus.wire_prompt,
        "/compact preserve auth schema"
    );
    assert!(
        !compact_codex_focus
            .wire_prompt
            .contains("<WORKFLOW_INSTRUCTION")
    );

    let compact_pi_focus = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Pi,
            raw_text: "/compact keep test matrix".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(compact_pi_focus.is_compact);
    assert_eq!(compact_pi_focus.wire_prompt, "/compact keep test matrix");

    let compact_acp = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Acp,
            raw_text: "/compact focus on auth".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(compact_acp.is_compact);
    assert!(
        compact_acp
            .wire_prompt
            .contains("<WORKFLOW_INSTRUCTION command=\"/compact\">")
    );

    // Review auto-attaches working diff & avoids duplicate inline @badge
    let utf8_diff = format!("+{}", "汉".repeat(5000));
    let review = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Codex,
            raw_text: "check @stage.rs".into(),
            explicit_directive: Some(SlashDirective::Review),
            host_id: Some("h1".into()),
            cwd: Some("/repo".into()),
            contexts: vec![ComposerContextInput::WorkspaceFile {
                path: "src/stage.rs".into(),
            }],
            quotes: vec![ComposerQuoteInput {
                path: "src/stage.rs".into(),
                line_number: Some(42),
                code: "let x = 1;".into(),
            }],
            pastes: Vec::new(),
        },
        Some(&utf8_diff),
        None,
    );
    assert_eq!(review.badges.len(), 2); // /review + quote (inline @stage.rs suppressed)
    assert!(review.wire_prompt.contains("Working Tree Diff"));
    assert!(review.wire_prompt.contains("Reference `src/stage.rs:42`"));
}

#[test]
fn rank_mention_candidates_boosts_git_modified_and_exact_basename() {
    let ranked = rank_mention_candidates(
        "stage",
        &[
            "crates/app/src/old_stage.rs".into(),
            "crates/app/src/stage.rs".into(),
            "crates/app/src/other.rs".into(),
        ],
        &[("crates/app/src/old_stage.rs".into(), "M".into())],
        10,
    );
    // `@staged-diff` starts with "stage", followed by exact stem match `stage.rs` (115) > modified `old_stage.rs` (92)
    assert_eq!(ranked[0].token_label, "@staged-diff");
    let files: Vec<_> = ranked.iter().filter(|c| c.kind == "file").collect();
    assert_eq!(files[0].file_path, "crates/app/src/stage.rs");
    assert_eq!(files[1].file_path, "crates/app/src/old_stage.rs");
    assert_eq!(files[1].git_status, "M");
    assert!(!ranked.iter().any(|c| c.file_path.ends_with("other.rs")));
}

#[test]
fn compose_prompt_populates_paths_only_on_file_image_and_quote_badges() {
    let composed = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text: "/plan check this".into(),
            explicit_directive: None,
            host_id: Some("h1".into()),
            cwd: Some("/repo".into()),
            contexts: vec![
                ComposerContextInput::Image {
                    path: "/Users/test/.orbit/attachments/img.png".into(),
                    filename: "img.png".into(),
                },
                ComposerContextInput::WorkspaceFile {
                    path: "crates/app/src/lib.rs".into(),
                },
                ComposerContextInput::GitDiff {
                    staged: false,
                    label: "Working Tree Diff".into(),
                    diff_text: None,
                },
                ComposerContextInput::TerminalOutput {
                    label: "Terminal output (10 lines)".into(),
                    content: "ok".into(),
                },
            ],
            quotes: vec![ComposerQuoteInput {
                path: "src/main.rs".into(),
                line_number: Some(12),
                code: "let x = 1;".into(),
            }],
            pastes: vec![ComposerPasteInput {
                label: "Pasted snippet".into(),
                filename: None,
                content: "abc".into(),
            }],
        },
        None,
        None,
    );

    assert_eq!(composed.badges.len(), 7);
    assert_eq!(composed.badges[0].kind, "slash");
    assert_eq!(composed.badges[0].path, None);
    assert_eq!(composed.badges[1].kind, "image");
    assert_eq!(
        composed.badges[1].path.as_deref(),
        Some("/Users/test/.orbit/attachments/img.png")
    );
    assert_eq!(composed.badges[2].kind, "file");
    assert_eq!(
        composed.badges[2].path.as_deref(),
        Some("crates/app/src/lib.rs")
    );
    assert_eq!(composed.badges[3].kind, "git_diff");
    assert_eq!(composed.badges[3].path, None);
    assert_eq!(composed.badges[4].kind, "terminal");
    assert_eq!(composed.badges[4].path, None);
    assert_eq!(composed.badges[5].kind, "quote");
    assert_eq!(composed.badges[5].path.as_deref(), Some("src/main.rs:12"));
    assert_eq!(composed.badges[6].kind, "paste");
    assert_eq!(composed.badges[6].path, None);
}

#[test]
fn orchestration_slash_directives_parse_serialize_and_render_instructions() {
    assert_eq!(
        parse_leading_slash_directive("/orbit-handoff delegate tests"),
        (
            Some(SlashDirective::OrbitHandoff),
            "delegate tests".to_string()
        )
    );
    assert_eq!(
        parse_leading_slash_directive("/orbit split work"),
        (Some(SlashDirective::Orbit), "split work".to_string())
    );
    assert_eq!(
        parse_leading_slash_directive("/orbit-committee design review"),
        (
            Some(SlashDirective::OrbitCommittee),
            "design review".to_string()
        )
    );
    assert_eq!(
        parse_leading_slash_directive("/orbit-advisor check locking"),
        (
            Some(SlashDirective::OrbitAdvisor),
            "check locking".to_string()
        )
    );

    assert_eq!(
        serde_json::to_string(&SlashDirective::OrbitHandoff)
            .ok()
            .as_deref(),
        Some("\"orbit-handoff\"")
    );

    let catalog = slash_commands(ClientPlatform::Desktop);
    for id in ["orbit", "orbit-handoff", "orbit-committee", "orbit-advisor"] {
        assert!(catalog.iter().any(|c| c.id == id), "missing {id}");
    }

    assert!(build_workflow_instruction(SlashDirective::Orbit).contains("command=\"/orbit\""));
    assert!(
        build_workflow_instruction(SlashDirective::OrbitHandoff)
            .contains("command=\"/orbit-handoff\"")
    );
    assert!(
        build_workflow_instruction(SlashDirective::OrbitCommittee)
            .contains("command=\"/orbit-committee\"")
    );
    assert!(
        build_workflow_instruction(SlashDirective::OrbitAdvisor)
            .contains("command=\"/orbit-advisor\"")
    );
    assert!(build_workflow_instruction(SlashDirective::Goal).contains("command=\"/goal\""));
    assert!(build_workflow_instruction(SlashDirective::Goal).contains("orbit_goal"));

    let goal_composed = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Codex,
            raw_text: "/goal Fix all failing tests and open a PR".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert_eq!(
        goal_composed.effective_directive,
        Some(SlashDirective::Goal)
    );
    assert_eq!(
        goal_composed.display_prompt,
        "Fix all failing tests and open a PR"
    );
    assert!(
        goal_composed
            .badges
            .iter()
            .any(|b| b.kind == "slash" && b.label == "/goal")
    );
    assert!(goal_composed.wire_prompt.contains("command=\"/goal\""));
    assert!(
        !goal_composed.display_prompt.contains("Budget:"),
        "user display bubble must never leak internal budget scaffolding"
    );
}

#[test]
fn escaped_leading_slash_commands_bypass_dispatch_verbatim() {
    // Matches Claude Code & Codex behavior: leading `\/...` skips slash command dispatch and
    // preserves the user's text verbatim so underlying provider CLIs (`claude`, `agy`, `codex`,
    // `pi`) also do not re-interpret `/compact`, `/plan`, or `/goal` as native slash commands.
    for raw in [
        "\\/plan explain how plan mode works",
        "\\/btw what is btw?",
        "\\/goal compare clients",
        "\\/fork not a fork",
        "\\/fast not fast mode",
        "\\/compact",
        "\\/compact not compact",
        "explain /goal and /plan in prose",
    ] {
        let composed = compose_prompt(
            &ComposePromptRequest {
                provider: ProviderKind::Antigravity,
                raw_text: raw.into(),
                explicit_directive: None,
                host_id: None,
                cwd: None,
                contexts: Vec::new(),
                pastes: Vec::new(),
                quotes: Vec::new(),
            },
            None,
            None,
        );
        assert_eq!(composed.effective_directive, None, "raw={raw}");
        assert!(!composed.is_btw && !composed.is_fork && !composed.is_compact);
        assert_eq!(composed.fast_mode_action, None);
        assert_eq!(composed.display_prompt, raw);
        assert_eq!(composed.wire_prompt, raw);
    }
}

#[test]
fn fork_slash_command_parses_same_dir_worktree_branch_and_prompt() {
    let catalog = slash_commands(ClientPlatform::Desktop);
    assert!(
        catalog
            .iter()
            .any(|c| c.id == "fork" && c.command == "/fork")
    );
    assert!(!filter_slash_commands("fork", ClientPlatform::Ios).is_empty());

    let same_dir = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text: "  /fork  ".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(same_dir.is_fork);
    assert!(!same_dir.fork_worktree);
    assert!(same_dir.fork_branch.is_none());
    assert!(same_dir.fork_prompt.is_none());
    assert!(!same_dir.is_empty);

    let wt = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Codex,
            raw_text: "/fork worktree --branch feat/alt Try implementing approach B".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(wt.is_fork);
    assert!(wt.fork_worktree);
    assert_eq!(wt.fork_branch.as_deref(), Some("feat/alt"));
    assert_eq!(
        wt.fork_prompt.as_deref(),
        Some("Try implementing approach B")
    );

    let wt_only = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Antigravity,
            raw_text: "/fork worktree".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert!(wt_only.is_fork);
    assert!(wt_only.fork_worktree);
    assert!(wt_only.fork_branch.is_none());
    assert!(wt_only.fork_prompt.is_none());

    // Non-fork command prefix does not false-trigger
    assert!(parse_leading_fork_command("/forking something").is_none());
}

#[test]
fn fast_mode_slash_command_parses_and_filters() {
    let filtered = filter_slash_commands("fast", ClientPlatform::Desktop);
    assert!(
        filtered
            .iter()
            .any(|c| c.id == "fast" && c.command == "/fast")
    );
    assert_eq!(
        parse_fast_mode_slash_command("/fast"),
        Some(FastModeSlashAction::Toggle)
    );
    assert_eq!(
        parse_fast_mode_slash_command("  /FAST  on "),
        Some(FastModeSlashAction::Enable)
    );
    assert_eq!(
        parse_fast_mode_slash_command("/fast off"),
        Some(FastModeSlashAction::Disable)
    );
    assert_eq!(parse_fast_mode_slash_command("/faster"), None);
    assert_eq!(parse_fast_mode_slash_command("/fast invalid arg"), None);

    let composed = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::Codex,
            raw_text: "/fast on".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: Vec::new(),
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );
    assert_eq!(composed.fast_mode_action, Some(FastModeSlashAction::Enable));
    assert!(!composed.is_empty);
    assert!(composed.wire_prompt.is_empty());
}

#[test]
fn compose_prompt_emits_canonical_pdf_audio_video_lines_and_badges() {
    let composed = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text: "Summarize these attachments".into(),
            explicit_directive: None,
            host_id: Some("h1".into()),
            cwd: Some("/repo".into()),
            contexts: vec![
                ComposerContextInput::Pdf {
                    path: "/tmp/att/spec.pdf".into(),
                    filename: "spec.pdf".into(),
                },
                ComposerContextInput::Audio {
                    path: "/tmp/att/note.mp3".into(),
                    filename: "note.mp3".into(),
                },
                ComposerContextInput::Video {
                    path: "/tmp/att/demo.mp4".into(),
                    filename: "demo.mp4".into(),
                },
                ComposerContextInput::StagedFile {
                    path: "/tmp/att/clip.webm".into(),
                    filename: "clip.webm".into(),
                },
            ],
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );

    assert!(
        composed
            .wire_prompt
            .contains("Attached PDF file: `/tmp/att/spec.pdf`")
    );
    assert!(
        composed
            .wire_prompt
            .contains("Attached audio file: `/tmp/att/note.mp3`")
    );
    assert!(
        composed
            .wire_prompt
            .contains("Attached video file: `/tmp/att/demo.mp4`")
    );
    assert!(
        composed
            .wire_prompt
            .contains("Attached video file: `/tmp/att/clip.webm`")
    );
    assert_eq!(composed.badges.len(), 4);
    assert_eq!(composed.badges[0].kind, "pdf");
    assert_eq!(composed.badges[1].kind, "audio");
    assert_eq!(composed.badges[2].kind, "video");
    assert_eq!(composed.badges[3].kind, "video");
}

#[test]
fn compose_prompt_renders_code_symbol_ref_blocks_and_inline_badge_suppression() {
    let composed = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text: "Explain how @search_workspace_symbols ranks hits".into(),
            explicit_directive: None,
            host_id: Some("h1".into()),
            cwd: Some("/repo".into()),
            contexts: vec![
                ComposerContextInput::CodeSymbol {
                    name: "search_workspace_symbols".into(),
                    symbol_kind: "fn".into(),
                    path: "crates/orbit-daemon/src/symbols.rs".into(),
                    start_line: 42,
                    end_line: 46,
                    signature: Some("pub async fn search_workspace_symbols(...)".into()),
                    container: Some("WorkspaceSymbolIndex".into()),
                    language: "rust".into(),
                    snippet: Some(
                        "42 | pub async fn search_workspace_symbols() {\n43 | }\n".into(),
                    ),
                },
                ComposerContextInput::CodeSymbol {
                    name: "OrbitEngine".into(),
                    symbol_kind: "struct".into(),
                    path: "crates/orbit-daemon/src/lib.rs".into(),
                    start_line: 10,
                    end_line: 10,
                    signature: Some("pub struct OrbitEngine".into()),
                    container: None,
                    language: "rust".into(),
                    snippet: None,
                },
            ],
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );

    assert!(composed.wire_prompt.contains(
        "<SYMBOL_REF path=\"crates/orbit-daemon/src/symbols.rs\" lines=\"L42-L46\" kind=\"fn\" name=\"search_workspace_symbols\" container=\"WorkspaceSymbolIndex\">"
    ));
    assert!(
        composed
            .wire_prompt
            .contains("42 | pub async fn search_workspace_symbols() {")
    );
    assert!(composed.wire_prompt.contains(
        "<SYMBOL_REF path=\"crates/orbit-daemon/src/lib.rs\" lines=\"L10\" kind=\"struct\" name=\"OrbitEngine\">"
    ));
    assert!(composed.wire_prompt.contains("pub struct OrbitEngine"));
    // Inline `@search_workspace_symbols` suppresses duplicate badge; non-inline `OrbitEngine` emits badge
    assert_eq!(composed.badges.len(), 1);
    assert_eq!(composed.badges[0].kind, "symbol");
    assert_eq!(composed.badges[0].label, "@OrbitEngine");
    assert_eq!(
        composed.badges[0].path.as_deref(),
        Some("crates/orbit-daemon/src/lib.rs:10")
    );
}

#[test]
fn compose_prompt_escapes_symbol_xml_attributes_fences_and_token_boundaries() {
    let long_sig = format!("fn evil<T>(a: &str) -> \"ok\" {}", "x".repeat(1400));
    let composed = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text: "Inspect @run_turn without mentioning the shorter symbol".into(),
            explicit_directive: None,
            host_id: Some("h1".into()),
            cwd: Some("/repo".into()),
            contexts: vec![
                ComposerContextInput::CodeSymbol {
                    name: "run".into(),
                    symbol_kind: "fn<\"&>".into(),
                    path: "src/a&b\"<c>\n.rs".into(),
                    start_line: 0,
                    end_line: 0,
                    signature: Some("fn run()".into()),
                    container: Some("Box<T & \"U\">\r\nInner".into()),
                    language: "rust\n```</SYMBOL_REF>".into(),
                    snippet: Some(
                        "1 | ```\n2 | let x = \"</SYMBOL_REF> and </symbol_ref>\";\n3 | ```".into(),
                    ),
                },
                ComposerContextInput::CodeSymbol {
                    name: "sig_only".into(),
                    symbol_kind: "fn".into(),
                    path: "src/sig.rs".into(),
                    start_line: 5,
                    end_line: 5,
                    signature: Some(long_sig),
                    container: None,
                    language: "c++".into(),
                    snippet: None,
                },
            ],
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );

    // XML attributes fully escaped (&, ", <, >, \r, \n)
    assert!(composed.wire_prompt.contains(
        "path=\"src/a&amp;b&quot;&lt;c&gt;&#10;.rs\" lines=\"L1\" kind=\"fn&lt;&quot;&amp;&gt;\" name=\"run\" container=\"Box&lt;T &amp; &quot;U&quot;&gt;&#13;&#10;Inner\""
    ));
    // Dynamic 4-backtick fence wraps triple-backtick snippet & sanitized language tag
    assert!(composed.wire_prompt.contains("````rustSYMBOL_REF\n"));
    assert!(composed.wire_prompt.contains("\n````\n</SYMBOL_REF>"));
    // Embedded `</SYMBOL_REF>` and `</symbol_ref>` neutralized inside snippet body
    assert!(!composed.wire_prompt.contains("let x = \"</SYMBOL_REF>"));
    assert!(composed.wire_prompt.contains("<\\/SYMBOL_REF>"));
    assert!(composed.wire_prompt.contains("<\\/symbol_ref>"));
    // Signature fallback clipped to <= 1_000 bytes
    assert!(composed.wire_prompt.contains("```c++\nfn evil<T>"));
    assert!(composed.wire_prompt.len() < 2_500);
    // `@run_turn` must NOT suppress the badge for `@run`
    assert!(
        composed
            .badges
            .iter()
            .any(|b| b.kind == "symbol" && b.label == "@run")
    );
}

#[test]
fn compose_prompt_renders_dom_element_chip_and_block() {
    let mut attrs = std::collections::BTreeMap::new();
    attrs.insert("id".into(), "checkout-btn".into());
    attrs.insert("data-testid".into(), "checkout".into());
    let composed = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text: "Make this button disabled while submitting.".into(),
            explicit_directive: None,
            host_id: None,
            cwd: None,
            contexts: vec![ComposerContextInput::DomElement {
                selector: "button#checkout-btn".into(),
                tag: "button".into(),
                text_preview: "Pay now".into(),
                attributes: attrs,
                computed_box: Some(orbit_protocol::PickedElementBox {
                    x: 24.0,
                    y: 80.0,
                    width: 140.0,
                    height: 36.0,
                }),
                outer_html_excerpt: "<button id=\"checkout-btn\">Pay now</button>".into(),
                page_url: "http://localhost:5173/cart".into(),
            }],
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );

    assert!(composed.badges.iter().any(|b| {
        b.kind == "element"
            && b.label == "@element button#checkout-btn"
            && b.path.as_deref() == Some("http://localhost:5173/cart")
    }));
    assert!(composed.wire_prompt.contains(
        "<DOM_ELEMENT selector=\"button#checkout-btn\" tag=\"button\" page_url=\"http://localhost:5173/cart\" box=\"24,80 140x36\">"
    ));
    assert!(composed.wire_prompt.contains("Text: Pay now"));
    assert!(
        composed
            .wire_prompt
            .contains("<button id=\"checkout-btn\">Pay now</button>")
    );
}

#[test]
fn rank_mention_candidates_supports_folder_pr_and_https_web_mentions() {
    let files = vec![
        "apps/desktop/src/components/composer/omni-composer.tsx".into(),
        "apps/desktop/src/components/markdown-blocks.tsx".into(),
        "crates/orbit-daemon/src/skills_manager.rs".into(),
    ];

    // 1. `@folder:` lists workspace directories with file counts
    let folders = rank_mention_candidates("folder:apps", &files, &[], 10);
    assert!(!folders.is_empty());
    assert!(folders.iter().all(|c| c.kind == "folder"));
    assert!(
        folders
            .iter()
            .any(|c| c.file_path == "apps/desktop/src/components" && c.subtitle == "2 files")
    );

    // 2. `@pr` matches the active GitHub PR candidate
    let pr_hits = rank_mention_candidates("pr", &files, &[], 10);
    assert!(
        pr_hits
            .iter()
            .any(|c| c.kind == "pr" && c.token_label == "@pr")
    );

    // 3. `@web:https://...` validates explicit HTTPS URL and rejects plain HTTP / SSRF schemes
    let web_hits = rank_mention_candidates("web:https://docs.rs/tokio/latest", &files, &[], 10);
    assert_eq!(web_hits.len(), 1);
    assert_eq!(web_hits[0].kind, "web");
    assert_eq!(web_hits[0].file_path, "https://docs.rs/tokio/latest");

    assert!(is_valid_https_reference_url(
        "https://github.com/org/repo/pull/42"
    ));
    assert!(!is_valid_https_reference_url(
        "http://169.254.169.254/latest/meta-data"
    ));
    assert!(!is_valid_https_reference_url("file:///etc/passwd"));
    assert!(!is_valid_https_reference_url(
        "https://user:pass@example.com"
    ));
}

#[test]
fn compose_prompt_renders_folder_pr_and_web_context_blocks_safely() {
    let composed = compose_prompt(
        &ComposePromptRequest {
            provider: ProviderKind::ClaudeCode,
            raw_text:
                "Audit @folder:crates/orbit-daemon alongside @pr#61 and @web:https://docs.rs/tokio"
                    .into(),
            explicit_directive: None,
            host_id: Some("h1".into()),
            cwd: Some("/repo".into()),
            contexts: vec![
                ComposerContextInput::WorkspaceFolder {
                    path: "crates/orbit-daemon".into(),
                    file_count: 14,
                    tree_summary: Some("- src/lib.rs\n- src/skills_manager.rs".into()),
                },
                ComposerContextInput::PullRequest {
                    number: 61,
                    title: "Release v0.10.3".into(),
                    url: Some("https://github.com/org/orbit/pull/61".into()),
                    state: Some("OPEN".into()),
                    head_ref: Some("feat/b3".into()),
                    base_ref: Some("main".into()),
                    summary: Some("Checks: 4 passing, 0 failing".into()),
                },
                ComposerContextInput::WebUrl {
                    url: "https://docs.rs/tokio".into(),
                    label: Some("docs.rs/tokio".into()),
                },
                ComposerContextInput::WebUrl {
                    url: "http://127.0.0.1:8080/internal".into(),
                    label: None,
                },
            ],
            quotes: Vec::new(),
            pastes: Vec::new(),
        },
        None,
        None,
    );

    assert!(
        composed
            .wire_prompt
            .contains("<FOLDER_REF path=\"crates/orbit-daemon\" files=\"14\">")
    );
    assert!(composed.wire_prompt.contains("src/skills_manager.rs"));
    assert!(composed.wire_prompt.contains("<PR_REF number=\"61\" title=\"Release v0.10.3\" state=\"OPEN\" head=\"feat/b3\" base=\"main\""));
    assert!(
        composed
            .wire_prompt
            .contains("<WEB_REF url=\"https://docs.rs/tokio\">")
    );
    assert!(!composed.wire_prompt.contains("127.0.0.1:8080"));
    // All three were explicitly inline-mentioned so no duplicate badges are emitted
    assert!(composed.badges.is_empty());
}

#[test]
fn resolve_prompt_dispatch_mode_aligns_queue_and_steer_and_degrades_legacy_interrupt() {
    use orbit_protocol::ActiveTurnSendBehavior;
    assert_eq!(
        resolve_prompt_dispatch_mode(false, false, ActiveTurnSendBehavior::Steer),
        PromptDispatchMode::Direct
    );
    assert_eq!(
        resolve_prompt_dispatch_mode(true, false, ActiveTurnSendBehavior::Queue),
        PromptDispatchMode::Queue
    );
    assert_eq!(
        resolve_prompt_dispatch_mode(true, false, ActiveTurnSendBehavior::Steer),
        PromptDispatchMode::Steer
    );
    assert_eq!(
        resolve_prompt_dispatch_mode(
            true,
            false,
            ActiveTurnSendBehavior::from_lossy_str("interrupt")
        ),
        PromptDispatchMode::Queue
    );
    // Option-A permission-gate invariant: awaiting approval ALWAYS queues even in Steer mode.
    assert_eq!(
        resolve_prompt_dispatch_mode(true, true, ActiveTurnSendBehavior::Steer),
        PromptDispatchMode::Queue
    );
    assert_eq!(
        resolve_prompt_dispatch_mode(false, true, ActiveTurnSendBehavior::Steer),
        PromptDispatchMode::Queue
    );
}
