#!/usr/bin/env bash
set -euo pipefail

# Build unified multi-platform `OrbitCoreFFI.xcframework` with `--features desktop-ffi`
# covering macOS 14.0+ (arm64), iOS 17.0+ Device (arm64), and iOS Simulator (arm64),
# plus regenerate matching Swift UniFFI bindings (identical ABI across all Apple slices).
#
# Usage:
#   scripts/build-apple-xcframework.sh [--platform all|macos|ios|ios-sim] [--profile release|ci-sim|dev] [--out-xcframework <path>] [--out-swift-dir <dir>]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PLATFORM="all"
CARGO_PROFILE="release"
# Keep unified Phase 0 output aligned with `apps/ios/project.yml` (16.4 + apps/ios/Frameworks)
# until Phase 1 migrates both targets to `apps/apple/Frameworks` and iOS 17.0.
OUT_XCFRAMEWORK="$REPO_ROOT/apps/ios/Frameworks/OrbitCoreFFI.xcframework"
OUT_SWIFT_DIR="$REPO_ROOT/apps/ios/Generated"
IOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-16.4}"
MACOS_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --platform)
      PLATFORM="${2:?--platform requires all|macos|ios|ios-sim}"
      shift 2
      ;;
    --profile)
      CARGO_PROFILE="${2:?--profile requires release|ci-sim|dev}"
      shift 2
      ;;
    --out-xcframework)
      OUT_XCFRAMEWORK="${2:?--out-xcframework requires a path}"
      shift 2
      ;;
    --out-swift-dir)
      OUT_SWIFT_DIR="${2:?--out-swift-dir requires a path}"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--platform all|macos|ios|ios-sim] [--profile release|ci-sim|dev] [--out-xcframework <path>] [--out-swift-dir <dir>]" >&2
      exit 2
      ;;
  esac
done

case "$PLATFORM" in
  all|macos|ios|ios-sim) ;;
  *)
    echo "Invalid --platform: $PLATFORM (expected all|macos|ios|ios-sim)" >&2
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
esac

rustup target add "${TARGETS[@]}"

cd "$REPO_ROOT"
TARGET_BASE="${CARGO_TARGET_DIR:-$REPO_ROOT/target}"
BINDGEN_LIB=""

for target in "${TARGETS[@]}"; do
  cargo build "${PROFILE_FLAGS[@]}" -p orbit-ffi-uniffi --features desktop-ffi --target "$target"
  lib_path="$TARGET_BASE/$target/$PROFILE_DIR/liborbit_ffi_uniffi.a"
  if [ -z "$BINDGEN_LIB" ]; then
    BINDGEN_LIB="$lib_path"
  fi
done

mkdir -p "$OUT_SWIFT_DIR"
cargo run -p orbit-uniffi-bindgen --bin uniffi-bindgen -- generate \
  --library "$BINDGEN_LIB" \
  --language swift \
  --out-dir "$OUT_SWIFT_DIR"

HEADERS_STAGE="$(mktemp -d)"
trap 'rm -rf "$HEADERS_STAGE"' EXIT
cp "$OUT_SWIFT_DIR/orbit_ffi_uniffiFFI.h" "$HEADERS_STAGE/"
cp "$OUT_SWIFT_DIR/orbit_ffi_uniffiFFI.modulemap" "$HEADERS_STAGE/module.modulemap"

XCFRAMEWORK_ARGS=()
for target in "${TARGETS[@]}"; do
  XCFRAMEWORK_ARGS+=(
    -library "$TARGET_BASE/$target/$PROFILE_DIR/liborbit_ffi_uniffi.a"
    -headers "$HEADERS_STAGE"
  )
done

rm -rf "$OUT_XCFRAMEWORK"
mkdir -p "$(dirname "$OUT_XCFRAMEWORK")"
xcodebuild -create-xcframework \
  "${XCFRAMEWORK_ARGS[@]}" \
  -output "$OUT_XCFRAMEWORK"

echo "Built $OUT_XCFRAMEWORK (platform=$PLATFORM, profile=$CARGO_PROFILE, features=desktop-ffi)"
