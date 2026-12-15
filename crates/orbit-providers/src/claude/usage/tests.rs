use super::*;
use serde_json::json;

#[test]
fn select_dominant_claude_model_picks_highest_token_volume_not_alphabetical() {
    // "claude-haiku-4-5" sorts alphabetically before "claude-opus-4-6",
    // but Opus dominates token volume and must be chosen for pricing.
    let result_val = json!({
        "type": "result",
        "modelUsage": {
            "claude-haiku-4-5": {
                "inputTokens": 400,
                "outputTokens": 120,
                "cacheReadInputTokens": 0,
                "cacheCreationInputTokens": 0
            },
            "claude-opus-4-6": {
                "inputTokens": 12000,
                "outputTokens": 3500,
                "cacheReadInputTokens": 45000,
                "cacheCreationInputTokens": 2000
            }
        }
    });
    assert_eq!(
        select_dominant_claude_model(&result_val).as_deref(),
        Some("claude-opus-4-6")
    );

    let assistant_ev = json!({
        "type": "assistant",
        "message": {
            "usage": {
                "input_tokens": 1200,
                "cache_read_input_tokens": 38000,
                "cache_creation_input_tokens": 800
            }
        }
    });
    assert_eq!(
        extract_claude_message_prompt_tokens(&assistant_ev),
        Some(40_000)
    );
}

#[test]
fn dominant_model_breaks_saturated_token_ties_by_name() {
    let frame = json!({
        "modelUsage": {
            "model-b": { "input_tokens": u64::MAX, "output_tokens": 1 },
            "model-a": { "inputTokens": u64::MAX },
        }
    });
    assert_eq!(
        select_dominant_claude_model(&frame).as_deref(),
        Some("model-b")
    );
}

#[test]
fn extract_claude_result_usages_splits_multi_model_subagent_tokens() {
    let result_frame = json!({
        "type": "result",
        "usage": {
            "input_tokens": 3000,
            "output_tokens": 900,
            "cache_read_input_tokens": 95000,
            "cache_creation_input_tokens": 12000
        },
        "modelUsage": {
            "claude-opus-4-6": {
                "inputTokens": 3000,
                "outputTokens": 900,
                "cacheReadInputTokens": 95000,
                "cacheCreationInputTokens": 12000,
                "contextWindow": 200000
            },
            "claude-haiku-4-5-20251001": {
                "inputTokens": 4500,
                "outputTokens": 1100,
                "cacheReadInputTokens": 42000,
                "cacheCreationInputTokens": 6000,
                "contextWindow": 200000
            }
        }
    });

    let (primary, extras) = ClaudeResultUsageTracker::new(false).extract_turn_usages(
        &result_frame,
        None,
        ClaudeUsageQuad::default(),
    );
    let primary = primary.expect("primary usage");
    assert_eq!(primary.model.as_deref(), Some("claude-opus-4-6"));
    assert_eq!(primary.context_window, Some(200_000));
    assert_eq!(
        primary.quad,
        ClaudeUsageQuad {
            input: 3_000,
            output: 900,
            cache_read: 95_000,
            cache_write: 12_000,
        }
    );
    assert_eq!(
        extras,
        vec![ClaudeTurnAuxUsage {
            model: "claude-haiku-4-5-20251001".into(),
            quad: ClaudeUsageQuad {
                input: 4_500,
                output: 1_100,
                cache_read: 42_000,
                cache_write: 6_000,
            },
            reported_cost_usd: None,
        }]
    );
}

#[test]
fn claude_model_suffix_preserves_multibyte_names() {
    assert_eq!(strip_claude_1m_suffix(" 模型测试 "), "模型测试");
    assert_eq!(strip_claude_1m_suffix(" 模型测试 [1M] "), "模型测试");
}

