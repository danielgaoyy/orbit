import assert from "node:assert/strict";
import { it } from "node:test";
import { eventToChord, findShortcutConflicts, isOsReservedChord, matchApprovalShortcut, matchesActionChord } from "./shortcut-registry.ts";
import { matchDesktopZoomAction } from "./typography.ts";
import { terminalFileLinks } from "./terminal-links.ts";
import { readLogicalLine, searchXtermBuffer } from "./xterm-search.ts";
import { createOsc133Tracker, extractOsc133BlockOutput, resolveTerminalPaneShortcut, terminalEditingAction } from "./xterm-osc133.ts";
import { registerPasteTarget, pasteForReview } from "./terminal-paste.ts";
import { parseOrbitLinkTarget, resolvePathAgainstBase } from "./file-links.ts";
import { normalizeMediaPathInput, resolveRelativeMediaPath } from "./media-utils.ts";
import { isAbsoluteHostPath } from "./host-path.ts";
import { matchesProjectDirectory, projectPathScopeKey } from "./projects.ts";

const ctrl = { key: "y", ctrlKey: true, altKey: false, shiftKey: false, metaKey: false };

it("reserves Ctrl+Y, Ctrl+Shift+Y and Ctrl+Backspace for editing when an editor owns focus", () => {
  for (const [key, shiftKey, action] of [
    ["y", false, "approve_allow"], ["Y", true, "approve_always"], ["Backspace", false, "approve_deny"],
  ] as const) {
    const event = { ...ctrl, key, shiftKey };
    assert.equal(matchApprovalShortcut(event, null, {}, false), action);
    for (const target of [{ tagName: "INPUT" }, { tagName: "TEXTAREA" }, { isContentEditable: true },
      ...[".cm-editor", ".xterm"].map(name => ({ closest: (selector: string) => selector.includes(name) }))]) {
      const editor = target as unknown as EventTarget;
      assert.equal(matchApprovalShortcut(event, editor, {}, false), null);
      assert.equal(matchApprovalShortcut({ ...event, target: editor }, null, {}, false), null);
    }
  }
});

it("leaves interrupt and kill-line to the PTY, with selection-aware copy and explicit editing keys", () => {
  const action = (key: string, shiftKey = false, selected = false) =>
    terminalEditingAction({ ...ctrl, key, shiftKey }, false, selected);
  assert.equal(action("c"), null);
  assert.equal(action("c", false, true), "copy");
  assert.equal(action("C", true), "copy");
  assert.equal(action("V", true), "paste");
  assert.equal(action("k"), null);
  assert.equal(action("K", true), "clear");
  assert.equal(terminalEditingAction({ ...ctrl, key: "k", metaKey: true, ctrlKey: false }, true, false), "clear");
});

it("matches Ctrl alternates and detects collisions without conflating macOS Control and Command", () => {
  for (const [key, shiftKey, action] of [
    ["Tab", false, "next_workspace_session"], ["Tab", true, "prev_workspace_session"],
    ["\x60", false, "toggle_terminal"],
  ] as const) {
    const event = { ...ctrl, key, shiftKey };
    for (const mac of [false, true]) {
      assert.ok(matchesActionChord(event, action, {}, mac));
      assert.ok(findShortcutConflicts("command_palette", eventToChord(event, mac)!, {}, mac)
        .some(conflict => conflict.id === action));
      assert.equal(matchesActionChord(event, action, { [action]: "Mod+F9" }, mac), false);
    }
    assert.equal(matchesActionChord({ ...event, ctrlKey: false, metaKey: true }, action, {}, true), false);
  }
  assert.equal(isOsReservedChord("Ctrl+W", false), true);
  assert.equal(isOsReservedChord("Ctrl+W", true), false);
});

it("AltGr and IME never dispatch shortcuts or zoom", () => {
  for (const event of [
    { ...ctrl, key: "đ", code: "KeyD", altKey: true },
    { ...ctrl, key: "d", code: "KeyD", altKey: true, getModifierState: (name: string) => name === "AltGraph" },
    { ...ctrl, key: "Process", code: "KeyD" },
    { ...ctrl, key: "=", code: "Equal", keyCode: 229 },
  ]) {
    assert.equal(eventToChord(event, false), null);
    assert.equal(matchDesktopZoomAction(event, false), null);
    assert.equal(resolveTerminalPaneShortcut(event, {
      isMac: false, terminalHasFocus: true, findOpen: false, hasCommandBlocks: true, canSplit: true,
    }), null);
  }
});

