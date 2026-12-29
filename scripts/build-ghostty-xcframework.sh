#!/usr/bin/env bash
set -euo pipefail

# Build upstream `GhosttyKit.xcframework` (`libghostty`) for Orbit's native macOS client (`apps/macos`)
# and run the mandatory duplicate-symbol audit against `OrbitCoreFFI.xcframework` (RFC §5.3).
#
# Prerequisites on Apple Silicon macOS build host:
#   1. Xcode Metal Toolchain: `xcodebuild -downloadComponent MetalToolchain`
#   2. Zig 0.17.0 (`brew install zig` or official tarball)
#
# Usage:
#   bash scripts/build-ghostty-xcframework.sh [--ghostty-dir <path>] [--out-xcframework <path>]

GHOSTTY_REPO="https://github.com/ghostty-org/ghostty.git"
GHOSTTY_PIN_REF="v1.4.0"
GHOSTTY_PIN_SHA="ce787fc18a7782e81585beb63f0d905ccaf69284"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GHOSTTY_DIR="${ORBIT_GHOSTTY_SRC:-/tmp/orbit-ghostty-src}"
OUT_XCFRAMEWORK="$REPO_ROOT/apps/apple/Frameworks/GhosttyKit.xcframework"
ORBIT_CORE_XCFRAMEWORK="$REPO_ROOT/apps/apple/Frameworks/OrbitCoreFFI.xcframework"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --ghostty-dir)
      GHOSTTY_DIR="${2:?--ghostty-dir requires a path}"
      shift 2
      ;;
    --out-xcframework)
      OUT_XCFRAMEWORK="${2:?--out-xcframework requires a path}"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
  echo "[build-ghostty-xcframework] ERROR: requires Apple Silicon macOS (Darwin arm64)." >&2
  exit 1
fi

if ! command -v zig >/dev/null 2>&1; then
  echo "[build-ghostty-xcframework] ERROR: Zig 0.17.0+ not found. Install Zig 0.17.0 first." >&2
  exit 1
fi

if ! xcrun metal --version >/dev/null 2>&1; then
  echo "[build-ghostty-xcframework] ERROR: Xcode Metal Toolchain not installed." >&2
  echo "Run: xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

ZIG_VER="$(zig version)"
echo "[build-ghostty-xcframework] Zig version: $ZIG_VER"
ZIG_MAJ="$(printf '%s' "$ZIG_VER" | cut -d. -f1)"
ZIG_MIN="$(printf '%s' "$ZIG_VER" | cut -d. -f2)"
if [ "${ZIG_MAJ:-0}" -lt 0 ] || { [ "${ZIG_MAJ:-0}" -eq 0 ] && [ "${ZIG_MIN:-0}" -lt 17 ]; }; then
  echo "[build-ghostty-xcframework] ERROR: Zig >= 0.17.0 required (found $ZIG_VER)." >&2
  exit 1
fi
echo "[build-ghostty-xcframework] Preparing pinned Ghostty $GHOSTTY_PIN_REF ($GHOSTTY_PIN_SHA) in $GHOSTTY_DIR"

if [ ! -d "$GHOSTTY_DIR/.git" ]; then
  git clone --depth 1 --branch "$GHOSTTY_PIN_REF" "$GHOSTTY_REPO" "$GHOSTTY_DIR"
else
  git -C "$GHOSTTY_DIR" fetch --depth 1 origin tag "$GHOSTTY_PIN_REF"
  git -C "$GHOSTTY_DIR" checkout --force "$GHOSTTY_PIN_SHA"
fi

ACTUAL_SHA="$(git -C "$GHOSTTY_DIR" rev-parse HEAD)"
if [ "$ACTUAL_SHA" != "$GHOSTTY_PIN_SHA" ]; then
  echo "[build-ghostty-xcframework] ERROR: pinned SHA mismatch ($ACTUAL_SHA != $GHOSTTY_PIN_SHA)" >&2
  exit 1
fi

echo "[build-ghostty-xcframework] Building GhosttyKit.xcframework (-Doptimize=ReleaseFast)..."
(
  cd "$GHOSTTY_DIR"
  zig build \
    -Demit-xcframework=true \
    -Dxcframework-target=native \
    -Demit-macos-app=false \
    -Doptimize=ReleaseFast
)

BUILT_XCFW="$GHOSTTY_DIR/macos/GhosttyKit.xcframework"
if [ ! -d "$BUILT_XCFW" ]; then
  echo "[build-ghostty-xcframework] ERROR: expected $BUILT_XCFW not found after build" >&2
  exit 1
fi

rm -rf "$OUT_XCFRAMEWORK"
mkdir -p "$(dirname "$OUT_XCFRAMEWORK")"
cp -R "$BUILT_XCFW" "$OUT_XCFRAMEWORK"
echo "[build-ghostty-xcframework] Installed: $OUT_XCFRAMEWORK"

# Mandatory RFC §5.3 duplicate-symbol audit against OrbitCoreFFI.xcframework (zlib / zstd / C runtime).
GHOSTTY_LIB="$(find "$OUT_XCFRAMEWORK" -path '*macos*' -name '*.a' | head -n 1 || true)"
ORBIT_LIB="$(find "$ORBIT_CORE_XCFRAMEWORK" -path '*macos*' -name '*.a' | head -n 1 || true)"

if [ -z "$GHOSTTY_LIB" ] || [ ! -f "$GHOSTTY_LIB" ]; then
  echo "[build-ghostty-xcframework] ERROR: missing macOS static archive inside $OUT_XCFRAMEWORK" >&2
  exit 1
fi
if [ -z "$ORBIT_LIB" ] || [ ! -f "$ORBIT_LIB" ]; then
  echo "[build-ghostty-xcframework] ERROR: missing macOS static archive inside $ORBIT_CORE_XCFRAMEWORK (build Orbit XCFramework first)" >&2
  exit 1
fi

echo "[build-ghostty-xcframework] Running defined external symbol-collision audit against Orbit engine..."
TMP_G="$(mktemp)"
TMP_O="$(mktemp)"
trap 'rm -f "$TMP_G" "$TMP_O"' EXIT
extract_strong_defined_globals() {
  nm -gUm "$1" 2>/dev/null \
    | grep -v 'weak external' \
    | awk '{print $NF}' \
    | grep -Ev '^___(u?(div|mod|mul)|extend|trunc|fix|float)' \
    | sort -u
}
extract_strong_defined_globals "$GHOSTTY_LIB" > "$TMP_G"
extract_strong_defined_globals "$ORBIT_LIB" > "$TMP_O"
COLLISIONS="$(comm -12 "$TMP_G" "$TMP_O" || true)"
if [ -n "$COLLISIONS" ]; then
  echo "[build-ghostty-xcframework] ERROR: detected colliding strong global C symbols between GhosttyKit and Orbit engine:" >&2
  printf '%s\n' "$COLLISIONS" | head -n 40 >&2
  exit 1
else
  echo "[build-ghostty-xcframework] PASS: zero strong global symbol collisions between GhosttyKit and Orbit engine."
fi