#[test]
fn extract_claude_result_usages_prefers_1m_opus_root_over_heavier_haiku_subagents() {
    let result_frame = json!({
        "type": "result",
        "usage": {
            "input_tokens": 2_200,
            "output_tokens": 600,
            "cache_read_input_tokens": 45_000,
            "cache_creation_input_tokens": 4_000
        },
        "modelUsage": {
            "claude-opus-4-6[1m]": {
                "inputTokens": 2_200,
                "outputTokens": 600,
                "cacheReadInputTokens": 45_000,
                "cacheCreationInputTokens": 4_000,
                "contextWindow": 1_000_000
            },
            "claude-haiku-4-5-20251001": {
                "inputTokens": 18_000,
                "outputTokens": 5_400,
                "cacheReadInputTokens": 320_000,
                "cacheCreationInputTokens": 28_000,
                "contextWindow": 200_000
            }
        }
    });

    // Root `/message/model` often omits `[1m]`; stripped `[1m]` matching must still select
    // `claude-opus-4-6[1m]` (1M window) as primary and emit Haiku as `SubagentTurnUsage`.
    let (primary, extras) = ClaudeResultUsageTracker::new(false).extract_turn_usages(
        &result_frame,
        Some("claude-opus-4-6"),
        ClaudeUsageQuad::default(),
    );
    let primary = primary.expect("primary usage");
    assert_eq!(primary.model.as_deref(), Some("claude-opus-4-6[1m]"));
    assert_eq!(primary.context_window, Some(1_000_000));
    assert_eq!(
        primary.quad,
        ClaudeUsageQuad {
            input: 2_200,
            output: 600,
            cache_read: 45_000,
            cache_write: 4_000,
        }
    );
    assert_eq!(
        extras,
        vec![ClaudeTurnAuxUsage {
            model: "claude-haiku-4-5-20251001".into(),
            quad: ClaudeUsageQuad {
                input: 18_000,
                output: 5_400,
                cache_read: 320_000,
                cache_write: 28_000,
            },
            reported_cost_usd: None,
        }]
    );
}

#[test]
fn claude_official_cost_uses_model_cost_for_auxiliary_usage() {
    let cost_for = |frame: Value| {
        let (primary, extras) = ClaudeResultUsageTracker::new(false).extract_turn_usages(
            &frame,
            Some("claude-opus-4-6"),
            ClaudeUsageQuad::default(),
        );
        (primary.expect("primary usage").reported_cost_usd, extras)
    };
    let (primary, extras) = cost_for(json!({
        "total_cost_usd": 0.142,
        "modelUsage": {
            "claude-opus-4-6": { "inputTokens": 1, "costUSD": 0.142 }
        }
    }));
    assert_eq!(primary, Some(0.142));
    assert!(extras.is_empty());

    // A turn with subagents reports their costs separately from the primary model.
    let (primary, extras) = cost_for(json!({
        "total_cost_usd": 0.250,
        "modelUsage": {
            "claude-opus-4-6": { "inputTokens": 1, "costUSD": 0.190 },
            "claude-haiku-4-5": { "outputTokens": 1, "costUSD": 0.060 }
        }
    }));
    assert_eq!(primary, Some(0.190));
    assert_eq!(extras.len(), 1);
    assert_eq!(extras[0].reported_cost_usd, Some(0.060));
}

