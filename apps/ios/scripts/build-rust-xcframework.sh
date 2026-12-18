#!/usr/bin/env bash
set -euo pipefail

# Build `OrbitCoreFFI.xcframework` (iOS 16.4+ Device & optional Simulator) and refresh Swift UniFFI bindings
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/../.." && pwd)"

DEVICE_ONLY=0
SIM_ONLY=0
CARGO_PROFILE="release"
if [ "${ORBIT_IOS_DEVICE_ONLY:-0}" = "1" ]; then
  DEVICE_ONLY=1
fi
if [ "${ORBIT_IOS_SIM_ONLY:-0}" = "1" ]; then
  SIM_ONLY=1
fi

while [ "$#" -gt 0 ]; do
  case "$1" in
    --device-only)
      DEVICE_ONLY=1
      shift
      ;;
    --sim-only)
      SIM_ONLY=1
      shift
      ;;
    --profile)
      CARGO_PROFILE="${2:?--profile requires a Cargo profile name}"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--device-only|--sim-only] [--profile <release|ci-sim|dev>]" >&2
      exit 1
      ;;
  esac
done

if [ "$DEVICE_ONLY" = "1" ] && [ "$SIM_ONLY" = "1" ]; then
  echo "Error: --device-only and --sim-only are mutually exclusive." >&2
  exit 1
fi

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

export IPHONEOS_DEPLOYMENT_TARGET="16.4"

if [ "$DEVICE_ONLY" = "1" ]; then
  rustup target add aarch64-apple-ios
elif [ "$SIM_ONLY" = "1" ]; then
  rustup target add aarch64-apple-ios-sim
else
  rustup target add aarch64-apple-ios aarch64-apple-ios-sim
fi

TARGET_DIR="${CARGO_TARGET_DIR:-$REPO_ROOT/target}"
cd "$REPO_ROOT"
BINDGEN_LIB=""
if [ "$SIM_ONLY" = "0" ]; then
  cargo build "${PROFILE_FLAGS[@]}" -p orbit-ffi-uniffi --features desktop-ffi --target aarch64-apple-ios
  BINDGEN_LIB="$TARGET_DIR/aarch64-apple-ios/$PROFILE_DIR/liborbit_ffi_uniffi.a"
fi
if [ "$DEVICE_ONLY" = "0" ]; then
  cargo build "${PROFILE_FLAGS[@]}" -p orbit-ffi-uniffi --features desktop-ffi --target aarch64-apple-ios-sim
  if [ -z "$BINDGEN_LIB" ]; then
    BINDGEN_LIB="$TARGET_DIR/aarch64-apple-ios-sim/$PROFILE_DIR/liborbit_ffi_uniffi.a"
  fi
fi

mkdir -p "$IOS_DIR/Generated"
cargo run -p orbit-uniffi-bindgen --bin uniffi-bindgen -- generate \
  --library "$BINDGEN_LIB" \
  --language swift \
  --out-dir "$IOS_DIR/Generated"

HEADERS_STAGE="$IOS_DIR/build/headers"
rm -rf "$HEADERS_STAGE" \
  "$IOS_DIR/Frameworks/OrbitCoreFFI.xcframework" \
  "$IOS_DIR/build/SimDerivedData/Build/Products" \
  "$IOS_DIR/build/ReleaseDerivedData/Build/Products"
mkdir -p "$HEADERS_STAGE" "$IOS_DIR/Frameworks"

cp "$IOS_DIR/Generated/orbit_ffi_uniffiFFI.h" "$HEADERS_STAGE/"
cp "$IOS_DIR/Generated/orbit_ffi_uniffiFFI.modulemap" "$HEADERS_STAGE/module.modulemap"

XCFRAMEWORK_ARGS=()
if [ "$SIM_ONLY" = "0" ]; then
  XCFRAMEWORK_ARGS+=(
    -library "$TARGET_DIR/aarch64-apple-ios/$PROFILE_DIR/liborbit_ffi_uniffi.a"
    -headers "$HEADERS_STAGE"
  )
fi
if [ "$DEVICE_ONLY" = "0" ]; then
  XCFRAMEWORK_ARGS+=(
    -library "$TARGET_DIR/aarch64-apple-ios-sim/$PROFILE_DIR/liborbit_ffi_uniffi.a"
    -headers "$HEADERS_STAGE"
  )
fi

xcodebuild -create-xcframework \
  "${XCFRAMEWORK_ARGS[@]}" \
  -output "$IOS_DIR/Frameworks/OrbitCoreFFI.xcframework"

if [ "$DEVICE_ONLY" = "1" ]; then
  echo "Built OrbitCoreFFI.xcframework (iOS 16.4+ device-only, profile=$CARGO_PROFILE)"
elif [ "$SIM_ONLY" = "1" ]; then
  echo "Built OrbitCoreFFI.xcframework (iOS 16.4+ simulator-only, profile=$CARGO_PROFILE)"
else
  echo "Built OrbitCoreFFI.xcframework (iOS 16.4+ aligned with Paseo, profile=$CARGO_PROFILE)"
fi
