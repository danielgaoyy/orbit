use super::diff::MAX_RENDERED_DIFF_LINES_PER_FILE;
use super::*;

#[test]
fn streaming_markdown_heals_unclosed_code_fence_and_highlights_rust() {
    let md =
        "### Architecture\n\nHere is **Rust** code:\n```rust\npub fn main() {\n    let x = 42;";
    let blocks = parse_markdown_blocks(md, true);
    assert_eq!(blocks.len(), 3);
    match &blocks[2] {
        RichBlockView::CodeBlock {
            language, lines, ..
        } => {
            assert_eq!(language, "rust");
            assert_eq!(lines.len(), 2);
            assert!(!lines[0].tokens.is_empty());
        }
        other => panic!("expected CodeBlock, got {other:?}"),
    }
}

#[test]
fn unified_diff_parser_tracks_line_numbers() {
    let sample = "\
diff --git a/src/lib.rs b/src/lib.rs
--- a/src/lib.rs
+++ b/src/lib.rs
@@ -10,3 +10,4 @@
 fn hello() {
-    println!(\"old\");
+    println!(\"new\");
+    println!(\"extra\");
 }";
    let files = parse_unified_diff(sample);
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].path, "src/lib.rs");
    assert_eq!(files[0].additions, 2);
    assert_eq!(files[0].deletions, 1);
}

#[test]
fn unified_diff_parser_preserves_trailing_space_tab_delimiter_and_c_quoted_paths() {
    // 1. Synthetic untracked diff for `report.txt ` (trailing space, no `diff --git`, no tab)
    let synth_spaced = "--- /dev/null\n+++ b/report.txt \n@@ -0,0 +1,1 @@\n+spaced-body\n";
    let synth_files = parse_unified_diff(synth_spaced);
    assert_eq!(synth_files.len(), 1);
    assert_eq!(synth_files[0].path, "report.txt ");
    assert_eq!(synth_files[0].additions, 1);

    // 2. Real git diff with coexisting `report.txt` and `report.txt ` (git appends `\t` on `---`/`+++`)
    let multi = concat!(
        "diff --git a/report.txt b/report.txt\n",
        "index 1111111..2222222 100644\n",
        "--- a/report.txt\n",
        "+++ b/report.txt\n",
        "@@ -1 +1 @@\n",
        "-old-plain\n",
        "+new-plain\n",
        "diff --git a/report.txt  b/report.txt \n",
        "index 3333333..4444444 100644\n",
        "--- a/report.txt \t\n",
        "+++ b/report.txt \t\n",
        "@@ -1 +1 @@\n",
        "-old-spaced\n",
        "+new-spaced\n",
        "diff --git a/deleted.txt  b/deleted.txt \n",
        "deleted file mode 100644\n",
        "index 5555555..0000000\n",
        "--- a/deleted.txt \t\n",
        "+++ /dev/null\n",
        "@@ -1 +0,0 @@\n",
        "-gone\n",
        "diff --git \"a/dir/quote \\\"x\\\" \" \"b/dir/quote \\\"x\\\" \"\n",
        "--- \"a/dir/quote \\\"x\\\" \"\t2026-11-27\n",
        "+++ \"b/dir/quote \\\"x\\\" \"\t2026-11-27\n",
        "@@ -0,0 +1 @@\n",
        "+quoted-body\n",
    );
    let files = parse_unified_diff(multi);
    assert_eq!(files.len(), 4);
    assert_eq!(files[0].path, "report.txt");
    assert_eq!(files[1].path, "report.txt ");
    assert_eq!(files[2].path, "deleted.txt ");
    assert_eq!(files[2].additions, 0);
    assert_eq!(files[2].deletions, 1);
    assert_eq!(files[3].path, "dir/quote \"x\" ");
    assert_eq!(files[3].additions, 1);

    // 3. R14-P1-1: Pure 100% rename (`README.md -> part b/tail`) has NO `+++` header;
    //    `rename to` MUST override the ambiguous `diff --git` guess (`tail`), keeping it
    //    strictly distinct from an independent staged file named `tail`. Also verify
    //    C-quoted `rename to` and `copy to` headers.
    let rename_and_tail = concat!(
        "diff --git a/README.md b/part b/tail\n",
        "similarity index 100%\n",
        "rename from README.md\n",
        "rename to part b/tail\n",
        "diff --git a/tail b/tail\n",
        "new file mode 100644\n",
        "index 0000000..1111111\n",
        "--- /dev/null\n",
        "+++ b/tail\n",
        "@@ -0,0 +1 @@\n",
        "+independent-tail\n",
        "diff --git \"a/old.txt\" \"b/part b/\\\"q\\\" \\t.txt \"\n",
        "similarity index 100%\n",
        "rename from old.txt\n",
        "rename to \"part b/\\\"q\\\" \\t.txt \"\n",
        "diff --git a/src.txt b/dst b/copy.txt \n",
        "similarity index 100%\n",
        "copy from src.txt\n",
        "copy to dst b/copy.txt \n",
    );
    let rename_files = parse_unified_diff(rename_and_tail);
    assert_eq!(rename_files.len(), 4);
    assert_eq!(rename_files[0].path, "part b/tail");
    assert_eq!(rename_files[1].path, "tail");
    assert_eq!(rename_files[2].path, "part b/\"q\" \t.txt ");
    assert_eq!(rename_files[3].path, "dst b/copy.txt ");

    // 4. R14-N1: Daemon-synthesized untracked diff with C-quoted tab filename decodes verbatim.
    let synth_tab = "--- /dev/null\n+++ \"b/budget\\t2026.txt\"\n@@ -0,0 +1,1 @@\n+q1\n";
    let tab_files = parse_unified_diff(synth_tab);
    assert_eq!(tab_files.len(), 1);
    assert_eq!(tab_files[0].path, "budget\t2026.txt");
}

#[test]
fn unified_diff_parser_caps_large_files_and_sorts_lockfiles_last() {
    let mut raw = String::from(
        "diff --git a/Cargo.lock b/Cargo.lock\n--- a/Cargo.lock\n+++ b/Cargo.lock\n@@ -1,2 +1,502 @@\n",
    );
    for i in 0..500 {
        raw.push_str(&format!("+pkg = \"{i}\"\n"));
    }
    raw.push_str(
            "diff --git a/src/main.rs b/src/main.rs\n--- a/src/main.rs\n+++ b/src/main.rs\n@@ -1,1 +1,2 @@\n fn main() {}\n+fn helper() {}\n",
        );
    let files = parse_unified_diff(&raw);
    assert_eq!(files.len(), 2);
    assert_eq!(files[0].path, "src/main.rs");
    assert_eq!(files[0].additions, 1);
    assert_eq!(files[1].path, "Cargo.lock");
    assert_eq!(files[1].additions, 500);
    assert_eq!(files[1].lines.len(), MAX_RENDERED_DIFF_LINES_PER_FILE + 1);
    assert!(
        files[1]
            .lines
            .last()
            .map(|l| l.content.contains("omitted"))
            .unwrap_or(false)
    );
}

#[test]
fn vt100_grid_coalesces_ansi_colored_spans() {
    let mut term = TerminalGridEmulator::new(80, 24);
    term.process(b"orbit$ \x1b[32mcargo test\x1b[0m\r\nPASS");
    let snap = term.snapshot();
    assert_eq!(snap.rows_data[0].spans.len(), 2);
    assert_eq!(snap.rows_data[0].spans[0].text, "orbit$ ");
    assert_eq!(snap.rows_data[0].spans[1].text, "cargo test");
    assert_eq!(snap.rows_data[0].spans[1].fg_hex, "#4ADE80");
    assert!(!snap.rows_data[0].spans[1].underline);
    assert!(!snap.rows_data[0].spans[1].inverse);
    assert_eq!(snap.rows_data[1].spans[0].text, "PASS");
}

#[test]
fn vt100_grid_tracks_underline_and_inverse_attributes() {
    let mut term = TerminalGridEmulator::new(80, 24);
    term.process(b"\x1b[4mlink\x1b[0m \x1b[7mSEL\x1b[0m");
    let snap = term.snapshot();
    assert_eq!(snap.rows_data[0].spans.len(), 3);
    assert_eq!(snap.rows_data[0].spans[0].text, "link");
    assert!(snap.rows_data[0].spans[0].underline);
    assert!(!snap.rows_data[0].spans[0].inverse);
    assert_eq!(snap.rows_data[0].spans[2].text, "SEL");
    assert!(snap.rows_data[0].spans[2].inverse);
}

#[test]
fn gfm_table_parses_alignments_headers_rows_and_inline_html_br() {
    let md = "\
| 模块 | 状态 | 说明 |
| :--- | :---: | ---: |
| **Markdown** | `fixed` | 第一行<br>第二行<BR />[文档](https://example.com) |
| <b>附件</b> | <em>OK</em> | <del>旧路径</del> |";
    let blocks = parse_markdown_blocks(md, false);
    assert_eq!(blocks.len(), 1);
    match &blocks[0] {
        RichBlockView::Table {
            alignments,
            headers,
            rows,
            ..
        } => {
            assert_eq!(
                alignments,
                &vec![
                    TableAlignmentView::Left,
                    TableAlignmentView::Center,
                    TableAlignmentView::Right
                ]
            );
            assert_eq!(headers.len(), 3);
            assert_eq!(headers[0].spans[0].text, "模块");
            assert_eq!(headers[1].spans[0].text, "状态");
            assert_eq!(headers[2].spans[0].text, "说明");

            assert_eq!(rows.len(), 2);
            assert_eq!(rows[0].cells[0].spans[0].text, "Markdown");
            assert!(rows[0].cells[0].spans[0].bold);
            assert_eq!(rows[0].cells[1].spans[0].text, "fixed");
            assert!(rows[0].cells[1].spans[0].inline_code);
            let cell_text: String = rows[0].cells[2]
                .spans
                .iter()
                .map(|s| s.text.as_str())
                .collect();
            assert_eq!(cell_text, "第一行\n第二行\n文档");
            assert_eq!(
                rows[0].cells[2]
                    .spans
                    .last()
                    .and_then(|s| s.link_url.as_deref()),
                Some("https://example.com")
            );

            assert_eq!(rows[1].cells[0].spans[0].text, "附件");
            assert!(rows[1].cells[0].spans[0].bold);
            assert_eq!(rows[1].cells[1].spans[0].text, "OK");
            assert!(rows[1].cells[1].spans[0].italic);
            assert_eq!(rows[1].cells[2].spans[0].text, "旧路径");
            assert!(rows[1].cells[2].spans[0].strikethrough);
        }
        other => panic!("expected Table, got {other:?}"),
    }
}

#[test]
fn streaming_unclosed_table_and_inline_html_tags() {
    let md = "Line1<br/>Line2\n\n<hr />\n\n| ColA | ColB |\n| --- | --- |\n| Val1 | Val2";
    let blocks = parse_markdown_blocks(md, true);
    assert!(blocks.len() >= 3);
    match &blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let joined: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(joined, "Line1\nLine2");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }
    assert!(matches!(blocks[1], RichBlockView::HorizontalRule));
    match &blocks[2] {
        RichBlockView::Table { headers, rows, .. } => {
            assert_eq!(headers.len(), 2);
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0].cells[0].spans[0].text, "Val1");
            assert_eq!(rows[0].cells[1].spans[0].text, "Val2");
        }
        other => panic!("expected Table, got {other:?}"),
    }
}

