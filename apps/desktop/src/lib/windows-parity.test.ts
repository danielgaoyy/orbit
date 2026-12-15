import { capturePasteScope } from "./scoped-paste.ts";
import { resolveTerminalCwd, canOfferDestination, matchesDestination } from "./terminal-destination.ts";
import { selectedCommand } from "./xterm-osc133.ts";
import { encodeTerminalPaste, createInputOwnership } from "./terminal-paste.ts";
import { isAgentInGitRepo } from "./projects.ts";
import { workspaceEntryPath } from "./host-path.ts";
import assert from "node:assert/strict";
import { it } from "node:test";
import { sanitizeCustomKeybindings, eventToChord, findShortcutConflicts, isOsReservedChord, matchApprovalShortcut, matchesActionChord } from "./shortcut-registry.ts";
import { matchDesktopZoomAction } from "./typography.ts";
import { terminalFileLinks } from "./terminal-links.ts";
import { revealXtermMatch, readLogicalLine, searchXtermBuffer } from "./xterm-search.ts";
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
  const target = { modes: { bracketedPasteMode: false }, paste: async (text: string) => { pasted.push(text); } };
  const unregister = registerPasteTarget("a", "1", target);
  assert.equal(await pasteForReview("a", "1", "echo x\necho y"), false);
  assert.ok(await pasteForReview("a", "1", "echo x"));
  target.modes.bracketedPasteMode = true;
  assert.ok(await pasteForReview("a", "1", "echo x\necho y"));
  assert.deepEqual(pasted, ["echo x", "echo x\necho y"]);
  unregister();
});

it("discards late native clipboard data on host changes, scope changes and unmount", async () => {
  for (const change of ["host", "scope", "unmount"]) {
    const live = { host: "A", scope: "session" };
    let mounted = true;
    const origin = capturePasteScope(live.host, live.scope, () => live, () => mounted);
    let resolve!: (value: string[]) => void;
    const read = new Promise<string[]>(done => { resolve = done; });
    const staged: string[] = [];
    const pending = origin.attach(() => read, item => staged.push(item));
    if (change === "unmount") mounted = false;
    else live[change as keyof typeof live] = "B";
    resolve(["private.png"]);
    assert.equal(await pending, false);
    assert.deepEqual(staged, []);
  }
});

it("dispatches US Overview and split chords but preserves layout text and dead keys", () => {
  const event = { ...ctrl, altKey: true, key: "o", code: "KeyO", getModifierState: () => false };
  const ctx = { isMac: false, terminalHasFocus: true, findOpen: false, hasCommandBlocks: false, canSplit: true };
  assert.ok(matchesActionChord(event, "toggle_overview_hud", {}, false));
  assert.equal(resolveTerminalPaneShortcut({ ...event, key: "d", code: "KeyD" }, ctx), "split_vertical");
  for (const key of ["Dead", "ó", "đ", "@", "€", "{", "}", "x"]) {
    assert.equal(eventToChord({ ...event, key }, false), null);
    assert.equal(resolveTerminalPaneShortcut({ ...event, key, code: "KeyD" }, ctx), null);
  }
});

it("keeps workspace creation relative and matches UNC repos case insensitively", () => {
  for (const path of ["C:\\src", "\\\\server\\share\\file", "\\\\?\\C:\\file", "/etc/passwd", "../a"]) {
    assert.equal(workspaceEntryPath(path), null);
  }
  assert.equal(workspaceEntryPath("src\\a.rs"), "src/a.rs");
  const inRepo = (cwd: string, path: string) => isAgentInGitRepo("A", { cwd } as never,
    { workspaces: [], discovered_projects: [{ path, is_git_repo: true }] } as never);
  assert.ok(inRepo("\\\\Srv\\Share\\Repo\\src", "//srv/share/repo"));
  assert.equal(inRepo("/Repo/src", "/repo"), false);
  assert.deepEqual(terminalFileLinks('C:\\repo\\app.exe failed at src/foo.rs:3:4 "C:\\My Repo\\src\\foo.rs:3:4"')
    .map(l => l.target.rawPath), ["src/foo.rs", "C:\\My Repo\\src\\foo.rs"]);
});

it("validates terminal host, identity, workspace and preexisting IDs", () => {
  const tab = { hostId: "A", terminalId: "new", cwd: "/repo" };
  const req = { hostId: "A", expectedCwd: "/repo", known: new Set(["old"]) };
  assert.equal(canOfferDestination(req, { ...tab, terminalId: "old" }), false);
  assert.equal(canOfferDestination(req, tab), true);
  for (const changed of [{ cwd: "/other" }, { terminalId: "replaced" }, { hostId: "B" }]) {
    assert.equal(matchesDestination({ ...tab, ...changed }, "A", "new", "/repo"), false);
  }
});

it("serializes pending pastes, confirms multiline and propagates IPC failures", async () => {
  const calls: string[] = [];
  const send = (s: string, confirm?: () => boolean) => pasteForReview("A", "pty", s, () => true, confirm);
  const pending = [send("a"), send("b")];
  await Promise.resolve();
  const unregister = registerPasteTarget("A", "pty", { modes: { bracketedPasteMode: false },
    async paste(s) {
      if (s === "fail") throw new Error("write failed");
      calls.push(s);
    } });
  assert.deepEqual(await Promise.all(pending), [true, true]);
  await assert.rejects(send("fail"), /write failed/);
  for (const s of ["\x1b[200~", "a\x1b[201~b", "a\rb", "a\nb"]) assert.equal(await send(s), false);
  assert.ok(await send("a\nb", () => true));
  assert.deepEqual(calls, ["a", "b", "a\nb"]);
  assert.equal(encodeTerminalPaste("a\r\nb", true), "\x1b[200~a\rb\x1b[201~");
  unregister();
});

