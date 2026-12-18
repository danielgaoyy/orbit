#!/usr/bin/env node
/**
 * Generate static Android VectorDrawable avatars + Kotlin roster/composable
 * AND SwiftUI vector path roster/view directly from apps/desktop/src/lib/subagent-avatar.ts.
 *
 * Usage:
 *   node scripts/gen-mobile-avatars.mjs          # generate iOS & Android avatar assets
 *   node scripts/gen-mobile-avatars.mjs --check  # verify files match generated output
 */
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readdirSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const DESKTOP_AVATAR_TS = join(ROOT, 'apps/desktop/src/lib/subagent-avatar.ts');
const ANDROID_DRAWABLE_DIR = join(ROOT, 'apps/android/app/src/main/res/drawable');
const ANDROID_KT_PATH = join(
  ROOT,
  'apps/android/app/src/main/java/dev/orbit/android/ui/theme/OrbitSubagentAvatar.kt'
);
const IOS_SWIFT_PATH = join(
  ROOT,
  'apps/apple/Packages/OrbitAppleKit/Sources/OrbitAppleDesign/OrbitSubagentAvatar.swift'
);

const AVATAR_XML_RE = /^orbit_avatar_[a-z0-9_]+\.xml$/;
const SUPPORTED_SVG_COMMANDS = new Set([
  'M', 'm', 'L', 'l', 'H', 'h', 'V', 'v',
  'C', 'c', 'S', 's', 'Q', 'q', 'T', 't',
  'Z', 'z',
]);

function fail(message) {
  console.error(`gen-mobile-avatars: ERROR: ${message}`);
  process.exit(1);
}

function toSlug(id) {
  const slug = id.replace(/-/g, '_');
  if (!/^[a-z][a-z0-9_]*$/.test(slug)) {
    fail(`Invalid avatar id: ${id}`);
  }
  return slug;
}

/**
 * Convert CSS hex (#RRGGBB or #RRGGBBAA) to Android ARGB (#AARRGGBB) hex string.
 */
function cssHexToAndroidArgb(hex) {
  const clean = hex.trim();
  if (/^#[0-9a-fA-F]{6}$/.test(clean)) {
    return `#FF${clean.slice(1).toUpperCase()}`;
  }
  if (/^#[0-9a-fA-F]{8}$/.test(clean)) {
    const rgb = clean.slice(1, 7).toUpperCase();
    const alpha = clean.slice(7, 9).toUpperCase();
    return `#${alpha}${rgb}`;
  }
  fail(`Unsupported color literal: ${hex}`);
}

/**
 * Convert CSS hex (#RRGGBB or #RRGGBBAA) to Kotlin Color(0xAARRGGBB) literal.
 */
function cssHexToKotlinColor(hex) {
  const argb = cssHexToAndroidArgb(hex).slice(1);
  return `Color(0x${argb})`;
}

/**
 * Convert CSS hex (#RRGGBB or #RRGGBBAA) to Swift (hex: "#RRGGBB", alpha: Double) tuple.
 */
function cssHexToSwiftColor(hex) {
  const clean = hex.trim();
  if (/^#[0-9a-fA-F]{6}$/.test(clean)) {
    return { hex: clean.toUpperCase(), alpha: 1.0 };
  }
  if (/^#[0-9a-fA-F]{8}$/.test(clean)) {
    const rgb = `#${clean.slice(1, 7).toUpperCase()}`;
    const alpha = Number((parseInt(clean.slice(7, 9), 16) / 255).toFixed(3));
    return { hex: rgb, alpha };
  }
  fail(`Unsupported color literal: ${hex}`);
}

function assertSupportedSvgCommands(character) {
  for (const layer of [character.back, character.head, character.face, character.eyes]) {
    for (const entry of layer) {
      const stripped = entry.d.replace(/(?:\d+(?:\.\d*)?|\.\d+)[eE][+-]?\d+/g, '0');
      const letters = stripped.match(/[a-zA-Z]/g) ?? [];
      for (const cmd of letters) {
        if (!SUPPORTED_SVG_COMMANDS.has(cmd)) {
          fail(
            `Unsupported SVG path command "${cmd}" in avatar "${character.id}" path: ${entry.d}`
          );
        }
      }
    }
  }
}