#[test]
fn list_item_with_code_block_and_nested_list_preserves_parent_text() {
    let md = "\
1. Parent step
   ```bash
   echo hi
   ```
2. Second step
   - Nested child";
    let blocks = parse_markdown_blocks(md, false);
    assert_eq!(blocks.len(), 4);
    match &blocks[0] {
        RichBlockView::ListItem {
            ordered,
            index,
            spans,
            ..
        } => {
            assert!(*ordered);
            assert_eq!(*index, 1);
            assert_eq!(spans[0].text, "Parent step");
        }
        other => panic!("expected ListItem 1, got {other:?}"),
    }
    assert!(matches!(blocks[1], RichBlockView::CodeBlock { .. }));
    match &blocks[2] {
        RichBlockView::ListItem {
            ordered,
            index,
            spans,
            ..
        } => {
            assert!(*ordered);
            assert_eq!(*index, 2);
            assert_eq!(spans[0].text, "Second step");
        }
        other => panic!("expected ListItem 2, got {other:?}"),
    }
    match &blocks[3] {
        RichBlockView::ListItem { ordered, spans, .. } => {
            assert!(!*ordered);
            assert_eq!(spans[0].text, "Nested child");
        }
        other => panic!("expected nested ListItem, got {other:?}"),
    }
}

#[test]
fn highlight_code_lines_cache_hits_and_stays_bounded() {
    let snippet = "fn orbit_fast(x: i32) -> i32 { x + 1 }\n";
    let first = highlight_code_lines_capped("rust", snippet, 200);
    let second = highlight_code_lines_capped("rust", snippet, 200);
    assert_eq!(first, second);

    for idx in 0..600 {
        let s = format!("let unique_cache_var_{idx} = {idx};");
        let _ = highlight_code_lines_capped("rust", &s, 50);
    }
    assert!(code_highlight_cache_len() <= CODE_HIGHLIGHT_CACHE_CAP);
}

#[test]
fn highlight_code_lines_prefix_bounds_output_without_plain_tail() {
    let mut big = String::new();
    for idx in 1..=400 {
        big.push_str(&format!("pub fn f_{idx}() -> usize {{ {idx} }}\n"));
    }
    let prefix = highlight_code_lines_prefix("rust", &big, 120);
    assert_eq!(prefix.len(), 120);
    assert_eq!(prefix[0].line_number, 1);
    assert_eq!(prefix[119].line_number, 120);
    assert!(
        prefix[0].tokens.len() > 1,
        "first line should be syntax highlighted"
    );

    let short = highlight_code_lines_prefix("rust", "let a = 1;\nlet b = 2;", 250);
    assert_eq!(short.len(), 2);
    assert!(highlight_code_lines_prefix("rust", "", 250).is_empty());
    assert!(highlight_code_lines_prefix("rust", "let a = 1;", 0).is_empty());
}

#[test]
fn streaming_unclosed_code_block_uses_plain_lines_without_polluting_cache() {
    let streaming_md =
        "Intro\n```rust\nfn unique_streaming_prefix_9911(a: i32) {\n    let x = a + 1;";
    let streaming_blocks = parse_markdown_blocks(streaming_md, true);
    match streaming_blocks.last() {
        Some(RichBlockView::CodeBlock {
            language,
            raw_code,
            lines,
            ..
        }) => {
            assert_eq!(language, "rust");
            assert!(raw_code.contains("unique_streaming_prefix_9911"));
            assert_eq!(lines.len(), 2);
            // Completed line 0 is incrementally syntax-highlighted via the dedicated streaming
            // cache; only the actively typing partial trailing line 1 remains plain.
            assert!(
                lines[0].tokens.len() > 1,
                "completed line 0 in streaming code block should be highlighted incrementally"
            );
            assert_eq!(lines[1].tokens.len(), 1);
            assert_eq!(lines[1].tokens[0].fg_hex, DARK_PLAIN_FG_HEX);
            assert_eq!(lines[1].tokens[0].light_fg_hex, LIGHT_PLAIN_FG_HEX);
            assert!(
                !code_highlight_cache_contains("rust", raw_code),
                "streaming unclosed code prefix must not pollute global highlight cache"
            );
        }
        other => panic!("expected CodeBlock, got {other:?}"),
    }

    // Once finalized (closed fence / streaming = false), full syntect highlighting applies
    let final_md = format!("{streaming_md}\n}}\n```");
    let final_blocks = parse_markdown_blocks(&final_md, false);
    match final_blocks.last() {
        Some(RichBlockView::CodeBlock {
            raw_code, lines, ..
        }) => {
            assert!(
                lines[0].tokens.len() > 1,
                "finalized rust code block must be syntax-highlighted"
            );
            assert!(
                code_highlight_cache_contains("rust", raw_code),
                "finalized code block should be cached for subsequent renders"
            );
        }
        other => panic!("expected CodeBlock, got {other:?}"),
    }
}

