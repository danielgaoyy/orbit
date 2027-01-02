#!/usr/bin/env bash
# Package Orbit Native macOS (`apps/macos`, Apple Silicon arm64, macOS 14.0+) into a signed,
# notarization-ready `.app` + compressed `.dmg` with bundled `orbit` CLI sidecar and optional
# Sparkle 2 EdDSA appcast generation (Apple Native RFC §5.6 / Phase 5).
#
# Zero Node.js or Python dependencies. Secrets are read strictly from environment variables or
# key files — never passed via process argv!
#
# Usage:
#   bash scripts/package-macos-native.sh [--channel beta|ga] [--dmg-name <file.dmg>]
#                                        [--output-dir <dir>] [--skip-rust] [--skip-bindgen]
#                                        [--cli-bin <path>] [--notarize]
#                                        [--appcast-dir <dir>]

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHANNEL="beta"
DMG_NAME_OVERRIDE=""
OUTPUT_DIR="$ROOT_DIR/apps/macos/dist"
SKIP_RUST=0
SKIP_BINDGEN=0
CLI_BIN=""
DO_NOTARIZE=0
APPCAST_DIR=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --channel)
      CHANNEL="${2:-}"
      shift 2
      ;;
    --dmg-name)
      DMG_NAME_OVERRIDE="${2:-}"
      shift 2
      ;;
    --output-dir)
      OUTPUT_DIR="${2:-}"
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
    --cli-bin)
      CLI_BIN="${2:-}"
      shift 2
      ;;
    --notarize)
      DO_NOTARIZE=1
      shift
      ;;
    --appcast-dir)
      APPCAST_DIR="${2:-}"
      shift 2
      ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: scripts/package-macos-native.sh must run on macOS (Apple Silicon)." >&2
  exit 1
fi

case "$CHANNEL" in
  beta)
    BUNDLE_ID="dev.orbit.desktop.beta"
    DMG_NAME="Orbit-macOS-Native-AppleSilicon.dmg"
    ;;
  ga)
    BUNDLE_ID="dev.orbit.desktop"
    DMG_NAME="Orbit-macOS-AppleSilicon.dmg"
    ;;
  *)
    echo "error: --channel must be 'beta' or 'ga' (got '$CHANNEL')." >&2
    exit 2
    ;;
esac