async function loadSubagentAvatarRoster() {
  try {
    const mod = await import(pathToFileURL(DESKTOP_AVATAR_TS).href);
    return mod.SUBAGENT_AVATAR_ROSTER;
  } catch (err) {
    if (err?.code !== 'ERR_UNKNOWN_FILE_EXTENSION' && err?.code !== 'ERR_MODULE_NOT_FOUND') {
      throw err;
    }
  }

  // Fallback 1: Node 22.6..22.17 requires `--experimental-strip-types` for direct `.ts` ESM imports.
  const stripRes = spawnSync(
    process.execPath,
    [
      '--experimental-strip-types',
      '--no-warnings',
      '--input-type=module',
      '-e',
      "import { pathToFileURL } from 'node:url'; const m = await import(pathToFileURL(process.argv[1]).href); process.stdout.write(JSON.stringify(m.SUBAGENT_AVATAR_ROSTER));",
      DESKTOP_AVATAR_TS,
    ],
    { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 }
  );
  if (stripRes.status === 0 && stripRes.stdout) {
    return JSON.parse(stripRes.stdout);
  }

  // Fallback 2: Transpile using apps/desktop's local `esbuild` or `typescript` on older Node versions.
  const desktopPkg = join(ROOT, 'apps/desktop/package.json');
  if (existsSync(desktopPkg)) {
    const desktopRequire = createRequire(desktopPkg);
    const source = readFileSync(DESKTOP_AVATAR_TS, 'utf8');
    let jsCode = null;
    try {
      const esbuild = desktopRequire('esbuild');
      jsCode = esbuild.transformSync(source, { loader: 'ts', format: 'esm' }).code;
    } catch {
      try {
        const ts = desktopRequire('typescript');
        jsCode = ts.transpileModule(source, {
          compilerOptions: {
            module: ts.ModuleKind.ESNext,
            target: ts.ScriptTarget.ES2022,
          },
        }).outputText;
      } catch {
        jsCode = null;
      }
    }
    if (jsCode) {
      const dataUrl = `data:text/javascript;base64,${Buffer.from(jsCode, 'utf8').toString('base64')}`;
      const mod = await import(dataUrl);
      return mod.SUBAGENT_AVATAR_ROSTER;
    }
  }

  fail(
    `Unable to load ${DESKTOP_AVATAR_TS} on Node ${process.versions.node}. ` +
      'Use Node >= 22.6 (supports --experimental-strip-types) or install apps/desktop dependencies.'
  );
}

function buildAndroidAvatarXml(character) {
  const lines = [
    '<!-- Generated by scripts/gen-mobile-avatars.mjs. Do not edit manually. -->',
    '<vector xmlns:android="http://schemas.android.com/apk/res/android"',
    '    android:width="64dp"',
    '    android:height="64dp"',
    '    android:viewportWidth="64"',
    '    android:viewportHeight="64">',
  ];
  for (const layer of [character.back, character.head, character.face, character.eyes]) {
    for (const entry of layer) {
      const argb = cssHexToAndroidArgb(entry.fill);
      lines.push('    <path');
      lines.push(`        android:fillColor="${argb}"`);
      lines.push(`        android:pathData="${entry.d}" />`);
    }
  }
  lines.push('</vector>');
  return `${lines.join('\n')}\n`;
}