#[test]
fn parses_inline_and_display_math_and_fenced_math_blocks() {
    let md = concat!(
        "Euler identity $e^{i\\pi} + 1 = 0$ and \\(\\alpha + \\beta\\).\n\n",
        "$$\\int_0^\\infty e^{-x^2}\\,dx = \\frac{\\sqrt{\\pi}}{2}$$\n\n",
        "\\[\n\\begin{pmatrix} 1 & 0 \\\\ 0 & 1 \\end{pmatrix}\n\\]\n\n",
        "```math\n\\sum_{k=1}^{n} k = \\frac{n(n+1)}{2}\n```\n\n",
        "```latex\n\\mathbb{R}^3\n```\n\n",
        "Price is \\$5 and `\\(not_math\\)`."
    );
    let blocks = parse_markdown_blocks(md, false);
    assert_eq!(blocks.len(), 6, "blocks: {blocks:#?}");

    match &blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let math_spans: Vec<_> = spans.iter().filter(|s| s.math_ml.is_some()).collect();
            assert_eq!(math_spans.len(), 2);
            assert_eq!(math_spans[0].text, "e^{i\\pi} + 1 = 0");
            assert!(
                math_spans[0]
                    .math_ml
                    .as_deref()
                    .expect("inline mathml")
                    .contains("display=\"inline\"")
            );
            assert_eq!(math_spans[1].text, "\\alpha + \\beta");
            assert!(
                math_spans[1]
                    .math_ml
                    .as_deref()
                    .expect("latex paren mathml")
                    .contains("α")
            );
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    for (idx, block) in blocks.iter().enumerate().take(5).skip(1) {
        match block {
            RichBlockView::MathBlock { tex, math_ml, .. } => {
                assert!(!tex.is_empty());
                assert!(
                    math_ml.contains("display=\"block\""),
                    "block {idx}: {math_ml}"
                );
            }
            other => panic!("expected MathBlock at {idx}, got {other:?}"),
        }
    }

    match &blocks[5] {
        RichBlockView::Paragraph { spans, .. } => {
            assert!(spans.iter().all(|s| s.math_ml.is_none()));
            assert!(
                spans
                    .iter()
                    .any(|s| s.inline_code && s.text == "\\(not_math\\)")
            );
        }
        other => panic!("expected trailing Paragraph, got {other:?}"),
    }
}

#[test]
fn streaming_heals_unclosed_display_math_without_italic_flicker() {
    let streaming_dollar = "Derivation:\n\n$$\nx_1 + x_2 = \\sum_{i=1}^n a_i";
    let blocks = parse_markdown_blocks(streaming_dollar, true);
    assert_eq!(blocks.len(), 2, "blocks: {blocks:#?}");
    assert!(matches!(blocks[0], RichBlockView::Paragraph { .. }));
    match &blocks[1] {
        RichBlockView::MathBlock { tex, math_ml, .. } => {
            assert!(tex.contains("x_1 + x_2"));
            assert!(math_ml.contains("<msub><mi>x</mi><mn>1</mn></msub>"));
        }
        other => panic!("expected healed MathBlock, got {other:?}"),
    }

    let streaming_bracket = "Next:\n\n\\[\na_1 + b_2";
    let blocks2 = parse_markdown_blocks(streaming_bracket, true);
    assert_eq!(blocks2.len(), 2, "blocks2: {blocks2:#?}");
    assert!(matches!(blocks2[1], RichBlockView::MathBlock { .. }));
}

fn hex_relative_luminance(hex: &str) -> f64 {
    let clean = hex.trim_start_matches('#');
    assert_eq!(clean.len(), 6, "expected #RRGGBB hex, got {hex}");
    let r = u8::from_str_radix(&clean[0..2], 16).expect("red") as f64 / 255.0;
    let g = u8::from_str_radix(&clean[2..4], 16).expect("green") as f64 / 255.0;
    let b = u8::from_str_radix(&clean[4..6], 16).expect("blue") as f64 / 255.0;
    0.2126 * r + 0.7152 * g + 0.0722 * b
}

#[test]
fn native_light_syntect_theme_emits_inspired_github_colors_alongside_dark() {
    assert!(syntax_theme(SyntaxThemeKind::Dark).is_some());
    assert!(syntax_theme(SyntaxThemeKind::Light).is_some());

    let rust_code =
        "/// Doc comment\npub fn greet(name: &str) -> String {\n    format!(\"hello {name}\")\n}\n";
    let lines = highlight_code_lines("rs", rust_code);
    assert_eq!(lines.len(), 4);

    let all_tokens: Vec<&HighlightedTokenView> =
        lines.iter().flat_map(|l| l.tokens.iter()).collect();
    assert!(
        all_tokens.len() > 6,
        "expected multiple highlighted tokens, got {}",
        all_tokens.len()
    );

    let mut distinct_light_colors = std::collections::HashSet::new();
    let mut dark_lum_sum = 0.0;
    let mut light_lum_sum = 0.0;
    for tok in &all_tokens {
        assert!(tok.fg_hex.starts_with('#') && tok.fg_hex.len() == 7);
        assert!(tok.light_fg_hex.starts_with('#') && tok.light_fg_hex.len() == 7);
        distinct_light_colors.insert(tok.light_fg_hex.as_str());
        dark_lum_sum += hex_relative_luminance(&tok.fg_hex);
        light_lum_sum += hex_relative_luminance(&tok.light_fg_hex);
    }

    assert!(
        distinct_light_colors.len() >= 3,
        "InspiredGitHub light theme should produce distinct syntax colors, got {distinct_light_colors:?}"
    );
    let avg_dark = dark_lum_sum / all_tokens.len() as f64;
    let avg_light = light_lum_sum / all_tokens.len() as f64;
    assert!(
        avg_light < avg_dark,
        "light-theme ink luminance ({avg_light:.3}) must be darker than dark-theme ink ({avg_dark:.3})"
    );
}

#[test]
fn nested_lists_emit_exact_zero_based_depth_across_three_levels_and_mixed_kinds() {
    let md = "\
- Level 0 first
  - Level 1 bullet
    1. Level 2 ordered one
    2. Level 2 ordered two
  - [x] Level 1 checklist done
- Level 0 second";
    let blocks = parse_markdown_blocks(md, false);
    assert_eq!(blocks.len(), 6, "blocks: {blocks:#?}");

    let extracted: Vec<(bool, u32, Option<bool>, u8, String)> = blocks
        .into_iter()
        .map(|b| match b {
            RichBlockView::ListItem {
                ordered,
                index,
                checked,
                depth,
                spans,
                ..
            } => (
                ordered,
                index,
                checked,
                depth,
                spans.into_iter().map(|s| s.text).collect::<String>(),
            ),
            other => panic!("expected ListItem, got {other:?}"),
        })
        .collect();

    assert_eq!(
        extracted,
        vec![
            (false, 0, None, 0, "Level 0 first".to_string()),
            (false, 0, None, 1, "Level 1 bullet".to_string()),
            (true, 1, None, 2, "Level 2 ordered one".to_string()),
            (true, 2, None, 2, "Level 2 ordered two".to_string()),
            (
                false,
                0,
                Some(true),
                1,
                "Level 1 checklist done".to_string()
            ),
            (false, 0, None, 0, "Level 0 second".to_string()),
        ]
    );

    // Verify backward-compatible deserialization defaults `depth` to 0 when omitted
    let legacy_json = r#"{"kind":"list_item","ordered":false,"index":0,"checked":null,"spans":[{"text":"old","bold":false,"italic":false,"strikethrough":false,"inline_code":false,"link_url":null}]}"#;
    let parsed: RichBlockView = serde_json::from_str(legacy_json).expect("legacy json");
    assert!(matches!(parsed, RichBlockView::ListItem { depth: 0, .. }));
}

#[test]
fn terminal_emulator_tracks_scrolled_off_scrollback_without_duplication() {
    let mut emu = TerminalGridEmulator::new(80, 24);
    let mut payload = String::new();
    for n in 1..=120 {
        payload.push_str(&format!("{n}\r\n"));
    }
    emu.process(payload.as_bytes());
    let scrollback = emu.scrollback_lines();
    assert!(
        scrollback.len() >= 90,
        "expected >= 90 scrollback lines for 120 lines on 24-row viewport, got {}",
        scrollback.len()
    );
    assert_eq!(scrollback.first().map(String::as_str), Some("1"));
    assert!(scrollback.iter().any(|l| l == "50"));
    assert!(scrollback.iter().any(|l| l == "90"));

    let snap = emu.snapshot();
    let visible_lines: Vec<String> = snap
        .rows_data
        .iter()
        .map(|r| r.spans.iter().map(|s| s.text.as_str()).collect::<String>())
        .collect();
    assert!(visible_lines.iter().any(|l| l.trim() == "120"));

    emu.clear();
    assert!(emu.scrollback_lines().is_empty());
}

