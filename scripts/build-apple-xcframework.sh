#!/usr/bin/env bash
set -euo pipefail

# Build unified multi-platform headerless `OrbitCoreFFI.xcframework` with `--features desktop-ffi`
# covering macOS 14.0+ (arm64), iOS 17.0+ Device (arm64), and iOS 17.0+ Simulator (arm64),
# plus refresh matching Swift UniFFI bindings and C headers inside `OrbitAppleKit`.
#
# Headerless XCFramework design:
# C headers + `module.modulemap` live once in `OrbitAppleKit/Sources/orbit_ffi_uniffiFFI/include/`
# so fresh clones run `swift test` without Rust compilation and Xcode never hits duplicate
# `module orbit_ffi_uniffiFFI` redefinitions.
#
# Usage:
#   scripts/build-apple-xcframework.sh [--platform all|macos|ios|ios-sim|ios-both] [--profile release|ci-sim|dev] [--skip-rust] [--skip-bindgen] [--out-xcframework <path>] [--out-swift-dir <dir>] [--out-c-dir <dir>]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PLATFORM="all"
CARGO_PROFILE="release"
SKIP_RUST=0
SKIP_BINDGEN=0
OUT_XCFRAMEWORK="$REPO_ROOT/apps/apple/Frameworks/OrbitCoreFFI.xcframework"
OUT_SWIFT_DIR="$REPO_ROOT/apps/apple/Packages/OrbitAppleKit/Sources/OrbitCoreFFI"
OUT_C_DIR="$REPO_ROOT/apps/apple/Packages/OrbitAppleKit/Sources/orbit_ffi_uniffiFFI/include"
OUT_ENGINE_C_DIR="$REPO_ROOT/apps/apple/Packages/OrbitAppleKit/Sources/OrbitEngineCFFI/include"
GHOSTTY_XCFRAMEWORK="$REPO_ROOT/apps/apple/Frameworks/GhosttyKit.xcframework"
IOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
MACOS_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --platform)
      PLATFORM="${2:?--platform requires all|macos|ios|ios-sim|ios-both}"
      shift 2
      ;;
    --profile)
      CARGO_PROFILE="${2:?--profile requires release|ci-sim|dev}"
      shift 2
      ;;
    --skip-rust)
      SKIP_RUST=1
      shift
      ;;
    --skip-bindgen)
      SKIP_BINDGEN=1
      shift
      ;;
    --out-xcframework)
      OUT_XCFRAMEWORK="${2:?--out-xcframework requires a path}"
      shift 2
      ;;
    --out-swift-dir)
      OUT_SWIFT_DIR="${2:?--out-swift-dir requires a path}"
      shift 2
      ;;
    --out-c-dir)
      OUT_C_DIR="${2:?--out-c-dir requires a path}"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--platform all|macos|ios|ios-sim|ios-both] [--profile release|ci-sim|dev] [--skip-rust] [--skip-bindgen] [--out-xcframework <path>] [--out-swift-dir <dir>] [--out-c-dir <dir>]" >&2
      exit 2
      ;;
  esac
done

case "$PLATFORM" in
  all|macos|ios|ios-sim|ios-both) ;;
  *)
    echo "Invalid --platform: $PLATFORM (expected all|macos|ios|ios-sim|ios-both)" >&2
    exit 2
    ;;
esac

if [ "$CARGO_PROFILE" = "release" ]; then
  PROFILE_FLAGS=(--release)
  PROFILE_DIR="release"
elif [ "$CARGO_PROFILE" = "dev" ]; then
  PROFILE_FLAGS=()
  PROFILE_DIR="debug"
else
  PROFILE_FLAGS=(--profile "$CARGO_PROFILE")
  PROFILE_DIR="$CARGO_PROFILE"
fi

export IPHONEOS_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET"
export MACOSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET"

TARGETS=()
case "$PLATFORM" in
  all)
    TARGETS=(aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim)
    ;;
  macos)
    TARGETS=(aarch64-apple-darwin)
    ;;
  ios)
    TARGETS=(aarch64-apple-ios)
    ;;
  ios-sim)
    TARGETS=(aarch64-apple-ios-sim)
    ;;
  ios-both)
    TARGETS=(aarch64-apple-ios aarch64-apple-ios-sim)
    ;;
esac

cd "$REPO_ROOT"
TARGET_BASE="${CARGO_TARGET_DIR:-$REPO_ROOT/target}"
BINDGEN_LIB=""

if [ "$SKIP_RUST" -eq 0 ]; then
  rustup target add "${TARGETS[@]}"
  for target in "${TARGETS[@]}"; do
    cargo build "${PROFILE_FLAGS[@]}" -p orbit-ffi-uniffi --features desktop-ffi --target "$target"
    lib_path="$TARGET_BASE/$target/$PROFILE_DIR/liborbit_ffi_uniffi.a"
    if [ -z "$BINDGEN_LIB" ]; then
      BINDGEN_LIB="$lib_path"
    fi
  done
else
  for target in "${TARGETS[@]}"; do
    lib_path="$TARGET_BASE/$target/$PROFILE_DIR/liborbit_ffi_uniffi.a"
    if [ ! -f "$lib_path" ]; then
      echo "error: --skip-rust specified but missing static library: $lib_path" >&2
      exit 1
    fi
    if [ -z "$BINDGEN_LIB" ]; then
      BINDGEN_LIB="$lib_path"
    fi
  done
fi