function buildAndroidKotlin(roster) {
  const lines = [
    '// Generated by scripts/gen-mobile-avatars.mjs from apps/desktop/src/lib/subagent-avatar.ts.',
    '// Do not edit manually; run `node scripts/gen-mobile-avatars.mjs` to update.',
    'package dev.orbit.android.ui.theme',
    '',
    'import androidx.annotation.DrawableRes',
    'import androidx.compose.foundation.Image',
    'import androidx.compose.foundation.background',
    'import androidx.compose.foundation.border',
    'import androidx.compose.foundation.layout.Box',
    'import androidx.compose.foundation.layout.fillMaxSize',
    'import androidx.compose.foundation.layout.padding',
    'import androidx.compose.foundation.layout.size',
    'import androidx.compose.foundation.shape.CircleShape',
    'import androidx.compose.runtime.Composable',
    'import androidx.compose.runtime.Immutable',
    'import androidx.compose.ui.Alignment',
    'import androidx.compose.ui.Modifier',
    'import androidx.compose.ui.draw.clip',
    'import androidx.compose.ui.graphics.Color',
    'import androidx.compose.ui.res.painterResource',
    'import androidx.compose.ui.unit.Dp',
    'import androidx.compose.ui.unit.dp',
    'import dev.orbit.android.R',
    '',
    '@Immutable',
    'data class OrbitSubagentAvatarAsset(',
    '    val id: String,',
    '    val name: String,',
    '    @DrawableRes val drawableRes: Int,',
    '    val lightBg: Color,',
    '    val darkBg: Color,',
    ')',
    '',
    'val OrbitSubagentAvatarRoster: List<OrbitSubagentAvatarAsset> = listOf(',
  ];
  for (const ch of roster) {
    const slug = toSlug(ch.id);
    const escapedName = ch.name.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
    lines.push(
      `    OrbitSubagentAvatarAsset("${ch.id}", "${escapedName}", R.drawable.orbit_avatar_${slug}, ${cssHexToKotlinColor(ch.lightBg)}, ${cssHexToKotlinColor(ch.darkBg)}),`
    );
  }
  lines.push(')');
  lines.push('');
  lines.push('private fun fnv1aHash32(seed: String): UInt {');
  lines.push('    var hash = 0x811c9dc5u');
  lines.push('    for (ch in seed) {');
  lines.push('        hash = hash xor ch.code.toUInt()');
  lines.push('        hash *= 0x01000193u');
  lines.push('    }');
  lines.push('    return hash');
  lines.push('}');
  lines.push('');
  lines.push('fun orbitSubagentAvatarForSlug(slug: String?): OrbitSubagentAvatarAsset? {');
  lines.push('    val clean = slug?.trim()?.takeIf { it.isNotEmpty() } ?: return null');
  lines.push('    return OrbitSubagentAvatarRoster.firstOrNull { it.id == clean }');
  lines.push('}');
  lines.push('');
  lines.push('fun orbitSubagentAvatarForSeed(seed: String): OrbitSubagentAvatarAsset {');
  lines.push('    val normalized = seed.trim().ifEmpty { "subagent" }');
  lines.push('    val idx = (fnv1aHash32(normalized) % OrbitSubagentAvatarRoster.size.toUInt()).toInt()');
  lines.push('    return OrbitSubagentAvatarRoster[idx]');
  lines.push('}');
  lines.push('');
  lines.push('/**');
  lines.push(' * Deterministic collision-avoiding assignment for sibling agent lists (matches Desktop & HarmonyOS).');
  lines.push(' */');
  lines.push('fun assignOrbitSubagentAvatars(seeds: List<String>): Map<String, OrbitSubagentAvatarAsset> {');
  lines.push('    val count = OrbitSubagentAvatarRoster.size');
  lines.push('    val countUInt = count.toUInt()');
  lines.push('    val canonical = seeds');
  lines.push('        .distinct()');
  lines.push('        .sortedWith(compareBy<String> { it.trim().ifEmpty { "subagent" } }.thenBy { it })');
  lines.push('    val used = HashSet<Int>(canonical.size)');
  lines.push('    val result = LinkedHashMap<String, OrbitSubagentAvatarAsset>(canonical.size)');
  lines.push('    for (seed in canonical) {');
  lines.push('        val normalized = seed.trim().ifEmpty { "subagent" }');
  lines.push('        var chosen = (fnv1aHash32(normalized) % countUInt).toInt()');
  lines.push('        if (used.size < count) {');
  lines.push('            while (!used.add(chosen)) {');
  lines.push('                chosen = (chosen + 1) % count');
  lines.push('            }');
  lines.push('        }');
  lines.push('        result[seed] = OrbitSubagentAvatarRoster[chosen]');
  lines.push('    }');
  lines.push('    return result');
  lines.push('}');
  lines.push('');
  lines.push('@Composable');
  lines.push('fun OrbitSubagentAvatar(');
  lines.push('    seed: String,');
  lines.push('    size: Dp = 24.dp,');
  lines.push('    modifier: Modifier = Modifier,');
  lines.push('    assetOverride: OrbitSubagentAvatarAsset? = null,');
  lines.push('    statusDotColor: Color? = null,');
  lines.push(') {');
  lines.push('    val colors = OrbitTheme.colors');
  lines.push('    val asset = assetOverride ?: orbitSubagentAvatarForSeed(seed)');
  lines.push('    val bg = if (colors.isDark) asset.darkBg else asset.lightBg');
  lines.push('    Box(modifier = modifier.size(size), contentAlignment = Alignment.Center) {');
  lines.push('        Box(');
  lines.push('            modifier = Modifier');
  lines.push('                .fillMaxSize()');
  lines.push('                .clip(CircleShape)');
  lines.push('                .background(bg)');
  lines.push('                .border(0.75.dp, colors.hairline, CircleShape),');
  lines.push('            contentAlignment = Alignment.Center,');
  lines.push('        ) {');
  lines.push('            Image(');
  lines.push('                painter = painterResource(id = asset.drawableRes),');
  lines.push('                contentDescription = asset.name,');
  lines.push('                modifier = Modifier.fillMaxSize().padding(1.dp),');
  lines.push('            )');
  lines.push('        }');
  lines.push('        if (statusDotColor != null) {');
  lines.push('            Box(');
  lines.push('                modifier = Modifier');
  lines.push('                    .align(Alignment.BottomEnd)');
  lines.push('                    .size((size * 0.34f).coerceAtLeast(7.dp))');
  lines.push('                    .clip(CircleShape)');
  lines.push('                    .background(statusDotColor)');
  lines.push('                    .border(1.25.dp, colors.canvas, CircleShape),');
  lines.push('            )');
  lines.push('        }');
  lines.push('    }');
  lines.push('}');
  lines.push('');
  return lines.join('\n');
}