#[test]
fn code_blocks_populate_diagram_kind_and_math_populates_unicode_fallback() {
    let md = concat!(
        "```mermaid\ngraph TD\nA --> B\n```\n\n",
        "```graphviz\ndigraph G { a -> b }\n```\n\n",
        "```dot\ndigraph D { x -> y }\n```\n\n",
        "```svg\n<svg viewBox=\"0 0 10 10\"><circle cx=\"5\" cy=\"5\" r=\"4\"/></svg>\n```\n\n",
        "```xml\n<svg viewBox=\"0 0 10 10\"></svg>\n```\n\n",
        "```rust\nfn main() {}\n```\n\n",
        "Inline simple $E = mc^2$ and complex $\\begin{pmatrix} 1 & 0 \\\\ 0 & 1 \\end{pmatrix}$.\n\n",
        "$$a^2 + b^2 = c^2$$\n\n",
        "$$\\begin{cases} x & x > 0 \\\\ -x & x \\le 0 \\end{cases}$$\n"
    );
    let blocks = parse_markdown_blocks(md, false);
    assert_eq!(blocks.len(), 9, "blocks: {blocks:#?}");

    let expected_diagram_kinds = [
        Some("mermaid"),
        Some("graphviz"),
        Some("graphviz"),
        Some("svg"),
        Some("svg"),
        None,
    ];
    for (idx, expected) in expected_diagram_kinds.iter().enumerate() {
        match &blocks[idx] {
            RichBlockView::CodeBlock { diagram_kind, .. } => {
                assert_eq!(diagram_kind.as_deref(), *expected, "block {idx}");
            }
            other => panic!("expected CodeBlock at {idx}, got {other:?}"),
        }
    }

    match &blocks[6] {
        RichBlockView::Paragraph { spans, .. } => {
            let math_spans: Vec<_> = spans.iter().filter(|s| s.math_ml.is_some()).collect();
            assert_eq!(math_spans.len(), 2);
            assert_eq!(math_spans[0].math_unicode.as_deref(), Some("E = mc²"));
            assert!(!math_spans[0].math_complex);
            assert!(math_spans[1].math_complex);
            assert!(math_spans[1].math_unicode.is_some());
        }
        other => panic!("expected Paragraph at 6, got {other:?}"),
    }

    match &blocks[7] {
        RichBlockView::MathBlock {
            unicode_fallback, ..
        } => {
            assert_eq!(unicode_fallback.as_deref(), Some("a² + b² = c²"));
        }
        other => panic!("expected simple MathBlock at 7, got {other:?}"),
    }

    match &blocks[8] {
        RichBlockView::MathBlock {
            unicode_fallback, ..
        } => {
            assert!(unicode_fallback.is_none());
        }
        other => panic!("expected complex MathBlock at 8, got {other:?}"),
    }
}

#[test]
fn terminal_delta_tracks_dirty_rows_clear_resize_same_rev_and_stale_rev() {
    let mut emu = TerminalGridEmulator::new(80, 24);
    let initial = emu.snapshot_with_delta(0);
    assert!(initial.reset);
    assert_eq!(initial.slot, 1);
    assert_eq!(initial.cols, 80);
    assert_eq!(initial.rows, 24);
    assert_eq!(initial.changed_rows.len(), 24);

    // Same revision with no terminal mutations -> empty delta
    let noop = emu.snapshot_with_delta(initial.revision);
    assert!(!noop.reset);
    assert_eq!(noop.revision, initial.revision);
    assert!(noop.changed_rows.is_empty());

    // Simulate `ls` modifying only 2 rows
    emu.process(b"Cargo.toml  README.md\r\napps  crates\r\n");
    let ls_delta = emu.snapshot_with_delta(initial.revision);
    assert!(!ls_delta.reset);
    assert!(ls_delta.revision > initial.revision);
    assert!(
        (1..=3).contains(&ls_delta.changed_rows.len()),
        "expected 1..=3 dirty rows for ls output, got {}",
        ls_delta.changed_rows.len()
    );
    let changed_text: Vec<String> = ls_delta
        .changed_rows
        .iter()
        .map(|r| r.spans.iter().map(|s| s.text.as_str()).collect::<String>())
        .collect();
    assert!(changed_text.iter().any(|t| t.contains("Cargo.toml")));
    assert!(changed_text.iter().any(|t| t.contains("crates")));

    // Repeating the same revision returns no changed rows
    let stable = emu.snapshot_with_delta(ls_delta.revision);
    assert!(!stable.reset);
    assert!(stable.changed_rows.is_empty());

    // ANSI `clear` triggers reset + full screen rows
    emu.process(b"\x1b[2J\x1b[H");
    let ansi_clear = emu.snapshot_with_delta(ls_delta.revision);
    assert!(ansi_clear.reset);
    assert!(ansi_clear.revision > ls_delta.revision);
    assert_eq!(ansi_clear.changed_rows.len(), 24);
    assert!(ansi_clear.changed_rows.iter().all(|r| r.spans.is_empty()));

    // Explicit clear() also triggers reset
    emu.process(b"after-clear\r\n");
    let after_line = emu.snapshot_with_delta(ansi_clear.revision);
    assert!(!after_line.reset);
    assert_eq!(after_line.changed_rows.len(), 1);
    emu.clear();
    let explicit_clear = emu.snapshot_with_delta(after_line.revision);
    assert!(explicit_clear.reset);
    assert_eq!(explicit_clear.changed_rows.len(), 24);

    // Resize triggers reset=true with new dimensions
    emu.resize(120, 40);
    let resized = emu.snapshot_with_delta(explicit_clear.revision);
    assert!(resized.reset);
    assert_eq!(resized.cols, 120);
    assert_eq!(resized.rows, 40);
    assert_eq!(resized.changed_rows.len(), 40);

    // Future/stale since_revision > current revision triggers reset=true
    let stale = emu.snapshot_with_delta(resized.revision + 50);
    assert!(stale.reset);
    assert_eq!(stale.revision, resized.revision);
    assert_eq!(stale.changed_rows.len(), 40);
}

#[test]
fn highlight_workspace_code_capped_enforces_250_cap_utf8_empty_and_unknown_lang() {
    let big: String = (1..=400)
        .map(|i| format!("let v_{i}: usize = {i}; // 第{i}行 🚀\n"))
        .collect();
    let capped = highlight_workspace_code_capped("rust", &big, 999);
    assert_eq!(capped.language, "rust");
    assert_eq!(capped.total_lines, 400);
    assert!(capped.truncated);
    assert_eq!(capped.lines.len(), MAX_WORKSPACE_HIGHLIGHT_LINES);
    assert_eq!(capped.lines.first().map(|l| l.line_number), Some(1));
    assert_eq!(capped.lines.last().map(|l| l.line_number), Some(250));
    let first_text: String = capped.lines[0]
        .tokens
        .iter()
        .map(|t| t.text.as_str())
        .collect();
    assert!(first_text.contains("第1行 🚀"));

    let small = highlight_workspace_code_capped("rust", "fn main() {}\nlet x = 1;\n", 250);
    assert_eq!(small.total_lines, 2);
    assert!(!small.truncated);
    assert_eq!(small.lines.len(), 2);

    let empty = highlight_workspace_code_capped("rust", "", 250);
    assert_eq!(empty.total_lines, 0);
    assert!(!empty.truncated);
    assert!(empty.lines.is_empty());

    let unknown = highlight_workspace_code_capped("unknown_lang_pr5", "你好 世界\nline two\n", 10);
    assert_eq!(unknown.language, "unknown_lang_pr5");
    assert_eq!(unknown.total_lines, 2);
    assert!(!unknown.truncated);
    assert_eq!(unknown.lines.len(), 2);
    let line1: String = unknown.lines[0]
        .tokens
        .iter()
        .map(|t| t.text.as_str())
        .collect();
    assert_eq!(line1, "你好 世界");
}