if [ "$SKIP_BINDGEN" -eq 0 ]; then
  BINDGEN_TMP="$(mktemp -d)"
  trap 'rm -rf "$BINDGEN_TMP"' EXIT
  cargo run -p orbit-uniffi-bindgen --bin uniffi-bindgen -- generate \
    --library "$BINDGEN_LIB" \
    --language swift \
    --out-dir "$BINDGEN_TMP"

  mkdir -p "$OUT_SWIFT_DIR" "$OUT_C_DIR"
  cp "$BINDGEN_TMP/orbit_ffi_uniffi.swift" "$OUT_SWIFT_DIR/orbit_ffi_uniffi.swift"
  cp "$BINDGEN_TMP/orbit_ffi_uniffiFFI.h" "$OUT_C_DIR/orbit_ffi_uniffiFFI.h"
  cp "$BINDGEN_TMP/orbit_ffi_uniffiFFI.modulemap" "$OUT_C_DIR/module.modulemap"
else
  for checked_in in \
    "$OUT_SWIFT_DIR/orbit_ffi_uniffi.swift" \
    "$OUT_C_DIR/orbit_ffi_uniffiFFI.h" \
    "$OUT_C_DIR/module.modulemap"; do
    if [ ! -f "$checked_in" ]; then
      echo "error: --skip-bindgen specified but missing checked-in binding: $checked_in" >&2
      exit 1
    fi
  done
  echo "Skipping uniffi-bindgen (--skip-bindgen); reusing checked-in Swift/C bindings."
fi

# Keep Direct C-ABI header synchronized in OrbitAppleKit/Sources/OrbitEngineCFFI/include/.
mkdir -p "$OUT_ENGINE_C_DIR"
cp "$REPO_ROOT/crates/orbit-ffi-c/include/orbit_engine.h" "$OUT_ENGINE_C_DIR/orbit_engine.h"

XCFRAMEWORK_ARGS=()
EXPORT_LIST_TMP="$(mktemp)"
cat > "$EXPORT_LIST_TMP" <<'EOF'
_orbit_*
_uniffi_orbit_ffi_uniffi_*
_ffi_orbit_ffi_uniffi_*
EOF
for target in "${TARGETS[@]}"; do
  lib_path="$TARGET_BASE/$target/$PROFILE_DIR/liborbit_ffi_uniffi.a"
  # Localize internal third-party C symbols (`_sqlite3_*`, `_ZSTD_*`, etc.) inside the static
  # archive on Darwin so linking alongside `GhosttyKit.xcframework` or system dylibs never collides.
  if command -v xcrun >/dev/null 2>&1 && xcrun --find nmedit >/dev/null 2>&1; then
    xcrun nmedit -s "$EXPORT_LIST_TMP" "$lib_path" 2>/dev/null || true
  fi
  # Verify Direct C-ABI entrypoints from `orbit-ffi-c` are linked into the unified static archive.
  if command -v nm >/dev/null 2>&1; then
    for req_sym in _orbit_abi_version _orbit_channel_drain_pages _orbit_channel_push_raw_record _orbit_syntax_compile_svg_ovdl _orbit_syntax_compile_math_ovdl; do
      if ! nm -gU "$lib_path" 2>/dev/null | grep -q "$req_sym"; then
        rm -f "$EXPORT_LIST_TMP"
        echo "error: Direct C-ABI symbol $req_sym missing from $lib_path" >&2
        exit 1
      fi
    done
  fi
  XCFRAMEWORK_ARGS+=(
    -library "$lib_path"
  )
done
rm -f "$EXPORT_LIST_TMP"

rm -rf "$OUT_XCFRAMEWORK"
mkdir -p "$(dirname "$OUT_XCFRAMEWORK")"
xcodebuild -create-xcframework \
  "${XCFRAMEWORK_ARGS[@]}" \
  -output "$OUT_XCFRAMEWORK"

# RFC §4.1 / §5.3: Run automatic strong global symbol-collision audit when GhosttyKit.xcframework is present.
if [ -d "$GHOSTTY_XCFRAMEWORK" ] && command -v nm >/dev/null 2>&1; then
  GHOSTTY_LIB="$(find "$GHOSTTY_XCFRAMEWORK" -path '*macos*' -name '*.a' | head -n 1 || true)"
  ORBIT_MAC_LIB="$(find "$OUT_XCFRAMEWORK" -path '*macos*' -name '*.a' | head -n 1 || true)"
  if [ -n "$GHOSTTY_LIB" ] && [ -f "$GHOSTTY_LIB" ] && [ -n "$ORBIT_MAC_LIB" ] && [ -f "$ORBIT_MAC_LIB" ]; then
    TMP_G="$(mktemp)"
    TMP_O="$(mktemp)"
    extract_strong_defined_globals() {
      nm -gUm "$1" 2>/dev/null \
        | grep -v 'weak external' \
        | awk '{print $NF}' \
        | grep -Ev '^___(u?(div|mod|mul)|extend|trunc|fix|float)' \
        | sort -u
    }
    extract_strong_defined_globals "$GHOSTTY_LIB" > "$TMP_G"
    extract_strong_defined_globals "$ORBIT_MAC_LIB" > "$TMP_O"
    COLLISIONS="$(comm -12 "$TMP_G" "$TMP_O" || true)"
    rm -f "$TMP_G" "$TMP_O"
    if [ -n "$COLLISIONS" ]; then
      echo "error: colliding strong global C symbols between GhosttyKit and OrbitCoreFFI:" >&2
      printf '%s\n' "$COLLISIONS" | head -n 40 >&2
      exit 1
    fi
    echo "Verified zero strong global symbol collisions between OrbitCoreFFI.xcframework and GhosttyKit.xcframework."
  fi
fi

echo "Built $OUT_XCFRAMEWORK (platform=$PLATFORM, ios=$IOS_DEPLOYMENT_TARGET+, macos=$MACOS_DEPLOYMENT_TARGET+, profile=$CARGO_PROFILE, features=desktop-ffi)"