function buildIosSwift(roster) {
  const lines = [
    '// Generated by scripts/gen-mobile-avatars.mjs from apps/desktop/src/lib/subagent-avatar.ts.',
    '// Do not edit manually; run `node scripts/gen-mobile-avatars.mjs` to update.',
    'import SwiftUI',
    '',
    'public struct OrbitAvatarLayerPath: Sendable, Hashable {',
    '    public let pathData: String',
    '    public let fillHex: String',
    '    public let opacity: Double',
    '}',
    '',
    'public struct OrbitSubagentAvatarAsset: Identifiable, Sendable, Hashable {',
    '    public let id: String',
    '    public let name: String',
    '    public let lightBgHex: String',
    '    public let darkBgHex: String',
    '    public let layers: [OrbitAvatarLayerPath]',
    '}',
    '',
    'public enum OrbitSubagentAvatarRoster {',
    '    public static let all: [OrbitSubagentAvatarAsset] = [',
  ];

  for (const ch of roster) {
    const escapedName = ch.name.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
    lines.push('        OrbitSubagentAvatarAsset(');
    lines.push(`            id: "${ch.id}",`);
    lines.push(`            name: "${escapedName}",`);
    lines.push(`            lightBgHex: "${ch.lightBg.toUpperCase()}",`);
    lines.push(`            darkBgHex: "${ch.darkBg.toUpperCase()}",`);
    lines.push('            layers: [');
    for (const layer of [ch.back, ch.head, ch.face, ch.eyes]) {
      for (const entry of layer) {
        const c = cssHexToSwiftColor(entry.fill);
        lines.push(
          `                OrbitAvatarLayerPath(pathData: "${entry.d}", fillHex: "${c.hex}", opacity: ${c.alpha}),`
        );
      }
    }
    lines.push('            ]');
    lines.push('        ),');
  }

  lines.push('    ]');
  lines.push('');
  lines.push('    private static func fnv1aHash32(_ seed: String) -> UInt32 {');
  lines.push('        var hash: UInt32 = 0x811c9dc5');
  lines.push('        for unit in seed.utf16 {');
  lines.push('            hash ^= UInt32(unit)');
  lines.push('            hash = hash &* 0x01000193');
  lines.push('        }');
  lines.push('        return hash');
  lines.push('    }');
  lines.push('');
  lines.push('    public static func asset(forSlug slug: String?) -> OrbitSubagentAvatarAsset? {');
  lines.push('        guard let clean = slug?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {');
  lines.push('            return nil');
  lines.push('        }');
  lines.push('        return all.first { $0.id == clean }');
  lines.push('    }');
  lines.push('');
  lines.push('    public static func asset(forSeed seed: String) -> OrbitSubagentAvatarAsset {');
  lines.push('        let trimmed = seed.trimmingCharacters(in: .whitespacesAndNewlines)');
  lines.push('        let normalized = trimmed.isEmpty ? "subagent" : trimmed');
  lines.push('        let index = Int(fnv1aHash32(normalized) % UInt32(all.count))');
  lines.push('        return all[index]');
  lines.push('    }');
  lines.push('');
  lines.push('    public static func assign(seeds: [String]) -> [String: OrbitSubagentAvatarAsset] {');
  lines.push('        let count = all.count');
  lines.push('        let countUInt = UInt32(count)');
  lines.push('        var seen = Set<String>()');
  lines.push('        var uniqueSeeds: [String] = []');
  lines.push('        uniqueSeeds.reserveCapacity(seeds.count)');
  lines.push('        for seed in seeds where seen.insert(seed).inserted {');
  lines.push('            uniqueSeeds.append(seed)');
  lines.push('        }');
  lines.push('        let canonical = uniqueSeeds.sorted { a, b in');
  lines.push('            let normA = a.trimmingCharacters(in: .whitespacesAndNewlines)');
  lines.push('            let normB = b.trimmingCharacters(in: .whitespacesAndNewlines)');
  lines.push('            let keyA = normA.isEmpty ? "subagent" : normA');
  lines.push('            let keyB = normB.isEmpty ? "subagent" : normB');
  lines.push('            if keyA != keyB { return keyA < keyB }');
  lines.push('            return a < b');
  lines.push('        }');
  lines.push('        var used = Set<Int>()');
  lines.push('        var out: [String: OrbitSubagentAvatarAsset] = [:]');
  lines.push('        out.reserveCapacity(canonical.count)');
  lines.push('        for seed in canonical {');
  lines.push('            let trimmed = seed.trimmingCharacters(in: .whitespacesAndNewlines)');
  lines.push('            let normalized = trimmed.isEmpty ? "subagent" : trimmed');
  lines.push('            var chosen = Int(fnv1aHash32(normalized) % countUInt)');
  lines.push('            if used.count < count {');
  lines.push('                while !used.insert(chosen).inserted {');
  lines.push('                    chosen = (chosen + 1) % count');
  lines.push('                }');
  lines.push('            }');
  lines.push('            out[seed] = all[chosen]');
  lines.push('        }');
  lines.push('        return out');
  lines.push('    }');
  lines.push('}');
  lines.push('');
  lines.push('/// Lightweight SVG path parser for 64×64 Orbit subagent vector portraits (M/L/H/V/C/S/Q/T/Z + relative).');
  lines.push('enum OrbitSvgPathBuilder {');
  lines.push('    static func cgPath(from d: String) -> Path {');
  lines.push('        var path = Path()');
  lines.push('        let tokens = tokenize(d)');
  lines.push('        var i = 0');
  lines.push('        var cmd: Character = "M"');
  lines.push('        var cx: CGFloat = 0');
  lines.push('        var cy: CGFloat = 0');
  lines.push('        var sx: CGFloat = 0');
  lines.push('        var sy: CGFloat = 0');
  lines.push('        var lastCubicControl: CGPoint? = nil');
  lines.push('        var lastQuadControl: CGPoint? = nil');
  lines.push('');
  lines.push('        func nextNum() -> CGFloat? {');
  lines.push('            guard i < tokens.count, let v = Double(tokens[i]) else { return nil }');
  lines.push('            i += 1');
  lines.push('            return CGFloat(v)');
  lines.push('        }');
  lines.push('');
  lines.push('        parseLoop: while i < tokens.count {');
  lines.push('            let tok = tokens[i]');
  lines.push('            if tok.count == 1, let ch = tok.first, ch.isLetter {');
  lines.push('                cmd = ch');
  lines.push('                i += 1');
  lines.push('                if ch != "C" && ch != "c" && ch != "S" && ch != "s" {');
  lines.push('                    lastCubicControl = nil');
  lines.push('                }');
  lines.push('                if ch != "Q" && ch != "q" && ch != "T" && ch != "t" {');
  lines.push('                    lastQuadControl = nil');
  lines.push('                }');
  lines.push('                if cmd == "Z" || cmd == "z" {');
  lines.push('                    path.closeSubpath()');
  lines.push('                    cx = sx; cy = sy');
  lines.push('                }');
  lines.push('                continue');
  lines.push('            }');
  lines.push('            switch cmd {');
  lines.push('            case "M":');
  lines.push('                guard let x = nextNum(), let y = nextNum() else { break parseLoop }');
  lines.push('                path.move(to: CGPoint(x: x, y: y))');
  lines.push('                cx = x; cy = y; sx = x; sy = y');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('                cmd = "L"');
  lines.push('            case "m":');
  lines.push('                guard let dx = nextNum(), let dy = nextNum() else { break parseLoop }');
  lines.push('                cx += dx; cy += dy; sx = cx; sy = cy');
  lines.push('                path.move(to: CGPoint(x: cx, y: cy))');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('                cmd = "l"');
  lines.push('            case "L":');
  lines.push('                guard let x = nextNum(), let y = nextNum() else { break parseLoop }');
  lines.push('                path.addLine(to: CGPoint(x: x, y: y))');
  lines.push('                cx = x; cy = y');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('            case "l":');
  lines.push('                guard let dx = nextNum(), let dy = nextNum() else { break parseLoop }');
  lines.push('                cx += dx; cy += dy');
  lines.push('                path.addLine(to: CGPoint(x: cx, y: cy))');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('            case "H":');
  lines.push('                guard let x = nextNum() else { break parseLoop }');
  lines.push('                cx = x');
  lines.push('                path.addLine(to: CGPoint(x: cx, y: cy))');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('            case "h":');
  lines.push('                guard let dx = nextNum() else { break parseLoop }');
  lines.push('                cx += dx');
  lines.push('                path.addLine(to: CGPoint(x: cx, y: cy))');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('            case "V":');
  lines.push('                guard let y = nextNum() else { break parseLoop }');
  lines.push('                cy = y');
  lines.push('                path.addLine(to: CGPoint(x: cx, y: cy))');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('            case "v":');
  lines.push('                guard let dy = nextNum() else { break parseLoop }');
  lines.push('                cy += dy');
  lines.push('                path.addLine(to: CGPoint(x: cx, y: cy))');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('            case "C":');
  lines.push('                guard let x1 = nextNum(), let y1 = nextNum(),');
  lines.push('                      let x2 = nextNum(), let y2 = nextNum(),');
  lines.push('                      let x = nextNum(), let y = nextNum() else { break parseLoop }');
  lines.push('                let c1 = CGPoint(x: x1, y: y1)');
  lines.push('                let c2 = CGPoint(x: x2, y: y2)');
  lines.push('                let end = CGPoint(x: x, y: y)');
  lines.push('                path.addCurve(to: end, control1: c1, control2: c2)');
  lines.push('                cx = x; cy = y');
  lines.push('                lastCubicControl = c2; lastQuadControl = nil');
  lines.push('            case "c":');
  lines.push('                guard let dx1 = nextNum(), let dy1 = nextNum(),');
  lines.push('                      let dx2 = nextNum(), let dy2 = nextNum(),');
  lines.push('                      let dx = nextNum(), let dy = nextNum() else { break parseLoop }');
  lines.push('                let c1 = CGPoint(x: cx + dx1, y: cy + dy1)');
  lines.push('                let c2 = CGPoint(x: cx + dx2, y: cy + dy2)');
  lines.push('                cx += dx; cy += dy');
  lines.push('                path.addCurve(to: CGPoint(x: cx, y: cy), control1: c1, control2: c2)');
  lines.push('                lastCubicControl = c2; lastQuadControl = nil');
  lines.push('            case "S":');
  lines.push('                guard let x2 = nextNum(), let y2 = nextNum(),');
  lines.push('                      let x = nextNum(), let y = nextNum() else { break parseLoop }');
  lines.push('                let c1 = lastCubicControl.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)');
  lines.push('                let c2 = CGPoint(x: x2, y: y2)');
  lines.push('                let end = CGPoint(x: x, y: y)');
  lines.push('                path.addCurve(to: end, control1: c1, control2: c2)');
  lines.push('                cx = end.x; cy = end.y');
  lines.push('                lastCubicControl = c2; lastQuadControl = nil');
  lines.push('            case "s":');
  lines.push('                guard let dx2 = nextNum(), let dy2 = nextNum(),');
  lines.push('                      let dx = nextNum(), let dy = nextNum() else { break parseLoop }');
  lines.push('                let c1 = lastCubicControl.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)');
  lines.push('                let c2 = CGPoint(x: cx + dx2, y: cy + dy2)');
  lines.push('                let end = CGPoint(x: cx + dx, y: cy + dy)');
  lines.push('                path.addCurve(to: end, control1: c1, control2: c2)');
  lines.push('                cx = end.x; cy = end.y');
  lines.push('                lastCubicControl = c2; lastQuadControl = nil');
  lines.push('            case "Q":');
  lines.push('                guard let x1 = nextNum(), let y1 = nextNum(),');
  lines.push('                      let x = nextNum(), let y = nextNum() else { break parseLoop }');
  lines.push('                let c = CGPoint(x: x1, y: y1)');
  lines.push('                let end = CGPoint(x: x, y: y)');
  lines.push('                path.addQuadCurve(to: end, control: c)');
  lines.push('                cx = end.x; cy = end.y');
  lines.push('                lastQuadControl = c; lastCubicControl = nil');
  lines.push('            case "q":');
  lines.push('                guard let dx1 = nextNum(), let dy1 = nextNum(),');
  lines.push('                      let dx = nextNum(), let dy = nextNum() else { break parseLoop }');
  lines.push('                let c = CGPoint(x: cx + dx1, y: cy + dy1)');
  lines.push('                let end = CGPoint(x: cx + dx, y: cy + dy)');
  lines.push('                path.addQuadCurve(to: end, control: c)');
  lines.push('                cx = end.x; cy = end.y');
  lines.push('                lastQuadControl = c; lastCubicControl = nil');
  lines.push('            case "T":');
  lines.push('                guard let x = nextNum(), let y = nextNum() else { break parseLoop }');
  lines.push('                let c = lastQuadControl.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)');
  lines.push('                let end = CGPoint(x: x, y: y)');
  lines.push('                path.addQuadCurve(to: end, control: c)');
  lines.push('                cx = end.x; cy = end.y');
  lines.push('                lastQuadControl = c; lastCubicControl = nil');
  lines.push('            case "t":');
  lines.push('                guard let dx = nextNum(), let dy = nextNum() else { break parseLoop }');
  lines.push('                let c = lastQuadControl.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)');
  lines.push('                let end = CGPoint(x: cx + dx, y: cy + dy)');
  lines.push('                path.addQuadCurve(to: end, control: c)');
  lines.push('                cx = end.x; cy = end.y');
  lines.push('                lastQuadControl = c; lastCubicControl = nil');
  lines.push('            default:');
  lines.push('                lastCubicControl = nil; lastQuadControl = nil');
  lines.push('                i += 1');
  lines.push('            }');
  lines.push('        }');
  lines.push('        return path');
  lines.push('    }');
  lines.push('');
  lines.push('    private static func tokenize(_ d: String) -> [String] {');
  lines.push('        var out: [String] = []');
  lines.push('        var buf = ""');
  lines.push('        var hasDot = false');
  lines.push('        var hasDigit = false');
  lines.push('        var hasExp = false');
  lines.push('        var expJustStarted = false');
  lines.push('        func flush() {');
  lines.push('            if !buf.isEmpty {');
  lines.push('                out.append(buf)');
  lines.push('                buf.removeAll(keepingCapacity: true)');
  lines.push('                hasDot = false');
  lines.push('                hasDigit = false');
  lines.push('                hasExp = false');
  lines.push('                expJustStarted = false');
  lines.push('            }');
  lines.push('        }');
  lines.push('        for ch in d {');
  lines.push('            if (ch == "e" || ch == "E") && hasDigit && !hasExp {');
  lines.push('                buf.append(ch)');
  lines.push('                hasExp = true');
  lines.push('                expJustStarted = true');
  lines.push('            } else if ch.isLetter {');
  lines.push('                flush()');
  lines.push('                out.append(String(ch))');
  lines.push('            } else if ch == "," || ch.isWhitespace {');
  lines.push('                flush()');
  lines.push('            } else if ch == "-" || ch == "+" {');
  lines.push('                if expJustStarted {');
  lines.push('                    buf.append(ch)');
  lines.push('                    expJustStarted = false');
  lines.push('                } else {');
  lines.push('                    flush()');
  lines.push('                    buf.append(ch)');
  lines.push('                }');
  lines.push('            } else if ch == "." {');
  lines.push('                if hasDot || hasExp { flush() }');
  lines.push('                hasDot = true');
  lines.push('                buf.append(ch)');
  lines.push('            } else {');
  lines.push('                if ch.isASCII && ch.isNumber {');
  lines.push('                    hasDigit = true');
  lines.push('                    expJustStarted = false');
  lines.push('                }');
  lines.push('                buf.append(ch)');
  lines.push('            }');
  lines.push('        }');
  lines.push('        flush()');
  lines.push('        return out');
  lines.push('    }');
  lines.push('}');
  lines.push('');
  lines.push('public struct OrbitSubagentAvatarView: View {');
  lines.push('    public let seed: String');
  lines.push('    public var size: CGFloat = 24');
  lines.push('    public var assetOverride: OrbitSubagentAvatarAsset? = nil');
  lines.push('    public var statusDotColor: Color? = nil');
  lines.push('    @Environment(\\.orbitPalette) private var palette');
  lines.push('    @Environment(\\.displayScale) private var displayScale');
  lines.push('');
  lines.push('    public init(');
  lines.push('        seed: String,');
  lines.push('        size: CGFloat = 24,');
  lines.push('        assetOverride: OrbitSubagentAvatarAsset? = nil,');
  lines.push('        statusDotColor: Color? = nil');
  lines.push('    ) {');
  lines.push('        self.seed = seed');
  lines.push('        self.size = size');
  lines.push('        self.assetOverride = assetOverride');
  lines.push('        self.statusDotColor = statusDotColor');
  lines.push('    }');
  lines.push('');
  lines.push('    private var asset: OrbitSubagentAvatarAsset {');
  lines.push('        assetOverride ?? OrbitSubagentAvatarRoster.asset(forSeed: seed)');
  lines.push('    }');
  lines.push('');
  lines.push('    public var body: some View {');
  lines.push('        let current = asset');
  lines.push('        let safeScale = max(displayScale, 1.0)');
  lines.push('        ZStack(alignment: .bottomTrailing) {');
  lines.push('            if let cgImage = OrbitAvatarRasterizer.shared.cgImage(');
  lines.push('                for: current,');
  lines.push('                size: size,');
  lines.push('                displayScale: safeScale,');
  lines.push('                isDark: palette.isDark');
  lines.push('            ) {');
  lines.push('                Image(decorative: cgImage, scale: safeScale)');
  lines.push('                    .resizable()');
  lines.push('                    .frame(width: size, height: size)');
  lines.push('                    .overlay(Circle().stroke(palette.hairline, lineWidth: 0.75))');
  lines.push('            } else {');
  lines.push('                let bgHex = palette.isDark ? current.darkBgHex : current.lightBgHex');
  lines.push('                let cachedPaths = OrbitAvatarRasterizer.shared.cachedPaths(for: current)');
  lines.push('                Canvas { context, canvasSize in');
  lines.push('                    let scale = min(canvasSize.width, canvasSize.height) / 64.0');
  lines.push('                    context.scaleBy(x: scale, y: scale)');
  lines.push('                    for (layer, cgPath) in zip(current.layers, cachedPaths) {');
  lines.push('                        context.fill(Path(cgPath), with: .color(Color(hex: layer.fillHex).opacity(layer.opacity)))');
  lines.push('                    }');
  lines.push('                }');
  lines.push('                .frame(width: size, height: size)');
  lines.push('                .background(Color(hex: bgHex), in: Circle())');
  lines.push('                .clipShape(Circle())');
  lines.push('                .overlay(Circle().stroke(palette.hairline, lineWidth: 0.75))');
  lines.push('            }');
  lines.push('');
  lines.push('            if let dotColor = statusDotColor {');
  lines.push('                let dotSize = max(7, size * 0.34)');
  lines.push('                Circle()');
  lines.push('                    .fill(dotColor)');
  lines.push('                    .frame(width: dotSize, height: dotSize)');
  lines.push('                    .overlay(Circle().stroke(palette.canvas, lineWidth: 1.25))');
  lines.push('            }');
  lines.push('        }');
  lines.push('        .frame(width: size, height: size)');
  lines.push('        .accessibilityLabel(current.name)');
  lines.push('    }');
  lines.push('}');
  lines.push('');
  return lines.join('\n');
}