#[test]
fn terminal_delta_detects_split_chunk_screen_clear_at_every_boundary() {
    let sequences: &[&[u8]] = &[b"\x1b[2J", b"\x1b[3J", b"\x1bc"];
    for seq in sequences {
        for split_at in 1..seq.len() {
            let mut emu = TerminalGridEmulator::new(80, 24);
            let init = emu.snapshot_with_delta(0);
            emu.process(b"line-one\r\nline-two\r\n");
            let after_out = emu.snapshot_with_delta(init.revision);
            assert!(!after_out.reset);

            emu.process(&seq[..split_at]);
            emu.process(&seq[split_at..]);
            let after_clear = emu.snapshot_with_delta(after_out.revision);
            assert!(
                after_clear.reset,
                "seq {:?} split at {split_at} must trigger reset=true",
                String::from_utf8_lossy(seq)
            );
            assert_eq!(
                after_clear.changed_rows.len(),
                24,
                "seq {:?} split at {split_at} must return all 24 rows on reset",
                String::from_utf8_lossy(seq)
            );
        }
    }

    // Control: CSI 0 J and CSI 0;2 J (first parameter 0 = erase below cursor) must NOT force
    // full-screen reset and must preserve lines above cursor in vt100.
    for partial_seq in [b"\x1b[0J".as_slice(), b"\x1b[0;2J".as_slice()] {
        for split_at in 1..partial_seq.len() {
            let mut emu = TerminalGridEmulator::new(80, 24);
            let init = emu.snapshot_with_delta(0);
            emu.process(b"keep-top\r\nsecond\r\n");
            let after_out = emu.snapshot_with_delta(init.revision);
            emu.process(&partial_seq[..split_at]);
            emu.process(&partial_seq[split_at..]);
            let after_partial = emu.snapshot_with_delta(after_out.revision);
            assert!(
                !after_partial.reset,
                "partial erase {:?} split at {split_at} must not force full-screen reset",
                String::from_utf8_lossy(partial_seq)
            );
            let snap = emu.snapshot();
            let top_line: String = snap.rows_data[0]
                .spans
                .iter()
                .map(|s| s.text.as_str())
                .collect();
            assert!(
                top_line.contains("keep-top"),
                "partial erase {:?} must keep visible text above cursor, got {top_line:?}",
                String::from_utf8_lossy(partial_seq)
            );
        }
    }
}

#[test]
fn highlight_workspace_code_capped_bounds_minified_single_line_large_file_and_utf8() {
    // 1. 88 KB single-line minified JS must bypass regex explosion, stay UTF-8 safe, and emit bounded JSON.
    let minified_js = "const a=1,b=2;function f(x){return x+a+b;}".repeat(2_100);
    assert!(minified_js.len() > 88_000);
    let minified_view = highlight_workspace_code_capped("js", &minified_js, 250);
    assert_eq!(minified_view.total_lines, 1);
    assert_eq!(minified_view.lines.len(), 1);
    assert!(minified_view.truncated);
    let minified_json = serde_json::to_string(&minified_view).expect("serialize minified");
    assert!(
        minified_json.len() < 16 * 1024,
        "minified JS highlight JSON must be tightly bounded, got {} bytes",
        minified_json.len()
    );

    // 2. Multi-byte UTF-8 single line exceeding per-line byte budget truncates cleanly on char boundary.
    let cjk_long = "鸿蒙🚀".repeat(1_000);
    assert!(cjk_long.len() > MAX_WORKSPACE_HIGHLIGHT_LINE_PREVIEW_BYTES);
    let cjk_view = highlight_workspace_code_capped("rust", &cjk_long, 250);
    assert_eq!(cjk_view.total_lines, 1);
    assert!(cjk_view.truncated);
    let cjk_line_bytes: usize = cjk_view.lines[0].tokens.iter().map(|t| t.text.len()).sum();
    assert!(cjk_line_bytes <= MAX_WORKSPACE_HIGHLIGHT_LINE_PREVIEW_BYTES);
    assert!(cjk_line_bytes > 0);

    // 3. 80,000-line multi-line JS reports exact total_lines and caps highlighted output at 250 lines.
    let giant_js = "export const n = 42;\n".repeat(80_000);
    let giant_view = highlight_workspace_code_capped("js", &giant_js, 250);
    assert_eq!(giant_view.total_lines, 80_000);
    assert!(giant_view.truncated);
    assert_eq!(giant_view.lines.len(), MAX_WORKSPACE_HIGHLIGHT_LINES);

    // 4. R3-P1-3: Pre-clipped 4,095-byte single JS identifier (from emoji surrogate boundary)
    //    marked in `plain_line_numbers = &[1]` bypasses syntect regex backtracking in O(1),
    //    emitting 1 single plain-text span with `truncated == true`.
    let long_ident = "a".repeat(4_095);
    let clipped_view =
        highlight_workspace_code_capped_with_plain_lines("js", &long_ident, 250, &[1]);
    assert!(clipped_view.truncated);
    assert_eq!(clipped_view.lines.len(), 1);
    assert_eq!(clipped_view.lines[0].tokens.len(), 1);
    assert_eq!(clipped_view.lines[0].tokens[0].text.len(), 4_095);
    assert_eq!(clipped_view.lines[0].tokens[0].fg_hex, DARK_PLAIN_FG_HEX);

    // 5. R5-Nit-1: Large 16,250-line file with empty line 250 returns full 250 lines on BOTH
    //    the full async buffer AND the sync pre-clipped buffer ending in `\n\n`!
    let mut full_empty_250 = "const a = 12345;\n".repeat(249);
    full_empty_250.push('\n');
    full_empty_250.push_str(&"const b = 67890;\n".repeat(16_000));
    let async_empty_250 = highlight_workspace_code_capped("js", &full_empty_250, 250);
    assert_eq!(async_empty_250.total_lines, 16_250);
    assert!(async_empty_250.total_lines_exact);
    assert!(async_empty_250.truncated);
    assert_eq!(async_empty_250.lines.len(), 250);
    assert_eq!(async_empty_250.lines[249].line_number, 250);
    assert!(async_empty_250.lines[249].tokens.is_empty());

    let mut sync_clipped_empty_250 = "const a = 12345;\n".repeat(249);
    sync_clipped_empty_250.push('\n');
    let sync_empty_250 =
        highlight_workspace_code_capped_with_plain_lines("js", &sync_clipped_empty_250, 250, &[]);
    assert_eq!(sync_empty_250.total_lines, 250);
    assert_eq!(sync_empty_250.lines.len(), 250);
    assert_eq!(sync_empty_250.lines[249].line_number, 250);
    assert!(sync_empty_250.lines[249].tokens.is_empty());

    // 6. R5-P1: Mid-file 65,536-char line 2 clipped to 4,096 B with `plain_line_numbers = &[2]`
    //    emits 250 lines with syntax tokens on lines 1 and 3 and 1 plain span on line 2.
    let mut mid_clipped = String::from("const first = 1;\n");
    mid_clipped.push_str("// ");
    mid_clipped.push_str(&"c".repeat(4_093));
    mid_clipped.push('\n');
    mid_clipped.push_str(&"const val = 42;\n".repeat(248));
    let mid_view = highlight_workspace_code_capped_with_plain_lines("js", &mid_clipped, 250, &[2]);
    assert!(mid_view.truncated);
    assert_eq!(mid_view.lines.len(), 250);
    assert!(mid_view.lines[0].tokens.len() >= 3);
    assert_eq!(mid_view.lines[1].tokens.len(), 1);
    assert_eq!(mid_view.lines[1].tokens[0].fg_hex, DARK_PLAIN_FG_HEX);
    assert!(mid_view.lines[2].tokens.len() >= 3);
}

#[test]
fn rich_blocks_emit_deterministic_content_hash_and_detect_streaming_highlight_transition() {
    let streaming = parse_markdown_blocks("```rust\nlet x = 42;", true);
    let settled = parse_markdown_blocks("```rust\nlet x = 42;\n```", false);
    let settled_again = parse_markdown_blocks("```rust\nlet x = 42;\n```", false);

    let extract_hash = |b: &RichBlockView| match b {
        RichBlockView::CodeBlock { content_hash, .. }
        | RichBlockView::Paragraph { content_hash, .. }
        | RichBlockView::Heading { content_hash, .. } => content_hash.clone(),
        _ => String::new(),
    };

    let h_stream = extract_hash(&streaming[0]);
    let h_settled = extract_hash(&settled[0]);
    let h_settled_2 = extract_hash(&settled_again[0]);
    assert_eq!(h_stream.len(), 16);
    assert_eq!(h_settled.len(), 16);
    assert_eq!(h_settled, h_settled_2);
    assert_ne!(
        h_stream, h_settled,
        "transition from plain streaming code to syntax-highlighted code must change content_hash"
    );
}

