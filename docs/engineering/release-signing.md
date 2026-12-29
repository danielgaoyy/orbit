# Release Signing & Distribution Guide

Orbit's GitHub Actions pipelines (`.github/workflows/release.yml` and `.github/workflows/testflight.yml`) support automated signing, notarization, and distribution for macOS, iOS (TestFlight), Android, and HarmonyOS NEXT. All signing secrets are optional: when omitted, CI falls back cleanly to unsigned or ad-hoc signed artifacts so pull requests and forks continue to build without credentials.

---

## 1. macOS Developer ID Signing & Apple Notarization

The `build-apple-release` job in [`.github/workflows/release.yml`](../../.github/workflows/release.yml) packages and signs the native macOS 14+ (`arm64` Apple Silicon) client (`apps/macos`) via [`scripts/package-macos-native.sh`](../../scripts/package-macos-native.sh) (`--channel ga`, producing `Orbit-macOS-AppleSilicon.dmg`, compatibility alias `Orbit-macOS-Native-AppleSilicon.dmg`, and standalone `orbit-cli-macos-arm64`).

### Required Certificate Secrets

> Distributing `.dmg` outside the Mac App Store requires an active **Apple Developer Program** account and a **Developer ID Application** certificate.

1. Issue or import a **Developer ID Application** certificate in Keychain Access (`Developer ID Application: <Name> (<TEAM_ID>)`).
2. Export the certificate and its private key as a `.p12` file with an export password.
3. Base64-encode the `.p12` and store the GitHub Actions secrets:

```bash
base64 -i ~/Desktop/DeveloperID.p12 | tr -d '\n' | gh secret set APPLE_CERTIFICATE --repo <OWNER>/orbit
# Prompt interactively so passwords never enter shell history or process argv:
gh secret set APPLE_CERTIFICATE_PASSWORD --repo <OWNER>/orbit

# Optional: required only if the .p12 contains multiple identities
gh secret set APPLE_SIGNING_IDENTITY --repo <OWNER>/orbit
```

### Notarization Credentials

If you already configured `APP_STORE_CONNECT_KEY_IDENTIFIER`, `APP_STORE_CONNECT_ISSUER_ID`, and `APP_STORE_CONNECT_PRIVATE_KEY` for TestFlight below, `release.yml` reuses them automatically. To configure a dedicated desktop App Store Connect API `.p8` key instead, set:

```bash
gh secret set APPLE_API_KEY --repo <OWNER>/orbit
gh secret set APPLE_API_ISSUER --repo <OWNER>/orbit
gh secret set APPLE_API_PRIVATE_KEY --repo <OWNER>/orbit < ~/Downloads/AuthKey_XXXXXX.p8
```

### Packaging, Verification & Fallback Behavior

- **Nested-First Signing**: [`scripts/package-macos-native.sh`](../../scripts/package-macos-native.sh) signs `Contents/MacOS/orbit` (`dev.orbit.cli`), embedded frameworks/XPC helpers deepest-first, and `Orbit.app` with Hardened Runtime (`apps/macos/Resources/OrbitMac.entitlements`) before creating the DMG.
- **Verification**: When credentials are present, CI verifies `codesign --verify --deep --strict` and submits to `xcrun notarytool` + `xcrun stapler` before uploading assets.
- **Sparkle 2 EdDSA Updates**: Pass `--appcast-dir <dir>` with `SPARKLE_EDDSA_KEY_FILE=/path/to/eddsa.key` (read strictly from file, never process `argv`) and configure `SUPublicEDKey` in `apps/macos/Resources/Info.plist` once the EdDSA keypair is provisioned in CI secrets.
- **Ad-Hoc Fallback**: When `APPLE_CERTIFICATE` is unset, CI performs an ad-hoc bundle seal (`APPLE_SIGNING_IDENTITY="-"`). Users installing an unnotarized `.app` locally can clear the browser quarantine attribute with:

```bash
xattr -dr com.apple.quarantine /Applications/Orbit.app
```

---

## 2. iOS TestFlight Distribution

[`.github/workflows/testflight.yml`](../../.github/workflows/testflight.yml) handles manual (`workflow_dispatch`) cloud-side signing and TestFlight upload via the App Store Connect API — no local `.p12` or provisioning profile export is required. On `v*` release tags, `build-apple-release` in [`.github/workflows/release.yml`](../../.github/workflows/release.yml) automatically reuses its built iOS `OrbitCoreFFI.xcframework` to upload to TestFlight in the same macOS job whenever these secrets are configured.