#[test]
fn claude_result_usage_tracker_diffs_cumulative_multi_turn_model_usage_and_skips_idle_aux_models() {
    let mut tracker = ClaudeResultUsageTracker::new(false);

    let turn1 = json!({
        "type": "result",
        "total_cost_usd": 2.9270,
        "usage": {
            "input_tokens": 8_120,
            "output_tokens": 58_160,
            "cache_read_input_tokens": 547_015,
            "cache_creation_input_tokens": 168_085
        },
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 8_120,
                "outputTokens": 58_160,
                "cacheReadInputTokens": 547_015,
                "cacheCreationInputTokens": 168_085,
                "costUSD": 2.8186,
                "contextWindow": 1_000_000
            },
            "deepseek-v4.1-flash": {
                "inputTokens": 247_359,
                "outputTokens": 37_797,
                "cacheReadInputTokens": 0,
                "cacheCreationInputTokens": 0,
                "costUSD": 0.1084,
                "contextWindow": 200_000
            }
        }
    });
    let (p1, a1) =
        tracker.extract_turn_usages(&turn1, Some("claude-opus-5-5"), ClaudeUsageQuad::default());
    let p1 = p1.expect("turn 1 primary");
    assert_eq!(p1.model.as_deref(), Some("claude-opus-5-5"));
    assert_eq!(p1.context_window, Some(1_000_000));
    assert_eq!(
        p1.quad,
        ClaudeUsageQuad {
            input: 8_120,
            output: 58_160,
            cache_read: 547_015,
            cache_write: 168_085,
        }
    );
    assert!((p1.reported_cost_usd.expect("p1 cost") - 2.8186).abs() < 1e-9);
    assert_eq!(a1.len(), 1);
    assert_eq!(a1[0].model, "deepseek-v4.1-flash");
    assert_eq!(
        a1[0].quad,
        ClaudeUsageQuad {
            input: 247_359,
            output: 37_797,
            cache_read: 0,
            cache_write: 0,
        }
    );
    assert!((a1[0].reported_cost_usd.expect("a1 cost") - 0.1084).abs() < 1e-9);

    // Turn 2: primary grows monotonically, auxiliary model stays identical -> aux MUST NOT re-emit.
    let turn2 = json!({
        "type": "result",
        "total_cost_usd": 3.1948,
        "usage": {
            "input_tokens": 132,
            "output_tokens": 4_118,
            "cache_read_input_tokens": 114_372,
            "cache_creation_input_tokens": 17_109
        },
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 8_252,
                "outputTokens": 62_278,
                "cacheReadInputTokens": 661_387,
                "cacheCreationInputTokens": 185_194,
                "costUSD": 3.0864,
                "contextWindow": 1_000_000
            },
            "deepseek-v4.1-flash": {
                "inputTokens": 247_359,
                "outputTokens": 37_797,
                "cacheReadInputTokens": 0,
                "cacheCreationInputTokens": 0,
                "costUSD": 0.1084,
                "contextWindow": 200_000
            }
        }
    });
    let (p2, a2) =
        tracker.extract_turn_usages(&turn2, Some("claude-opus-5-5"), ClaudeUsageQuad::default());
    let p2 = p2.expect("turn 2 primary");
    assert_eq!(p2.model.as_deref(), Some("claude-opus-5-5"));
    assert_eq!(
        p2.quad,
        ClaudeUsageQuad {
            input: 132,
            output: 4_118,
            cache_read: 114_372,
            cache_write: 17_109,
        }
    );
    assert!((p2.reported_cost_usd.expect("p2 cost") - (3.0864 - 2.8186)).abs() < 1e-9);
    assert!(
        a2.is_empty(),
        "unchanged aux model must not re-emit on turn 2"
    );

    // Turn 3: both primary and aux advance monotonically -> both emit exact Turn 3 deltas.
    let turn3 = json!({
        "type": "result",
        "total_cost_usd": 9.4797,
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 25_885,
                "outputTokens": 167_783,
                "cacheReadInputTokens": 2_115_586,
                "cacheCreationInputTokens": 635_124,
                "costUSD": 9.3513,
                "contextWindow": 1_000_000
            },
            "deepseek-v4.1-flash": {
                "inputTokens": 250_311,
                "outputTokens": 55_265,
                "cacheReadInputTokens": 0,
                "cacheCreationInputTokens": 0,
                "costUSD": 0.1284,
                "contextWindow": 200_000
            }
        }
    });
    let (p3, a3) =
        tracker.extract_turn_usages(&turn3, Some("claude-opus-5-5"), ClaudeUsageQuad::default());
    let p3 = p3.expect("turn 3 primary");
    assert_eq!(
        p3.quad,
        ClaudeUsageQuad {
            input: 17_633,
            output: 105_505,
            cache_read: 1_454_199,
            cache_write: 449_930,
        }
    );
    assert!((p3.reported_cost_usd.expect("p3 cost") - (9.3513 - 3.0864)).abs() < 1e-9);
    assert_eq!(a3.len(), 1);
    assert_eq!(a3[0].model, "deepseek-v4.1-flash");
    assert_eq!(
        a3[0].quad,
        ClaudeUsageQuad {
            input: 2_952,
            output: 17_468,
            cache_read: 0,
            cache_write: 0,
        }
    );
    assert!((a3[0].reported_cost_usd.expect("a3 cost") - (0.1284 - 0.1084)).abs() < 1e-9);

    // Conservation check: sum of emitted deltas across all 3 turns equals Turn 3 cumulative.
    let total_opus_cr = p1.quad.cache_read + p2.quad.cache_read + p3.quad.cache_read;
    let total_opus_cost = p1.reported_cost_usd.expect("p1 reported cost")
        + p2.reported_cost_usd.expect("p2 reported cost")
        + p3.reported_cost_usd.expect("p3 reported cost");
    assert_eq!(total_opus_cr, 2_115_586);
    assert!((total_opus_cost - 9.3513).abs() < 1e-9);

    let total_ds_in = a1[0].quad.input + a3[0].quad.input;
    let total_ds_cost = a1[0].reported_cost_usd.expect("a1 reported cost")
        + a3[0].reported_cost_usd.expect("a3 reported cost");
    assert_eq!(total_ds_in, 250_311);
    assert!((total_ds_cost - 0.1284).abs() < 1e-9);
}