#[test]
fn code_highlight_lru_cache_promotes_hot_entries_past_eviction_and_returns_shared_arc() {
    let mut lru = CodeHighlightLruCache::with_capacity(3);
    let mk_key = |idx: u64| CodeHighlightCacheKey {
        lang_hash: fnv1a_64(b"rs"),
        content_hash: idx,
        content_len: 10,
        max_highlighted_lines: 250,
    };
    let mk_lines = |n: u32| {
        Arc::new(vec![HighlightedLineView {
            line_number: n,
            tokens: vec![HighlightedTokenView {
                text: format!("line_{n}"),
                fg_hex: DARK_PLAIN_FG_HEX.into(),
                light_fg_hex: LIGHT_PLAIN_FG_HEX.into(),
                bold: false,
                italic: false,
            }],
        }])
    };

    lru.insert(mk_key(1), "rs", "code_1", mk_lines(1));
    lru.insert(mk_key(2), "rs", "code_2", mk_lines(2));
    lru.insert(mk_key(3), "rs", "code_3", mk_lines(3));
    assert_eq!(lru.total_entries, 3);

    // Same hash bucket with a different language token must miss instead of colliding.
    assert!(lru.get(mk_key(1), "ts", "code_1").is_none());

    // Promote key 1 to MRU via `get()`. Under FIFO it would have been evicted next;
    // under true LRU, untouched key 2 MUST be evicted instead!
    let hit_1 = lru.get(mk_key(1), "rs", "code_1").expect("key 1 hit");
    assert_eq!(hit_1[0].line_number, 1);

    lru.insert(mk_key(4), "rs", "code_4", mk_lines(4));
    assert_eq!(lru.total_entries, 3);
    assert!(
        lru.get(mk_key(1), "rs", "code_1").is_some(),
        "hot entry promoted by get() must survive LRU eviction"
    );
    assert!(
        lru.get(mk_key(2), "rs", "code_2").is_none(),
        "least-recently-used entry must be evicted first"
    );
    assert!(lru.get(mk_key(3), "rs", "code_3").is_some());
    assert!(lru.get(mk_key(4), "rs", "code_4").is_some());

    // Global highlight cache returns the exact same `Arc` pointer on repeated hits (zero Vec clone).
    let sample = "fn add(a: i32, b: i32) -> i32 { a + b }\n";
    let arc_a = highlight_code_lines_capped_arc("rust", sample, 250);
    let arc_b = highlight_code_lines_capped_arc("rust", sample, 250);
    assert!(
        Arc::ptr_eq(&arc_a, &arc_b),
        "highlight_code_lines_capped_arc must share Arc without deep-cloning Vec"
    );
    // Adjacent tokens with identical (dark_rgb, light_rgb, bold, italic) must be coalesced cleanly.
    for line in arc_a.iter() {
        for pair in line.tokens.windows(2) {
            let same_style = pair[0].fg_hex == pair[1].fg_hex
                && pair[0].light_fg_hex == pair[1].light_fg_hex
                && pair[0].bold == pair[1].bold
                && pair[0].italic == pair[1].italic;
            assert!(
                !same_style,
                "adjacent tokens with identical dual-theme styles must be coalesced"
            );
        }
    }
}

