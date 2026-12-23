# Release Signing & Distribution Guide

Orbit's GitHub Actions pipelines (`.github/workflows/release.yml` and `.github/workflows/testflight.yml`) support automated signing, notarization, and distribution for macOS, Windows, iOS (TestFlight), and HarmonyOS. All signing secrets are optional: when omitted, CI falls back cleanly to unsigned or ad-hoc signed artifacts so pull requests and forks continue to build without credentials.

---

## 1. macOS Developer ID Signing & Apple Notarization

The Tauri macOS phase of `build-apple-release` in [`.github/workflows/release.yml`](../../.github/workflows/release.yml) integrates Tauri v2 signing with Hardened Runtime, Apple Notarization, and `.app` / `.dmg` stapling (`apps/desktop/src-tauri/tauri.conf.json`).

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

### Notarization Credentials (Choose One)

- **Option A — App Store Connect API Key (recommended)**:
  If you already configured `APP_STORE_CONNECT_KEY_IDENTIFIER`, `APP_STORE_CONNECT_ISSUER_ID`, and `APP_STORE_CONNECT_PRIVATE_KEY` for TestFlight below, `release.yml` reuses them automatically. To configure a dedicated desktop key instead, create a `.p8` key (Admin / Developer / App Manager role) in App Store Connect and set:

  ```bash
  gh secret set APPLE_API_KEY --repo <OWNER>/orbit
  gh secret set APPLE_API_ISSUER --repo <OWNER>/orbit
  gh secret set APPLE_API_PRIVATE_KEY --repo <OWNER>/orbit < ~/Downloads/AuthKey_XXXXXX.p8
  ```

- **Option B — Apple ID + App-Specific Password**:

  ```bash
  gh secret set APPLE_ID --repo <OWNER>/orbit
  gh secret set APPLE_PASSWORD --repo <OWNER>/orbit
  gh secret set APPLE_TEAM_ID --repo <OWNER>/orbit
  ```

### Verification & Fallback Behavior

- When credentials are present, CI verifies `codesign --verify --deep --strict`, `spctl --assess --type execute`, and `xcrun notarytool submit --wait` + `xcrun stapler staple/validate` before uploading assets.
- When `APPLE_CERTIFICATE` is unset, CI performs an ad-hoc bundle seal (`APPLE_SIGNING_IDENTITY="-"`). Users installing an unnotarized `.app` locally can clear the browser quarantine attribute with:

```bash
xattr -dr com.apple.quarantine /Applications/Orbit.app
```

### Native macOS (`apps/macos`) Dual-Track Packaging & Sparkle 2 EdDSA

[`.github/workflows/release.yml`](../../.github/workflows/release.yml) builds both macOS tracks sequentially inside `build-apple-release`, publishing **both** `Orbit-macOS-AppleSilicon.dmg` (`dev.orbit.desktop`, macOS 11+ Tauri) and `Orbit-macOS-Native-AppleSilicon.dmg` (`dev.orbit.desktop.beta`, macOS 14+ Native AppKit/SwiftUI) in every `v*` release with shared optional Developer ID / notarization secrets and ad-hoc fallback.

[`scripts/package-macos-native.sh`](../../scripts/package-macos-native.sh) packages the native macOS 14+ (`arm64`) client (`OrbitApp` GUI executable + bundled `Contents/MacOS/orbit` CLI sidecar) for `--channel beta` (`dev.orbit.desktop.beta`, default `Orbit-macOS-Native-AppleSilicon.dmg`) or `--channel ga` (`dev.orbit.desktop`, `Orbit-macOS-AppleSilicon.dmg`):

- **Nested-First Signing**: Signs `Contents/MacOS/orbit` (`dev.orbit.cli`), embedded frameworks/XPC helpers deepest-first, and `Orbit.app` with Hardened Runtime (`apps/macos/Resources/OrbitMac.entitlements`) before creating the DMG, verifying `codesign --verify --deep --strict` and optional `xcrun notarytool` + `xcrun stapler`.
- **Sparkle 2 EdDSA Updates**: Pass `--appcast-dir <dir>` with `SPARKLE_EDDSA_KEY_FILE=/path/to/eddsa.key` (read strictly from file, never process `argv`) and configure `SUPublicEDKey` in `apps/macos/Resources/Info.plist` once the EdDSA keypair is provisioned in CI secrets.
- **Zero-Regression Dual-Track & Cutover**: Both `Orbit-macOS-AppleSilicon.dmg` (carrying the Bridge `LSMinimumSystemVersion >= 14.0` + Apple Team-ID pin gate in `apps/desktop/src-tauri/src/updater.rs`) and `Orbit-macOS-Native-AppleSilicon.dmg` (`dev.orbit.desktop.beta`, isolated `~/.orbit/macos-client.sqlite`) ship side-by-side until GA cutover.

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