it("keeps drive, UNC and verbatim roots for links, media and rewind classification", () => {
  for (const path of ["C:\\repo\\a", "d:/a", "\\\\server\\share\\a", "//server/share/a", "/tmp/a"]) {
    assert.ok(isAbsoluteHostPath(path));
  }
  assert.equal(isAbsoluteHostPath("src\\a.rs"), false);
  assert.equal(isAbsoluteHostPath("C:local"), false);
  assert.equal(resolvePathAgainstBase("../../x.rs", "\\\\?\\C:\\dir\\file.md").direct, "C:/x.rs");
  assert.equal(resolveRelativeMediaPath("../../../a.png", "\\\\?\\UNC\\Server\\Share\\dir\\doc.md"), "//Server/Share/a.png");
  assert.equal(normalizeMediaPathInput("file://server/share/a.png"), "//server/share/a.png");
  const target = parseOrbitLinkTarget("file://server/share/a.rs:2");
  assert.equal(target?.kind === "file" && target.rawPath, "//server/share/a.rs");
});

it("matches Windows project scopes without folding POSIX paths or host IDs", () => {
  for (const [a, b] of [["c:\\Repo", "C:/repo"], ["\\\\Srv\\Share\\ABC", "//srv/share/abc"]]) {
    assert.ok(matchesProjectDirectory([a], b));
    assert.equal(projectPathScopeKey("A", a), projectPathScopeKey("A", b));
    assert.notEqual(projectPathScopeKey("A", a), projectPathScopeKey("a", b));
  }
  assert.equal(matchesProjectDirectory(["/Repo"], "/repo"), false);
});

it("tokenizes drive, UNC, quoted Unicode and POSIX locations with columns", () => {
  const text = '錯誤 C:\\foo\\bar.rs:12:5 C:/foo/bar.rs:12:5 \\\\server\\share\\a.rs:3 "C:\\工作 目录\\a.rs":7:8 src/テスト.rs:9';
  const links = terminalFileLinks(text);
  assert.deepEqual(links.map(({ target }) => [target.rawPath, target.startLine, target.column]), [
    ["C:\\foo\\bar.rs", 12, 5], ["C:/foo/bar.rs", 12, 5], ["\\\\server\\share\\a.rs", 3, null],
    ["C:\\工作 目录\\a.rs", 7, 8], ["src/テスト.rs", 9, null],
  ]);
  for (const link of links) assert.equal(text.slice(link.index, link.index + link.label.length), link.label);
  assert.deepEqual(terminalFileLinks("https://localhost:3000"), []);
});

it("uses CJK cells and joined wrapped rows for terminal search and link coordinates", () => {
  const rows = [["日", "", "本", "", "a"], ["b", "😀", "", "c", "d"]];
  const buffer = { length: 2, getLine(y: number) {
    const cells = rows[y];
    if (!cells) return;
    return { isWrapped: y === 1, length: cells.length, translateToString: () => cells.join(""),
      getCell: (x: number) => ({ getChars: () => cells[x], getWidth: () => !cells[x] ? 0 : cells[x + 1] === "" ? 2 : 1 }) };
  } };
  assert.deepEqual(searchXtermBuffer(buffer, "本ab😀").matches, [{ row: 0, col: 2, length: 6 }]);
  assert.deepEqual(searchXtermBuffer(buffer, "c").matches, [{ row: 1, col: 3, length: 1 }]);
  assert.deepEqual(readLogicalLine(buffer, 1).range(2, 2), { start: { x: 5, y: 1 }, end: { x: 1, y: 2 } });
});

it("follows OSC markers through reflow, joins soft wraps and drops trimmed blocks", () => {
  const markers: { line: number }[] = [];
  const tracker = createOsc133Tracker({ registerMarker(line) {
    const marker = { line, dispose() { this.line = -1; } };
    markers.push(marker);
    return marker;
  } });
  tracker.handleOsc("A", { row: 3, col: 0 });
  tracker.handleOsc("C", { row: 4, col: 0 });
  tracker.handleOsc("D;0", { row: 5, col: 0 });
  for (const marker of markers) marker.line -= 3;
  const block = tracker.getBlocks()[0];
  assert.equal(block.promptRow, 0);
  assert.equal(extractOsc133BlockOutput(block, row => ["", "中", "文"][row], 3, 10, row => row === 2), "中文");
  const prompt = markers.find(marker => marker.line === 0);
  assert.ok(prompt);
  prompt.line = -1;
  assert.equal(tracker.getBlocks().length, 0);
});

it("uses the live host terminal paste mode and never executes unquoted multiline commands", async () => {
  const pasted: string[] = [];
  const target = { modes: { bracketedPasteMode: false }, paste: (text: string) => pasted.push(text) };
  const unregister = registerPasteTarget("a", "1", target);
  assert.equal(await pasteForReview("a", "1", "echo x\necho y"), false);
  assert.ok(await pasteForReview("a", "1", "echo x"));
  target.modes.bracketedPasteMode = true;
  assert.ok(await pasteForReview("a", "1", "echo x\necho y"));
  assert.deepEqual(pasted, ["echo x", "echo x\necho y"]);
  unregister();
});