async function main() {
  const args = process.argv.slice(2);
  const checkMode = args.includes('--check');
  const unknown = args.filter((a) => a !== '--check');
  if (unknown.length > 0) {
    fail(`Unknown args: ${unknown.join(' ')}`);
  }

  const roster = await loadSubagentAvatarRoster();
  if (!Array.isArray(roster) || roster.length === 0) {
    fail(`SUBAGENT_AVATAR_ROSTER missing in ${DESKTOP_AVATAR_TS}`);
  }

  const expectedAndroidXmls = new Map();
  for (const ch of roster) {
    assertSupportedSvgCommands(ch);
    const slug = toSlug(ch.id);
    expectedAndroidXmls.set(`orbit_avatar_${slug}.xml`, buildAndroidAvatarXml(ch));
  }
  const expectedAndroidKt = buildAndroidKotlin(roster);
  const expectedIosSwift = buildIosSwift(roster);

  if (checkMode) {
    const diffs = [];
    const existingXmls = existsSync(ANDROID_DRAWABLE_DIR)
      ? readdirSync(ANDROID_DRAWABLE_DIR).filter((name) => AVATAR_XML_RE.test(name)).sort()
      : [];
    for (const existing of existingXmls) {
      if (!expectedAndroidXmls.has(existing)) {
        diffs.push(`Stale Android avatar XML: ${join(ANDROID_DRAWABLE_DIR, existing)}`);
      }
    }
    for (const [xmlName, expected] of expectedAndroidXmls.entries()) {
      const fullPath = join(ANDROID_DRAWABLE_DIR, xmlName);
      if (!existsSync(fullPath)) {
        diffs.push(`Missing Android avatar XML: ${fullPath}`);
      } else if (readFileSync(fullPath, 'utf8') !== expected) {
        diffs.push(`Out-of-sync Android avatar XML: ${fullPath}`);
      }
    }
    if (!existsSync(ANDROID_KT_PATH) || readFileSync(ANDROID_KT_PATH, 'utf8') !== expectedAndroidKt) {
      diffs.push(`Out-of-sync Android avatar Kotlin: ${ANDROID_KT_PATH}`);
    }
    if (!existsSync(IOS_SWIFT_PATH) || readFileSync(IOS_SWIFT_PATH, 'utf8') !== expectedIosSwift) {
      diffs.push(`Out-of-sync iOS avatar Swift: ${IOS_SWIFT_PATH}`);
    }
    if (diffs.length > 0) {
      console.error('gen-mobile-avatars --check failed:');
      for (const d of diffs) console.error(`  - ${d}`);
      process.exit(1);
    }
    console.log(`gen-mobile-avatars: OK (${roster.length} avatars for iOS + Android).`);
    return;
  }

  mkdirSync(ANDROID_DRAWABLE_DIR, { recursive: true });
  for (const existing of readdirSync(ANDROID_DRAWABLE_DIR)) {
    if (AVATAR_XML_RE.test(existing) && !expectedAndroidXmls.has(existing)) {
      unlinkSync(join(ANDROID_DRAWABLE_DIR, existing));
    }
  }
  for (const [xmlName, content] of expectedAndroidXmls.entries()) {
    writeFileSync(join(ANDROID_DRAWABLE_DIR, xmlName), content, 'utf8');
  }
  writeFileSync(ANDROID_KT_PATH, expectedAndroidKt, 'utf8');
  writeFileSync(IOS_SWIFT_PATH, expectedIosSwift, 'utf8');
  console.log(`gen-mobile-avatars: generated ${roster.length} avatars for iOS + Android.`);
}

main();