#[test]
fn claude_result_usage_tracker_drops_duplicate_noop_result_frame() {
    let mut tracker = ClaudeResultUsageTracker::new(false);
    let frame = json!({
        "type": "result",
        "usage": {
            "input_tokens": 500,
            "output_tokens": 120,
            "cache_read_input_tokens": 10_000,
            "cache_creation_input_tokens": 1_000
        },
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 500,
                "outputTokens": 120,
                "cacheReadInputTokens": 10_000,
                "cacheCreationInputTokens": 1_000,
                "costUSD": 0.12
            }
        }
    });
    assert!(
        tracker
            .extract_turn_usages(&frame, Some("claude-opus-5-5"), ClaudeUsageQuad::default())
            .0
            .is_some()
    );
    // Repeating the identical result frame must not fall back to `result.usage` or re-emit.
    let (dup_primary, dup_aux) =
        tracker.extract_turn_usages(&frame, Some("claude-opus-5-5"), ClaudeUsageQuad::default());
    assert!(dup_primary.is_none());
    assert!(dup_aux.is_empty());
}

#[test]
fn claude_result_usage_tracker_historical_replay_seeds_baseline_before_live_turn() {
    let mut tracker = ClaudeResultUsageTracker::new(true);
    let historical_turn10 = json!({
        "type": "result",
        "total_cost_usd": 5.00,
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 10_000,
                "outputTokens": 50_000,
                "cacheReadInputTokens": 2_000_000,
                "cacheCreationInputTokens": 300_000,
                "costUSD": 5.00
            }
        }
    });
    tracker.observe_historical_result(&historical_turn10);

    let live_turn11 = json!({
        "type": "result",
        "total_cost_usd": 5.45,
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 10_800,
                "outputTokens": 51_200,
                "cacheReadInputTokens": 2_250_000,
                "cacheCreationInputTokens": 320_000,
                "costUSD": 5.45
            }
        }
    });
    let (primary, extras) = tracker.extract_turn_usages(
        &live_turn11,
        Some("claude-opus-5-5"),
        ClaudeUsageQuad::default(),
    );
    let primary = primary.expect("live turn 11 primary");
    assert_eq!(
        primary.quad,
        ClaudeUsageQuad {
            input: 800,
            output: 1_200,
            cache_read: 250_000,
            cache_write: 20_000,
        }
    );
    assert!((primary.reported_cost_usd.expect("delta cost") - 0.45).abs() < 1e-9);
    assert!(extras.is_empty());
}

