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

XCFRAMEWORK_ARGS=()
for target in "${TARGETS[@]}"; do
  XCFRAMEWORK_ARGS+=(
    -library "$TARGET_BASE/$target/$PROFILE_DIR/liborbit_ffi_uniffi.a"
  )
done

rm -rf "$OUT_XCFRAMEWORK"
mkdir -p "$(dirname "$OUT_XCFRAMEWORK")"
xcodebuild -create-xcframework \
  "${XCFRAMEWORK_ARGS[@]}" \
  -output "$OUT_XCFRAMEWORK"

echo "Built $OUT_XCFRAMEWORK (platform=$PLATFORM, ios=$IOS_DEPLOYMENT_TARGET+, macos=$MACOS_DEPLOYMENT_TARGET+, profile=$CARGO_PROFILE, features=desktop-ffi)"
