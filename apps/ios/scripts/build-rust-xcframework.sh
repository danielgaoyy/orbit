#!/usr/bin/env bash
set -euo pipefail

# Backward-compatible iOS wrapper delegating to `scripts/build-apple-xcframework.sh`
# (iOS 17.0+, `--features desktop-ffi`, output to `apps/apple/Frameworks/OrbitCoreFFI.xcframework`).
#
# Usage:
#   ./apps/ios/scripts/build-rust-xcframework.sh [--device-only | --sim-only] [--profile release|ci-sim|dev] [--skip-bindgen]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/../.." && pwd)"

PLATFORM="ios-both"
CARGO_PROFILE="release"
SKIP_BINDGEN=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --device-only)
      PLATFORM="ios"
      shift
      ;;
    --sim-only)
      PLATFORM="ios-sim"
      shift
      ;;
    --profile)
      if [ "$#" -lt 2 ]; then
        echo "Missing argument for --profile" >&2
        exit 2
      fi
      CARGO_PROFILE="$2"
      shift 2
      ;;
    --skip-bindgen)
      SKIP_BINDGEN=1
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--device-only | --sim-only] [--profile release|ci-sim|dev] [--skip-bindgen]" >&2
      exit 2
      ;;
  esac
done

rm -rf \
  "$IOS_DIR/Frameworks/OrbitCoreFFI.xcframework" \
  "$IOS_DIR/build/SimDerivedData/Build/Products" \
  "$IOS_DIR/build/ReleaseDerivedData/Build/Products"

XCF_ARGS=(--platform "$PLATFORM" --profile "$CARGO_PROFILE")
if [ "$SKIP_BINDGEN" -eq 1 ]; then
  XCF_ARGS+=(--skip-bindgen)
fi

exec bash "$REPO_ROOT/scripts/build-apple-xcframework.sh" "${XCF_ARGS[@]}"