#[test]
fn parses_markdown_and_html_images_videos_and_audio_into_media_blocks() {
    let md = concat!(
        "Look at the UI:\n\n",
        "![Home screenshot](screenshots/home.png)\n\n",
        "![Walkthrough clip](recordings/demo.mp4)\n\n",
        "<video src=\"clips/intro.webm\" title=\"Intro\"></video>\n\n",
        "<audio src=\"voice/note.mp3\" alt=\"Voice note\"></audio>\n",
    );
    let blocks = parse_markdown_blocks(md, false);
    let media_blocks: Vec<(&str, &str, &str)> = blocks
        .iter()
        .filter_map(|b| match b {
            RichBlockView::Media {
                url,
                alt,
                media_kind,
                content_hash,
            } => {
                assert!(!content_hash.is_empty());
                Some((url.as_str(), alt.as_str(), media_kind.as_str()))
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        media_blocks,
        vec![
            ("screenshots/home.png", "Home screenshot", "image"),
            ("recordings/demo.mp4", "Walkthrough clip", "video"),
            ("clips/intro.webm", "Intro", "video"),
            ("voice/note.mp3", "Voice note", "audio"),
        ]
    );
}

#[test]
fn terminal_incremental_scrollback_matches_bulk_reference_across_overflow_alt_screen_and_deltas() {
    let mut incremental = TerminalGridEmulator::new(80, 24);
    let mut bulk = TerminalGridEmulator::new(80, 24);
    let mut all_bytes = Vec::new();

    // Exceed 2000-line scrollback capacity using mixed single-line and multi-line chunks
    for i in 1..=2150usize {
        let line = format!("\x1b[32mline-{i:04}\x1b[0m payload\r\n");
        all_bytes.extend_from_slice(line.as_bytes());
        incremental.process(line.as_bytes());
    }
    bulk.process(&all_bytes);

    assert_eq!(incremental.scrollback_lines().len(), 2000);
    assert_eq!(incremental.scrollback_lines(), bulk.scrollback_lines());
    assert_eq!(incremental.snapshot(), bulk.snapshot());

    // In-place row update without scrolling must omit scrollback_lines in delta
    let rev_before_inplace = incremental.revision();
    incremental.process(b"\x1b[1;1H\x1b[1;31mSTATUS-OK\x1b[0m");
    let inplace_delta = incremental.snapshot_with_delta_for_slot(1, rev_before_inplace);
    assert!(!inplace_delta.reset);
    assert_eq!(inplace_delta.changed_rows.len(), 1);
    assert_eq!(inplace_delta.changed_rows[0].row_index, 0);
    assert!(
        inplace_delta.scrollback_lines.is_none(),
        "in-place viewport edit without scroll must omit scrollback_lines"
    );

    // Scrolling 1 new line off top must include updated scrollback_lines in delta
    let rev_before_scroll = incremental.revision();
    incremental.process(b"\x1b[24;1H\r\nscrolled-tail-2151\r\n");
    let scroll_delta = incremental.snapshot_with_delta_for_slot(1, rev_before_scroll);
    assert!(!scroll_delta.reset);
    assert!(scroll_delta.scrollback_lines.is_some());
    assert_eq!(incremental.scrollback_lines().len(), 2000);

    // Alternate screen enter + scroll + exit must preserve primary scrollback cleanly
    let saved_sb = incremental.scrollback_lines().to_vec();
    incremental.process(b"\x1b[?1049h\x1b[2Jalt-screen-line\r\n");
    assert!(incremental.scrollback_lines().is_empty());
    incremental.process(b"\x1b[?1049l");
    assert_eq!(incremental.scrollback_lines(), saved_sb.as_slice());

    // CSI 3 J (clear scrollback) followed immediately by new lines in the same chunk
    let mut mixed_clear = b"\x1b[3J\x1b[2J\x1b[H".to_vec();
    for i in 1..=35 {
        mixed_clear.extend_from_slice(format!("fresh-{i}\r\n").as_bytes());
    }
    incremental.process(&mixed_clear);
    let mut ref_after_clear = TerminalGridEmulator::new(80, 24);
    ref_after_clear.process(&mixed_clear);
    assert_eq!(
        incremental.scrollback_lines(),
        ref_after_clear.scrollback_lines()
    );
    assert_eq!(incremental.snapshot(), ref_after_clear.snapshot());
}

#[test]
fn parse_markdown_blocks_supports_html_source_tags_without_auto_promoting_media_links() {
    let md = "\
<video controls width=\"640\">
  <source src=\"recordings/walkthrough.mp4\" type=\"video/mp4\">
</video>

<audio controls>
  <source src=\"voice/summary.mp3\" type=\"audio/mpeg\">
</audio>

![Already embedded](shots/home.png)

Check [Home Again](shots/home.png), [Hero Render](renders/hero.png), [Demo Clip](file:///tmp/demo%20clip.mp4), [Voice](voice/note.mp3), [Spec](docs/spec.pdf), and [External](https://example.com/pic.png).

1. List item with [Diff Image](file:///home/user/.cache/diffs/a.jpg) and [Demo Video](file:///home/user/.cache/diffs/b.mp4).";

    let blocks = parse_markdown_blocks(md, false);
    let media_blocks: Vec<(&str, &str)> = blocks
        .iter()
        .filter_map(|b| match b {
            RichBlockView::Media {
                url, media_kind, ..
            } => Some((url.as_str(), media_kind.as_str())),
            _ => None,
        })
        .collect();

    assert_eq!(
        media_blocks,
        vec![
            ("recordings/walkthrough.mp4", "video"),
            ("voice/summary.mp3", "audio"),
            ("shots/home.png", "image"),
        ],
        "only explicit Markdown/HTML media embeds may produce Media blocks; media links must remain inline links"
    );

    let inline_links: Vec<&str> = blocks
        .iter()
        .flat_map(|b| match b {
            RichBlockView::Paragraph { spans, .. } | RichBlockView::ListItem { spans, .. } => {
                spans.as_slice()
            }
            _ => &[],
        })
        .filter_map(|s| s.link_url.as_deref())
        .collect();
    assert_eq!(
        inline_links,
        vec![
            "shots/home.png",
            "renders/hero.png",
            "file:///tmp/demo%20clip.mp4",
            "voice/note.mp3",
            "docs/spec.pdf",
            "https://example.com/pic.png",
            "file:///home/user/.cache/diffs/a.jpg",
            "file:///home/user/.cache/diffs/b.mp4",
        ]
    );
}

#[test]
fn streaming_normalizer_heals_unclosed_links_without_raw_url_bloat_or_reflow() {
    // 1. Unclosed file:// link URL -> emits `orbit-pending://link` with exact final display label!
    let md = "已修复 [OrbitMacStageTurnView.swift](file:///Users/jess/Code/orbit/apps/macos/Sources/Stage/OrbitMacStageTurnView";
    let blocks = parse_markdown_blocks(md, true);
    assert_eq!(blocks.len(), 1);
    match &blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible, "已修复 OrbitMacStageTurnView.swift");
            let link_span = spans
                .iter()
                .find(|s| s.text == "OrbitMacStageTurnView.swift")
                .expect("expected pending link span");
            assert_eq!(
                link_span.link_url.as_deref(),
                Some(STREAMING_PENDING_LINK_URL)
            );
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    // 2. Unclosed link inside unclosed bold (`**See [Docs](https://very.long/url`) closes both!
    let nested = "Check **See [Docs](https://example.com/very/long/path";
    let nested_blocks = parse_markdown_blocks(nested, true);
    match &nested_blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible, "Check See Docs");
            let link = spans.iter().find(|s| s.text == "Docs").expect("Docs span");
            assert!(link.bold);
            assert_eq!(link.link_url.as_deref(), Some(STREAMING_PENDING_LINK_URL));
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    // 3. Completed link with balanced parens (`https://en.wikipedia.org/wiki/Rust_(lang)`) stays real!
    let complete = "Read [Rust](https://en.wikipedia.org/wiki/Rust_(lang)) now";
    let complete_blocks = parse_markdown_blocks(complete, true);
    match &complete_blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let link = spans.iter().find(|s| s.text == "Rust").expect("Rust span");
            assert_eq!(
                link.link_url.as_deref(),
                Some("https://en.wikipedia.org/wiki/Rust_(lang)")
            );
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    // 4. Settled (`streaming = false`) NEVER emits `orbit-pending://link`.
    let settled_blocks = parse_markdown_blocks(md, false);
    for block in &settled_blocks {
        if let RichBlockView::Paragraph { spans, .. } = block {
            for span in spans {
                assert_ne!(
                    span.link_url.as_deref(),
                    Some(STREAMING_PENDING_LINK_URL),
                    "settled parse must never emit streaming pending link sentinel"
                );
            }
        }
    }
}

#[test]
fn streaming_normalizer_heals_inline_styles_directives_images_tables_and_setext_guards() {
    // 1. Unclosed bold, partial `**bold*`, strikethrough, inline code, and bare trailing openers.
    let bold_blocks = parse_markdown_blocks("Here is **important", true);
    match &bold_blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            assert_eq!(spans[1].text, "important");
            assert!(spans[1].bold);
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    let half_close = parse_markdown_blocks("Here is **important*", true);
    match &half_close[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible, "Here is important");
            assert!(spans[1].bold);
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    let bare_opener = parse_markdown_blocks("Hello **", true);
    match &bare_opener[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible.trim_end(), "Hello");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    let code_blocks = parse_markdown_blocks("Run `cargo test", true);
    match &code_blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            assert_eq!(spans[1].text, "cargo test");
            assert!(spans[1].inline_code);
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    // 2. Unclosed `<orbit-artifact ...` and `<agent-embed ...` held back; `a < b` & `Vec<String` preserved!
    let directive_md = "Done. <orbit-artifact id=\"art_1\" title=\"Architecture";
    let dir_blocks = parse_markdown_blocks(directive_md, true);
    match &dir_blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible.trim(), "Done.");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    let math_cmp = parse_markdown_blocks("Compare a < b and Vec<String", true);
    match &math_cmp[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible, "Compare a < b and Vec<String");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    // 3. Unclosed image `![Chart](https://very-long...` held back (no raw URL leak).
    let img_md = "Summary:\n\n![Architecture](https://cdn.example.com/huge/diagram";
    let img_blocks = parse_markdown_blocks(img_md, true);
    assert_eq!(img_blocks.len(), 1);
    match &img_blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible, "Summary:");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    // 4. Setext heading false-trigger guard: paragraph + trailing `--` must NOT turn into H2!
    let setext_md = "First paragraph line\n--";
    let setext_blocks = parse_markdown_blocks(setext_md, true);
    assert_eq!(setext_blocks.len(), 1);
    assert!(
        matches!(&setext_blocks[0], RichBlockView::Paragraph { .. }),
        "trailing `--` under paragraph must stay Paragraph, not flash into Heading: {:?}",
        setext_blocks[0]
    );

    // 5. Table header two-line confirmation + trailing incomplete row cell padding.
    let table_header_only = "Intro\n\n| File | Status |";
    let th_blocks = parse_markdown_blocks(table_header_only, true);
    assert_eq!(
        th_blocks.len(),
        1,
        "unconfirmed single table header line must be held back"
    );

    let table_partial_sep = "Intro\n\n| File | Status |\n| --- |";
    let ts_blocks = parse_markdown_blocks(table_partial_sep, true);
    assert_eq!(
        ts_blocks.len(),
        1,
        "incomplete table separator row must hold back header"
    );

    let table_streaming_row = "| File | Status | Notes |\n| --- | --- | --- |\n| main.rs |";
    let tr_blocks = parse_markdown_blocks(table_streaming_row, true);
    match &tr_blocks[0] {
        RichBlockView::Table { headers, rows, .. } => {
            assert_eq!(headers.len(), 3);
            assert_eq!(rows.len(), 1);
            assert_eq!(
                rows[0].cells.len(),
                3,
                "streaming table row must pad missing cells"
            );
        }
        other => panic!("expected Table, got {other:?}"),
    }

    // 6. Currency `$50 USD` is preserved while unclosed LaTeX `$\frac{a}{b` is held back.
    let currency = parse_markdown_blocks("Budget is $50 USD", true);
    match &currency[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible, "Budget is $50 USD");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    let unclosed_latex = parse_markdown_blocks("Formula $\\frac{a}{b", true);
    match &unclosed_latex[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible.trim(), "Formula");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }
}

#[test]
fn streaming_code_block_highlights_completed_lines_incrementally_without_polluting_settled_cache() {
    let raw_snippet = "pub fn compute_streaming_9944(x: i32) -> i32 {\n    let y = x + 1;\n    y *";
    let md = format!("```rust\n{raw_snippet}");
    let blocks = parse_markdown_blocks(&md, true);
    assert_eq!(blocks.len(), 1);
    match &blocks[0] {
        RichBlockView::CodeBlock {
            language,
            raw_code,
            lines,
            ..
        } => {
            assert_eq!(language, "rust");
            assert_eq!(lines.len(), 3);
            // Completed lines 1 & 2 are genuinely syntax-highlighted (multiple colored tokens),
            // while active trailing line 3 stays plain single-token.
            assert!(
                lines[0].tokens.len() > 1,
                "completed line 1 in streaming code block must be syntax highlighted: {:?}",
                lines[0].tokens
            );
            assert!(
                lines[1].tokens.len() > 1,
                "completed line 2 in streaming code block must be syntax highlighted: {:?}",
                lines[1].tokens
            );
            assert_eq!(lines[2].tokens.len(), 1);
            assert_eq!(lines[2].tokens[0].text, "    y *");
            // Streaming code highlighting uses its own dedicated cache and must NOT pollute settled LRU!
            assert!(!code_highlight_cache_contains("rust", raw_code));
            assert!(!code_highlight_cache_contains(
                "rust",
                "pub fn compute_streaming_9944(x: i32) -> i32 {\n    let y = x + 1;\n"
            ));
        }
        other => panic!("expected CodeBlock, got {other:?}"),
    }
}