1. Register a unique **App ID** (for example `com.yourname.orbit`) in Apple Developer Identifiers and create the matching iOS app in App Store Connect.
2. Create an **App Store Connect API** `.p8` key (Admin or App Manager role) and note its **Issuer ID** and **Key ID**.
3. Configure repository secrets and variables, then trigger a build:

```bash
# Generate an RSA-2048 private key for cloud-side certificate issuance
openssl genrsa 2048 2>/dev/null | gh secret set CERTIFICATE_PRIVATE_KEY --repo <OWNER>/orbit

# Store App Store Connect API credentials (enter values interactively or via stdin)
gh secret set APP_STORE_CONNECT_ISSUER_ID --repo <OWNER>/orbit
gh secret set APP_STORE_CONNECT_KEY_IDENTIFIER --repo <OWNER>/orbit
gh secret set APP_STORE_CONNECT_PRIVATE_KEY --repo <OWNER>/orbit < ~/Downloads/AuthKey_XXXXXX.p8

# Save Bundle ID and trigger an initial upload
gh variable set IOS_BUNDLE_ID --repo <OWNER>/orbit --body "com.yourname.orbit"
gh workflow run testflight.yml --repo <OWNER>/orbit -f bundle_id="com.yourname.orbit"
```

Subsequent `v*` release tags trigger TestFlight uploads automatically inside `release.yml`'s `build-apple-release` job (reusing the built XCFramework with no extra macOS runner) whenever these secrets are configured.

---

## 3. Android APK Signing

The `build-android-apk` job in [`.github/workflows/release.yml`](../../.github/workflows/release.yml) builds `arm64-v8a` JNI libraries (verified for 16 KB ELF alignment) and assembles the Jetpack Compose release APK:

- When `ORBIT_ANDROID_KEYSTORE_B64`, `ORBIT_ANDROID_KEYSTORE_PASSWORD`, `ORBIT_ANDROID_KEY_ALIAS`, and `ORBIT_ANDROID_KEY_PASSWORD` are configured, CI signs and verifies `Orbit-Android-arm64.apk` with `apksigner verify`.
- When absent, CI publishes `Orbit-Android-unsigned.apk` with a sideload signing note.

---

## 4. HarmonyOS HAP Signing

The `build-harmony` job in [`.github/workflows/release.yml`](../../.github/workflows/release.yml) builds dual-ABI `.so` libraries and `Orbit-HarmonyOS.hap` for HarmonyOS NEXT 7+ (API 26):

1. Before building, CI runs [`apps/harmony/scripts/strip-signing.py`](../../apps/harmony/scripts/strip-signing.py) to strip any local machine signing paths from `build-profile.json5`.
2. When signing secrets are absent, CI publishes an unsigned `Orbit-HarmonyOS.hap`.
3. When all 6 secrets below are configured, CI signs the HAP with `hap-sign-tool.jar` (`SHA256withECDSA`) using credentials from AppGallery Connect (or `~/.ohos/config/`):

```bash
base64 -i path/to/app.cer | tr -d '\n' | gh secret set HARMONY_SIGNING_CERT --repo <OWNER>/orbit
base64 -i path/to/profile.p7b | tr -d '\n' | gh secret set HARMONY_SIGNING_PROFILE --repo <OWNER>/orbit
base64 -i path/to/keystore.p12 | tr -d '\n' | gh secret set HARMONY_SIGNING_KEYSTORE --repo <OWNER>/orbit

# Prompt interactively so key/store passwords never appear in shell history or process argv:
gh secret set HARMONY_SIGNING_KEY_ALIAS --repo <OWNER>/orbit
gh secret set HARMONY_SIGNING_KEY_PASSWORD --repo <OWNER>/orbit
gh secret set HARMONY_SIGNING_STORE_PASSWORD --repo <OWNER>/orbit
```

### Local Signing for Unsigned HAPs

To sign and install an unsigned release HAP locally, either build/run via DevEco Studio or sign with `hap-sign-tool.jar`:

```bash
java -jar "$HOS_SDK_HOME/default/openharmony/toolchains/lib/hap-sign-tool.jar" sign-app \
  -mode localSign -signAlg SHA256withECDSA \
  -keyAlias <KEY_ALIAS> \
  -appCertFile <CERT.cer> -profileFile <PROFILE.p7b> -keystoreFile <KEYSTORE.p12> \
  -keyPwd <KEY_PWD> -keystorePwd <STORE_PWD> \
  -inFile Orbit-HarmonyOS.hap -outFile Orbit-HarmonyOS-signed.hap -signCode 1
hdc install Orbit-HarmonyOS-signed.hap
```