#[test]
fn claude_result_usage_tracker_reattach_without_baseline_falls_back_safely_then_diffs_next_turn() {
    // Case A: top-level per-turn `result.usage` is present on Turn 11 cold reattach.
    let mut tracker = ClaudeResultUsageTracker::new(true);
    let turn11 = json!({
        "type": "result",
        "total_cost_usd": 50.0,
        "usage": {
            "input_tokens": 2_000,
            "output_tokens": 400,
            "cache_read_input_tokens": 60_000,
            "cache_creation_input_tokens": 5_000
        },
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 200_000,
                "outputTokens": 900_000,
                "cacheReadInputTokens": 60_000_000,
                "cacheCreationInputTokens": 8_000_000,
                "costUSD": 48.0,
                "contextWindow": 1_000_000
            },
            "claude-haiku-4-5": {
                "inputTokens": 30_000,
                "outputTokens": 10_000,
                "cacheReadInputTokens": 500_000,
                "cacheCreationInputTokens": 0,
                "costUSD": 2.0,
                "contextWindow": 200_000
            }
        }
    });
    let (p11, a11) =
        tracker.extract_turn_usages(&turn11, Some("claude-opus-5-5"), ClaudeUsageQuad::default());
    let p11 = p11.expect("reattach turn 11 primary");
    assert_eq!(p11.model.as_deref(), Some("claude-opus-5-5"));
    assert_eq!(
        p11.quad,
        ClaudeUsageQuad {
            input: 2_000,
            output: 400,
            cache_read: 60_000,
            cache_write: 5_000,
        }
    );
    assert!(p11.reported_cost_usd.is_none());
    assert!(a11.is_empty());

    // Turn 12 now diffs cleanly from the seeded Turn 11 `modelUsage` baseline.
    let turn12 = json!({
        "type": "result",
        "total_cost_usd": 50.65,
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 201_500,
                "outputTokens": 900_900,
                "cacheReadInputTokens": 60_200_000,
                "cacheCreationInputTokens": 8_010_000,
                "costUSD": 48.60,
                "contextWindow": 1_000_000
            },
            "claude-haiku-4-5": {
                "inputTokens": 31_000,
                "outputTokens": 10_500,
                "cacheReadInputTokens": 540_000,
                "cacheCreationInputTokens": 0,
                "costUSD": 2.05,
                "contextWindow": 200_000
            }
        }
    });
    let (p12, a12) =
        tracker.extract_turn_usages(&turn12, Some("claude-opus-5-5"), ClaudeUsageQuad::default());
    let p12 = p12.expect("turn 12 primary");
    assert_eq!(
        p12.quad,
        ClaudeUsageQuad {
            input: 1_500,
            output: 900,
            cache_read: 200_000,
            cache_write: 10_000,
        }
    );
    assert!((p12.reported_cost_usd.expect("p12 cost") - 0.60).abs() < 1e-9);
    assert_eq!(a12.len(), 1);
    assert_eq!(a12[0].model, "claude-haiku-4-5");
    assert_eq!(
        a12[0].quad,
        ClaudeUsageQuad {
            input: 1_000,
            output: 500,
            cache_read: 40_000,
            cache_write: 0,
        }
    );
    assert!((a12[0].reported_cost_usd.expect("a12 cost") - 0.05).abs() < 1e-9);

    // Case B: if `result.usage` is omitted on cold reattach, falls back to step_usage_sum.
    let mut tracker_steps = ClaudeResultUsageTracker::new(true);
    let turn_no_top = json!({
        "type": "result",
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 200_000,
                "outputTokens": 900_000,
                "cacheReadInputTokens": 60_000_000,
                "cacheCreationInputTokens": 8_000_000,
                "costUSD": 48.0
            }
        }
    });
    let step_sum = ClaudeUsageQuad {
        input: 350,
        output: 95,
        cache_read: 18_000,
        cache_write: 1_200,
    };
    let (p_step, a_step) =
        tracker_steps.extract_turn_usages(&turn_no_top, Some("claude-opus-5-5"), step_sum);
    let p_step = p_step.expect("step sum fallback");
    assert_eq!(p_step.quad, step_sum);
    assert!(p_step.reported_cost_usd.is_none());
    assert!(a_step.is_empty());
}

#[test]
fn claude_result_usage_tracker_handles_counter_reset_and_fresh_process_reset() {
    let mut tracker = ClaudeResultUsageTracker::new(false);
    let turn1 = json!({
        "type": "result",
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 5_000,
                "outputTokens": 1_000,
                "cacheReadInputTokens": 100_000,
                "cacheCreationInputTokens": 10_000,
                "costUSD": 1.20
            }
        }
    });
    assert!(
        tracker
            .extract_turn_usages(&turn1, Some("claude-opus-5-5"), ClaudeUsageQuad::default())
            .0
            .is_some()
    );

    // Non-cumulative / counter-reset frame returns lower numbers directly instead of 0.
    let reset_turn = json!({
        "type": "result",
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 400,
                "outputTokens": 80,
                "cacheReadInputTokens": 5_000,
                "cacheCreationInputTokens": 500,
                "costUSD": 0.08
            }
        }
    });
    let (p_reset, _) = tracker.extract_turn_usages(
        &reset_turn,
        Some("claude-opus-5-5"),
        ClaudeUsageQuad::default(),
    );
    let p_reset = p_reset.expect("reset turn primary");
    assert_eq!(
        p_reset.quad,
        ClaudeUsageQuad {
            input: 400,
            output: 80,
            cache_read: 5_000,
            cache_write: 500,
        }
    );
    assert!((p_reset.reported_cost_usd.expect("reset cost") - 0.08).abs() < 1e-9);

    // Fresh process reset clears prior baseline completely.
    tracker.reset_for_fresh_process();
    let fresh_turn = json!({
        "type": "result",
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 600,
                "outputTokens": 90,
                "cacheReadInputTokens": 6_000,
                "cacheCreationInputTokens": 600,
                "costUSD": 0.11
            }
        }
    });
    let (p_fresh, _) = tracker.extract_turn_usages(
        &fresh_turn,
        Some("claude-opus-5-5"),
        ClaudeUsageQuad::default(),
    );
    let p_fresh = p_fresh.expect("fresh turn primary");
    assert_eq!(
        p_fresh.quad,
        ClaudeUsageQuad {
            input: 600,
            output: 90,
            cache_read: 6_000,
            cache_write: 600,
        }
    );
    assert!((p_fresh.reported_cost_usd.expect("fresh cost") - 0.11).abs() < 1e-9);
}