if [ -n "$DMG_NAME_OVERRIDE" ]; then
  case "$DMG_NAME_OVERRIDE" in
    */*|""|.|..)
      echo "error: --dmg-name must be a plain filename ending in .dmg (got '$DMG_NAME_OVERRIDE')." >&2
      exit 2
      ;;
    *.dmg)
      DMG_NAME="$DMG_NAME_OVERRIDE"
      ;;
    *)
      echo "error: --dmg-name must end in .dmg (got '$DMG_NAME_OVERRIDE')." >&2
      exit 2
      ;;
  esac
fi

for tool in xcodegen xcodebuild codesign hdiutil lipo shasum; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required macOS tool '$tool' not found in PATH." >&2
    exit 1
  fi
done

mkdir -p "$OUTPUT_DIR"
DERIVED_DATA="${ORBIT_MACOS_DERIVED_DATA:-$OUTPUT_DIR/.derived-data}"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/orbit-macos-dmg.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

# 1. Build Release OrbitCoreFFI.xcframework + `orbit` CLI sidecar (aarch64-apple-darwin).
if [ "$SKIP_RUST" -eq 0 ]; then
  XCF_ARGS=(--platform macos --profile release)
  if [ "$SKIP_BINDGEN" -eq 1 ]; then
    XCF_ARGS+=(--skip-bindgen)
  fi
  echo "==> Building Release OrbitCoreFFI.xcframework (macos-arm64)..."
  bash "$ROOT_DIR/scripts/build-apple-xcframework.sh" "${XCF_ARGS[@]}"
  if [ -z "$CLI_BIN" ]; then
    echo "==> Building Release orbit CLI sidecar (aarch64-apple-darwin)..."
    CARGO_TARGET_AARCH64_APPLE_DARWIN_RUSTFLAGS="${CARGO_TARGET_AARCH64_APPLE_DARWIN_RUSTFLAGS:-} -C force-unwind-tables=no" cargo build --release -p orbit-cli --target aarch64-apple-darwin --manifest-path "$ROOT_DIR/Cargo.toml"
    CLI_BIN="${CARGO_TARGET_DIR:-$ROOT_DIR/target}/aarch64-apple-darwin/release/orbit"
  fi
fi

if [ -z "$CLI_BIN" ]; then
  CLI_BIN="${CARGO_TARGET_DIR:-$ROOT_DIR/target}/aarch64-apple-darwin/release/orbit"
fi

if [ ! -x "$CLI_BIN" ]; then
  echo "error: orbit CLI sidecar not found or not executable at: $CLI_BIN" >&2
  echo "       Build it with 'cargo build --release -p orbit-cli --target aarch64-apple-darwin' or pass --cli-bin." >&2
  exit 1
fi

# 2. Generate Xcode project cleanly (verifying Info.plist is never overwritten).
echo "==> Generating apps/macos/OrbitMac.xcodeproj..."
(cd "$ROOT_DIR/apps/macos" && xcodegen generate)

# 3. Build Release Orbit.app (explicitly overriding PRODUCT_BUNDLE_IDENTIFIER for beta vs GA).
SIGNING_IDENTITY="${APPLE_SIGNING_IDENTITY:--}"
IS_DEVELOPER_ID=0
if [ "$SIGNING_IDENTITY" != "-" ]; then
  IS_DEVELOPER_ID=1
fi

echo "==> Building Release Orbit.app (channel=$CHANNEL, bundle_id=$BUNDLE_ID)..."
XCODEBUILD_ARGS=(
  -project "$ROOT_DIR/apps/macos/OrbitMac.xcodeproj"
  -scheme OrbitMac
  -configuration Release
  -destination "platform=macOS,arch=arm64"
  -derivedDataPath "$DERIVED_DATA"
  ARCHS=arm64
  ONLY_ACTIVE_ARCH=YES
  COMPILER_INDEX_STORE_ENABLE=NO
  SWIFT_ENABLE_EXPLICIT_MODULES=NO
  "PRODUCT_BUNDLE_IDENTIFIER=$BUNDLE_ID"
  "CODE_SIGNING_ALLOWED=NO"
  build
)
xcodebuild "${XCODEBUILD_ARGS[@]}"

BUILT_APP="$DERIVED_DATA/Build/Products/Release/Orbit.app"
if [ ! -d "$BUILT_APP" ]; then
  echo "error: expected Release app bundle at $BUILT_APP" >&2
  exit 1
fi

APP_PATH="$OUTPUT_DIR/Orbit.app"
rm -rf "$APP_PATH"
ditto "$BUILT_APP" "$APP_PATH"

# 4. Enforce APFS case-insensitive safety invariant: GUI binary MUST be `OrbitApp`, sidecar `orbit`.
PLIST="$APP_PATH/Contents/Info.plist"
EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")"
if [ "$EXEC_NAME" != "OrbitApp" ]; then
  echo "error: CFBundleExecutable must be 'OrbitApp' (got '$EXEC_NAME') to avoid APFS collision with 'orbit' sidecar." >&2
  exit 1
fi

cp -f "$CLI_BIN" "$APP_PATH/Contents/MacOS/orbit"
chmod 755 "$APP_PATH" "$APP_PATH/Contents" "$APP_PATH/Contents/MacOS" \
  "$APP_PATH/Contents/MacOS/OrbitApp" "$APP_PATH/Contents/MacOS/orbit"
chmod 644 "$PLIST"

# Verify Apple Silicon arm64 slices on both binaries.
for bin_path in "$APP_PATH/Contents/MacOS/OrbitApp" "$APP_PATH/Contents/MacOS/orbit"; do
  archs="$(lipo -archs "$bin_path")"
  if [ "$archs" != "arm64" ]; then
    echo "error: expected single arm64 architecture for $bin_path (got '$archs')." >&2
    exit 1
  fi
done

# Verify Sparkle / Info.plist metadata aligns with channel.
ACTUAL_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")"
if [ "$ACTUAL_BUNDLE_ID" != "$BUNDLE_ID" ]; then
  echo "error: bundle identifier mismatch (expected $BUNDLE_ID, got $ACTUAL_BUNDLE_ID)." >&2
  exit 1
fi
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")"
echo "    Bundle verified: id=$ACTUAL_BUNDLE_ID exec=$EXEC_NAME minOS=$MIN_OS"

# 5. Nested-first code signing (sidecar -> embedded frameworks -> main Orbit.app).
ENTITLEMENTS="$ROOT_DIR/apps/macos/Resources/OrbitMac.entitlements"
SIGN_COMMON=(--force --sign "$SIGNING_IDENTITY")
if [ "$IS_DEVELOPER_ID" -eq 1 ]; then
  SIGN_COMMON+=(--options runtime --timestamp)
  if [ -n "${APPLE_KEYCHAIN_PATH:-}" ]; then
    SIGN_COMMON+=(--keychain "$APPLE_KEYCHAIN_PATH")
  fi
fi

echo "==> Signing nested sidecar & embedded frameworks/XPC helpers deepest-first (developer_id=$IS_DEVELOPER_ID)..."
codesign "${SIGN_COMMON[@]}" --identifier "dev.orbit.cli" "$APP_PATH/Contents/MacOS/orbit"

if [ -d "$APP_PATH/Contents/Frameworks" ]; then
  # Sign deepest-first so Sparkle 2 nested XPC services, Updater.app, and Autoupdate
  # are sealed with Hardened Runtime before their enclosing `.framework` bundle.
  while IFS= read -r -d '' nested; do
    codesign "${SIGN_COMMON[@]}" "$nested"
  done < <(
    find "$APP_PATH/Contents/Frameworks" -depth \
      \( -name '*.xpc' -o -name '*.app' -o -name 'Autoupdate' -o -name '*.dylib' -o -name '*.framework' \) \
      -print0
  )
fi

if [ "$IS_DEVELOPER_ID" -eq 1 ]; then
  codesign "${SIGN_COMMON[@]}" --entitlements "$ENTITLEMENTS" "$APP_PATH"
else
  codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP_PATH"
fi

echo "==> Verifying bundle & sidecar signatures..."
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign --verify --strict --verbose=2 "$APP_PATH/Contents/MacOS/orbit"
codesign -dv --verbose=4 "$APP_PATH"

# Copy standalone CLI artifact alongside DMG for release parity.
cp -f "$APP_PATH/Contents/MacOS/orbit" "$OUTPUT_DIR/orbit-cli-macos-arm64"
chmod 755 "$OUTPUT_DIR/orbit-cli-macos-arm64"

# 6. Create compressed UDZO DMG with /Applications drag target.
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
rm -f "$DMG_PATH"
ditto "$APP_PATH" "$STAGE_DIR/Orbit.app"
ln -s /Applications "$STAGE_DIR/Applications"

echo "==> Creating compressed DMG ($DMG_NAME)..."
hdiutil create -volname "Orbit" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG_PATH"

if [ "$IS_DEVELOPER_ID" -eq 1 ]; then
  DMG_SIGN_ARGS=(--force --sign "$SIGNING_IDENTITY" --timestamp)
  if [ -n "${APPLE_KEYCHAIN_PATH:-}" ]; then
    DMG_SIGN_ARGS+=(--keychain "$APPLE_KEYCHAIN_PATH")
  fi
  codesign "${DMG_SIGN_ARGS[@]}" "$DMG_PATH"
fi

# 7. Optional Apple Notarization + Stapling (strictly key-file or Keychain profile — NEVER argv passwords!).
if [ "$DO_NOTARIZE" -eq 1 ]; then
  if [ "$IS_DEVELOPER_ID" -ne 1 ]; then
    echo "error: --notarize requires APPLE_SIGNING_IDENTITY set to a Developer ID Application certificate." >&2
    exit 1
  fi
  echo "==> Submitting $DMG_NAME to Apple Notary Service..."
  if [ -n "${APPLE_API_KEY_PATH:-}" ] && [ -n "${APPLE_API_KEY:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ]; then
    xcrun notarytool submit "$DMG_PATH" \
      --key "$APPLE_API_KEY_PATH" \
      --key-id "$APPLE_API_KEY" \
      --issuer "$APPLE_API_ISSUER" \
      --wait
  elif [ -n "${APPLE_NOTARY_KEYCHAIN_PROFILE:-}" ]; then
    xcrun notarytool submit "$DMG_PATH" \
      --keychain-profile "$APPLE_NOTARY_KEYCHAIN_PROFILE" \
      --wait
  else
    echo "error: --notarize requested but neither App Store Connect API key (APPLE_API_KEY_PATH/APPLE_API_KEY/APPLE_API_ISSUER) nor APPLE_NOTARY_KEYCHAIN_PROFILE is configured." >&2
    exit 1
  fi
  xcrun stapler staple -v "$APP_PATH"
  xcrun stapler validate -v "$APP_PATH"
  xcrun stapler staple -v "$DMG_PATH"
  xcrun stapler validate -v "$DMG_PATH"
  spctl --assess --type execute --verbose=4 "$APP_PATH"
fi

# 8. Emit SHA-256 checksums.
(cd "$OUTPUT_DIR" && shasum -a 256 "$DMG_NAME" orbit-cli-macos-arm64 > SHA256SUMS-macos-native.txt)
cat "$OUTPUT_DIR/SHA256SUMS-macos-native.txt"

# 9. Optional Sparkle 2 EdDSA appcast generation (reads key strictly from file, never argv).
if [ -n "$APPCAST_DIR" ]; then
  if ! command -v generate_appcast >/dev/null 2>&1; then
    echo "error: --appcast-dir specified but Sparkle 'generate_appcast' is not in PATH." >&2
    exit 1
  fi
  if [ -z "${SPARKLE_EDDSA_KEY_FILE:-}" ] || [ ! -r "$SPARKLE_EDDSA_KEY_FILE" ]; then
    echo "error: SPARKLE_EDDSA_KEY_FILE must point to a readable EdDSA private key file." >&2
    exit 1
  fi
  mkdir -p "$APPCAST_DIR"
  cp -f "$DMG_PATH" "$APPCAST_DIR/$DMG_NAME"
  generate_appcast --ed-key-file "$SPARKLE_EDDSA_KEY_FILE" "$APPCAST_DIR"
  echo "==> Updated Sparkle 2 appcast in $APPCAST_DIR"
fi

echo "==> Done: $DMG_PATH"