## 3. HarmonyOS HAP Signing

The `build-harmony` job in [`.github/workflows/release.yml`](../../.github/workflows/release.yml) builds dual-ABI `.so` libraries and `Orbit-HarmonyOS.hap` for HarmonyOS 7+ (API 26):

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

---

## 4. Windows Authenticode & Azure Trusted Signing

The `build-windows` job in [`.github/workflows/release.yml`](../../.github/workflows/release.yml) integrates optional Authenticode code signing and RFC 3161 timestamping for both `x64` (`x86_64-pc-windows-msvc`) and `arm64` (`aarch64-pc-windows-msvc`) artifacts via [`scripts/windows-sign.ps1`](../../scripts/windows-sign.ps1) and Tauri v2's `bundle.windows.signCommand`.

When enabled, CI signs and verifies (`signtool verify /pa /v` + `Get-AuthenticodeSignature` timestamp validation):
- Standalone CLI binaries: `orbit-windows-x86_64.exe`, `orbit-windows-aarch64.exe`
- Desktop executables & sidecars: `orbit-desktop.exe`, bundled `orbit.exe` sidecar, NSIS uninstaller
- Desktop installers: `Orbit-Windows-x64-setup.exe`, `Orbit-Windows-arm64-setup.exe`, `Orbit-Windows-x64.msi`, `Orbit-Windows-arm64.msi`

### Option A — Azure Trusted Signing (Recommended)

Azure Trusted Signing eliminates SmartScreen reputation cold-start warnings without exporting a static `.pfx` private key:

```bash
# Enter values interactively (or pipe via stdin) so credentials never appear in shell history or process argv:
gh secret set AZURE_TENANT_ID --repo <OWNER>/orbit
gh secret set AZURE_CLIENT_ID --repo <OWNER>/orbit
gh secret set AZURE_CLIENT_SECRET --repo <OWNER>/orbit
gh secret set AZURE_TRUSTED_SIGNING_ENDPOINT --repo <OWNER>/orbit
gh secret set AZURE_TRUSTED_SIGNING_ACCOUNT --repo <OWNER>/orbit
gh secret set AZURE_TRUSTED_SIGNING_PROFILE --repo <OWNER>/orbit

# Optional RFC 3161 timestamp override (defaults to http://timestamp.acs.microsoft.com)
printf '%s' "http://timestamp.acs.microsoft.com" | gh secret set WINDOWS_TIMESTAMP_URL --repo <OWNER>/orbit
```

### Option B — OV / EV Code-Signing Certificate (`.pfx`)

```bash
base64 -i OrbitCodeSigning.pfx | tr -d '\n' | gh secret set WINDOWS_CERTIFICATE_BASE64 --repo <OWNER>/orbit
# Prompt interactively so the .pfx password never enters shell history or process argv:
gh secret set WINDOWS_CERTIFICATE_PASSWORD --repo <OWNER>/orbit

# Optional RFC 3161 timestamp override (defaults to http://timestamp.digicert.com)
printf '%s' "http://timestamp.digicert.com" | gh secret set WINDOWS_TIMESTAMP_URL --repo <OWNER>/orbit
```

### Credential Hygiene & SmartScreen Fallback

- **Zero `argv` secret exposure**: `scripts/windows-sign.ps1` imports `.pfx` bytes directly into `CurrentUser\My` via the in-process .NET `X509Certificate2Collection` API, signs by `/sha1` thumbprint, and removes the certificate in the `if: always()` cleanup step. Azure Trusted Signing reads service-principal variables via `EnvironmentCredential`.
- **Unsigned fallback**: When neither secret set is configured, `release.yml` publishes unsigned Windows artifacts and automatically appends a **Windows SmartScreen Note** to the GitHub Release body instructing users to verify `SHA256SUMS.txt` (`Get-FileHash .\Orbit-Windows-x64-setup.exe -Algorithm SHA256`) before clicking **More info → Run anyway**, or to install the CLI via `irm https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.ps1 | iex`.