it("shares wide wrap padding and cell offsets across search, OSC commands and output", () => {
  const rows = [["a","b","c",""],["中","","d","e"]];
  const buffer = { length: 2, getLine(row: number) {
    const cells = rows[row];
    if (!cells) return;
    return { isWrapped: row === 1, length: 4,
      translateToString: (_trim?: boolean, start = 0) => row === 0 ? "abc ".slice(start) : "中de",
      getCell: (x: number) => ({ getChars: () => cells[x], getWidth: () => row || x !== 3 ? (x === 0 && row ? 2 : cells[x] ? 1 : 0) : 1 }) };
  }};
  assert.equal(readLogicalLine(buffer, 1).text, "abc中de");
  const tracker = createOsc133Tracker();
  tracker.handleOsc("B", { row: 0, col: 1 });
  tracker.handleOsc("C", { row: 2, col: 0 }, buffer);
  const block = tracker.getBlocks()[0];
  assert.equal(block.commandLine, "bc中de");
  assert.equal(extractOsc133BlockOutput({ ...block, outputStartRow: 0 }, buffer, 2), "abc中de");
  assert.equal(selectedCommand([block], block.id + 1), null);
  tracker.reset();
  assert.deepEqual(tracker.getBlocks(), []);
});

it("invalidates delayed reads and queued paste across hide and restore without affecting detached windows", async () => {
  const pane = createInputOwnership();
  const detached = createInputOwnership();
  pane.update(true);
  detached.update(true);
  const independent = detached.capture();
  const readOwner = pane.capture();
  const read = Promise.resolve("late").then(text => readOwner() && text);
  const calls: string[] = [];
  const unregister = registerPasteTarget("a", "active", {
    modes: { bracketedPasteMode: true }, paste(text) { calls.push(text); },
  });
  try {
    const queued = pasteForReview("a", "active", "queued", pane.capture());
    pane.update(false);
    pane.update(true);
    assert.equal(await read, false);
    assert.equal(await queued, false);
    assert.deepEqual(calls, []);
    assert.equal(independent(), true);
    assert.ok(await pasteForReview("a", "active", "fresh", pane.capture()));
  } finally { unregister(); }
});

it("aborts the queued batch when native terminal delivery rejects", async () => {
  const writes: string[] = [];
  const unregister = registerPasteTarget("a", "fail", {
    modes: { bracketedPasteMode: true },
    async paste(text) { writes.push(text); throw Error("unattached"); },
  });
  try {
    const batch = ["one", "two"].map(text => pasteForReview("a", "fail", text));
    await Promise.all(batch.map(p => assert.rejects(p, /unattached/)));
    assert.deepEqual(writes, ["one"]);
  } finally { unregister(); }
});

it("expands home only for the intended terminal and directory", () => {
  for (const home of ["/home/alice", "C:\\Users\\Alice"]) {
    for (const relative of ["~", "~/proj", "~\\proj"]) {
      const cwd = home + (relative === "~" ? "" : home.startsWith("/") ? "/proj" : "\\proj");
      const expected = resolveTerminalCwd(relative, home);
      assert.ok(expected);
      const tab = { hostId: "A", terminalId: "new", cwd };
      assert.ok(matchesDestination(tab, "A", "new", expected));
      assert.ok(!matchesDestination(tab, "B", "new", expected));
      assert.ok(!matchesDestination(tab, "A", "other", expected));
      assert.ok(!matchesDestination({ ...tab, cwd: "/fallback" }, "A", "new", expected));
    }
  }
});

it("reserves browser keys only on Windows/Linux and leaves shifted chords available", () => {
  for (const chord of ["F5", "F7", "F11", "Mod+R", "Mod+U", "Alt+ArrowLeft", "Alt+ArrowRight"]) {
    assert.equal(isOsReservedChord(chord, false), true, chord);
    assert.equal(isOsReservedChord(chord, true), false, chord);
    const binding = { command_palette: chord };
    assert.deepEqual(sanitizeCustomKeybindings(binding, false), {});
    assert.deepEqual(sanitizeCustomKeybindings(binding, true), binding);
    if (chord.includes("+")) assert.equal(isOsReservedChord(chord.replace("+", "+Shift+"), false), false);
  }
});

it("discards C and D after B expires until a fresh A", () => {
  const markers: { line: number }[] = [];
  const tracker = createOsc133Tracker({ registerMarker(line) {
    const marker = { line, dispose() { this.line = -1; } };
    markers.push(marker);
    return marker;
  } });
  const emit = (event: string, row: number) => tracker.handleOsc(event, { row, col: 0 }, () => "unrelated");
  emit("A", 0);
  emit("B", 1);
  markers[1].line = -1;
  tracker.getBlocks();
  emit("C", 5);
  emit("D;1", 6);
  assert.deepEqual(tracker.getBlocks(), []);
  emit("A", 7);
  emit("C", 8);
  assert.equal(tracker.getBlocks().length, 1);
});

it("passive Find maintenance never moves the viewport or changes a selection", () => {
  const calls: string[] = [];
  const term = { rows: 12, cols: 80, buffer: { active: { length: 0, getLine: () => undefined } }, scrollToLine() { calls.push("jump"); },
    select() { calls.push("select"); }, clearSelection() { calls.push("clear"); } };
  const hit = { row: 20, col: 1, length: 2 };
  revealXtermMatch(term, hit, { focus: false });
  revealXtermMatch(term, null, { focus: false });
  assert.deepEqual(calls, []);
  revealXtermMatch(term, hit, { focus: true });
  assert.deepEqual(calls, ["jump", "select"]);
});