#[test]
fn memory_optimizations_hex_color_arc_sharing_byte_budget_and_evictable_syntax_set() {
    use std::sync::Arc;

    // 1. Compact inline HexColor keeps HighlightedTokenView <= 48 bytes with zero color heap allocs
    //    and serializes identically to plain "#RRGGBB" strings.
    assert!(
        std::mem::size_of::<HexColor>() <= 8,
        "HexColor must fit in 8 bytes, got {}",
        std::mem::size_of::<HexColor>()
    );
    assert!(
        std::mem::size_of::<HighlightedTokenView>() <= 48,
        "HighlightedTokenView must fit in <= 48 bytes, got {}",
        std::mem::size_of::<HighlightedTokenView>()
    );
    let hex = HexColor::from_rgb(0xC6, 0x78, 0xDD);
    assert_eq!(hex.as_str(), "#C678DD");
    let json = serde_json::to_string(&hex).expect("serialize HexColor");
    assert_eq!(json, "\"#C678DD\"");
    let decoded: HexColor = serde_json::from_str(&json).expect("deserialize HexColor");
    assert_eq!(decoded, hex);

    // 2. Settled CodeBlock.lines shares Arc directly with CODE_HIGHLIGHT_CACHE (zero deep clone)
    //    and coalesced token vectors are shrunk to fit (no wasted Vec::with_capacity(8) slack).
    let snippet = "pub fn mem_opt_arc_probe_771() -> usize {\n    42\n}";
    let md = format!("```rust\n{snippet}\n```");
    let blocks = parse_markdown_blocks(&md, false);
    assert_eq!(blocks.len(), 1);
    match &blocks[0] {
        RichBlockView::CodeBlock { lines, .. } => {
            let cached = highlight_code_lines_capped_arc("rust", snippet, usize::MAX);
            assert!(
                Arc::ptr_eq(lines, &cached),
                "CodeBlock.lines must share Arc with highlight cache without deep cloning"
            );
            for line in lines.iter() {
                assert_eq!(
                    line.tokens.capacity(),
                    line.tokens.len(),
                    "highlighted token vec should shrink_to_fit without capacity slack"
                );
            }
        }
        other => panic!("expected CodeBlock, got {other:?}"),
    }

    // 3. Byte-budgeted CodeHighlightLruCache evicts older entries once total_bytes > max_bytes
    //    even while entry count is far below capacity.
    let mut lru = CodeHighlightLruCache::with_limits(64, 2_048);
    for i in 0..8usize {
        let code = format!("let buf_{i} = \"{}\";", "x".repeat(400));
        let line = HighlightedLineView {
            line_number: 1,
            tokens: vec![HighlightedTokenView {
                text: code.clone(),
                fg_hex: HexColor::from_str_lossy("#E2E8F0"),
                light_fg_hex: HexColor::from_str_lossy("#24292F"),
                bold: false,
                italic: false,
            }],
        };
        let key = CodeHighlightCacheKey {
            lang_hash: fnv1a_64(b"rust"),
            content_hash: fnv1a_64(code.as_bytes()),
            content_len: code.len(),
            max_highlighted_lines: usize::MAX,
        };
        lru.insert(key, "rust", &code, Arc::new(vec![line]));
    }
    assert!(
        lru.total_entries < 8,
        "byte budget must evict older entries below count cap (entries={}, bytes={})",
        lru.total_entries,
        lru.total_bytes
    );
    assert!(
        lru.total_bytes <= 2_048 || lru.total_entries == 1,
        "byte budget must be respected (entries={}, bytes={})",
        lru.total_entries,
        lru.total_bytes
    );

    // 4. Evictable SyntaxSet releases cleanly and reloads transparently on the next highlight call.
    let before = highlight_code_lines("rust", "fn reload_check_881() { let v = 1; }");
    assert!(before[0].tokens.len() > 1);
    let evicted = clear_syntax_set_cache();
    assert!(
        evicted,
        "clear_syntax_set_cache should evict loaded SyntaxSet"
    );
    let after = highlight_code_lines("rust", "fn reload_check_882() { let v = 2; }");
    assert!(
        after[0].tokens.len() > 1,
        "SyntaxSet must transparently reload after eviction"
    );
}

#[test]
fn streaming_multiline_directives_and_intraword_stars_never_leak_or_false_italicize() {
    // 1. Multi-line <orbit-artifact> with blank lines, <style>, backticks, `$`, and `*` is held back cleanly.
    let multiline_artifact = "Summary done.\n\n<orbit-artifact id=\"art_9\" title=\"Demo\">\n<style>\nbody { color: red; }\n</style>\n\nconst msg = `hello $x and *star";
    let art_blocks = parse_markdown_blocks(multiline_artifact, true);
    assert_eq!(art_blocks.len(), 1);
    match &art_blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible.trim(), "Summary done.");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    // 2. Single-paragraph <orbit-artifact> containing unclosed backtick / link / `$` must hold back
    //    back to `<orbit-artifact`, never leaking the opening tag.
    let inline_artifact = "Done. <orbit-artifact id=\"a1\">const s = `unclosed";
    let inline_blocks = parse_markdown_blocks(inline_artifact, true);
    assert_eq!(inline_blocks.len(), 1);
    match &inline_blocks[0] {
        RichBlockView::Paragraph { spans, .. } => {
            let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
            assert_eq!(visible.trim(), "Done.");
        }
        other => panic!("expected Paragraph, got {other:?}"),
    }

    // 3. Intraword / glob `*` like `src/*.rs` or `2*3` must NOT synthesize a trailing `*` italic close.
    for sample in [
        "Check src/*.rs plus remaining text",
        "Compute 2*3 plus remaining text",
        "Match foo*bar plus remaining text",
    ] {
        let glob_blocks = parse_markdown_blocks(sample, true);
        assert_eq!(glob_blocks.len(), 1);
        match &glob_blocks[0] {
            RichBlockView::Paragraph { spans, .. } => {
                assert!(
                    spans.iter().all(|s| !s.italic),
                    "single glob/multiplication `*` in `{sample}` must not trigger synthetic italics: {spans:?}"
                );
                let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
                assert_eq!(visible, sample);
            }
            other => panic!("expected Paragraph, got {other:?}"),
        }
    }

    // 4. Streaming emphasis with trailing whitespace (`**important `) must close BEFORE the
    //    trailing space so CommonMark §6.2 renders bold without flashing literal `**`.
    for (sample, expected_bold) in [
        ("Here is **important ", "important"),
        ("Here is **important [", "important"),
        ("Here is **bold *", "bold"),
    ] {
        let blocks = parse_markdown_blocks(sample, true);
        assert_eq!(blocks.len(), 1);
        match &blocks[0] {
            RichBlockView::Paragraph { spans, .. } => {
                assert!(
                    spans
                        .iter()
                        .any(|s| s.bold && s.text.contains(expected_bold)),
                    "trailing whitespace in `{sample}` must stay bold without literal **: {spans:?}"
                );
                let visible: String = spans.iter().map(|s| s.text.as_str()).collect();
                assert!(
                    !visible.contains("**"),
                    "must not flash literal `**` in `{sample}` -> `{visible}`"
                );
            }
            other => panic!("expected Paragraph, got {other:?}"),
        }
    }
}

#[test]
fn diff_two_texts_timeout_and_oversized_line_highlight_stay_bounded() {
    let long_minified_line = format!("const payload = \"{}\";", "a".repeat(3_000));
    let lines = highlight_code_lines_capped("js", &long_minified_line, 50);
    assert_eq!(lines.len(), 1);
    assert_eq!(
        lines[0].tokens.len(),
        1,
        ">2 KiB single-line minified JS must bypass syntect regex tokenization in O(1)"
    );
    assert_eq!(lines[0].tokens[0].text, long_minified_line);

    let old_doc: String = (0..2_000).map(|i| format!("old_line_{i}\n")).collect();
    let new_doc: String = (0..2_000).map(|i| format!("new_line_{i}\n")).collect();
    let view = diff_two_texts("src/huge.rs", &old_doc, &new_doc);
    assert_eq!(view.additions, 2_000);
    assert_eq!(view.deletions, 2_000);
    assert!(view.lines.len() <= MAX_RENDERED_DIFF_LINES_PER_FILE + 1);
}