#[test]
fn claude_result_usage_tracker_diffs_total_cost_usd_only_for_single_model_when_cost_usd_absent() {
    let mut tracker = ClaudeResultUsageTracker::new(false);
    let t1 = json!({
        "type": "result",
        "total_cost_usd": 0.10,
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 1_000,
                "outputTokens": 200,
                "cacheReadInputTokens": 10_000,
                "cacheCreationInputTokens": 1_000
            }
        }
    });
    let (p1, _) =
        tracker.extract_turn_usages(&t1, Some("claude-opus-5-5"), ClaudeUsageQuad::default());
    assert!((p1.expect("p1").reported_cost_usd.expect("c1") - 0.10).abs() < 1e-9);

    let t2 = json!({
        "type": "result",
        "total_cost_usd": 0.35,
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 1_500,
                "outputTokens": 350,
                "cacheReadInputTokens": 25_000,
                "cacheCreationInputTokens": 2_000
            }
        }
    });
    let (p2, _) =
        tracker.extract_turn_usages(&t2, Some("claude-opus-5-5"), ClaudeUsageQuad::default());
    assert!((p2.expect("p2").reported_cost_usd.expect("c2") - 0.25).abs() < 1e-9);

    // When multiple active models report in the same turn without per-model `costUSD`,
    // top-level `total_cost_usd` must NOT be attributed to primary so aux rows avoid double-counting.
    let t3_multi = json!({
        "type": "result",
        "total_cost_usd": 0.80,
        "modelUsage": {
            "claude-opus-5-5": {
                "inputTokens": 2_000,
                "outputTokens": 500,
                "cacheReadInputTokens": 40_000,
                "cacheCreationInputTokens": 3_000
            },
            "claude-haiku-4-5": {
                "inputTokens": 800,
                "outputTokens": 150,
                "cacheReadInputTokens": 12_000,
                "cacheCreationInputTokens": 0
            }
        }
    });
    let (p3, a3) = tracker.extract_turn_usages(
        &t3_multi,
        Some("claude-opus-5-5"),
        ClaudeUsageQuad::default(),
    );
    assert!(p3.expect("p3").reported_cost_usd.is_none());
    assert_eq!(a3.len(), 1);
    assert!(a3[0].reported_cost_usd.is_none());
}

#[test]
fn claude_result_usage_tracker_diffs_total_cost_usd_without_model_usage() {
    let mut tracker = ClaudeResultUsageTracker::new(false);
    let t1 = json!({
        "type": "result",
        "total_cost_usd": 0.12
    });
    let q1 = ClaudeUsageQuad {
        input: 500,
        output: 100,
        cache_read: 0,
        cache_write: 0,
    };
    let (p1, _) = tracker.extract_turn_usages(&t1, Some("claude-sonnet-4-6"), q1);
    assert!((p1.expect("p1").reported_cost_usd.expect("c1") - 0.12).abs() < 1e-9);

    let t2 = json!({
        "type": "result",
        "total_cost_usd": 0.30
    });
    let q2 = ClaudeUsageQuad {
        input: 600,
        output: 120,
        cache_read: 0,
        cache_write: 0,
    };
    let (p2, _) = tracker.extract_turn_usages(&t2, Some("claude-sonnet-4-6"), q2);
    assert!((p2.expect("p2").reported_cost_usd.expect("c2") - 0.18).abs() < 1e-9);

    let t3 = json!({
        "type": "result",
        "total_cost_usd": 0.45,
        "usage": {
            "input_tokens": 700,
            "output_tokens": 140
        }
    });
    let (p3, _) =
        tracker.extract_turn_usages(&t3, Some("claude-sonnet-4-6"), ClaudeUsageQuad::default());
    let p3 = p3.expect("p3");
    assert_eq!(p3.quad.input, 700);
    assert!((p3.reported_cost_usd.expect("c3") - 0.15).abs() < 1e-9);
}
