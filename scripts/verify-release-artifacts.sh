#!/usr/bin/env bash
# End-to-end release artifact verification (run inside release build/bundle jobs).
#
# Subcommands:
#   cli-linux <binary> <expected_version> [--skip-exec]
#   cli-native <binary> <expected_version>
#   cli-windows <binary.exe> <x64|arm64> <expected_version>
#   pe-arch <binary.exe> <x64|arm64>
#   windows-installer <nsis-setup.exe> <msi-package.msi>
#   install-ps1 <script.ps1> [script2.ps1 ...]
#   elf-16k <shared_lib.so>
#   deb <package.deb>
#   apk <package.apk> <expected_abi>
#   hap <package.hap>

set -euo pipefail

cmd="${1:-}"
shift || true

fail() {
  echo "[verify-release-artifacts] ERROR: $*" >&2
  exit 1
}

normalize_ver() {
  printf '%s' "$1" | sed -E 's|^refs/tags/||; s|^v||'
}

case "$cmd" in
  cli-linux)
    bin="${1:?missing binary path}"
    expected="$(normalize_ver "${2:?missing expected version}")"
    skip_exec="${3:-}"

    [ -f "$bin" ] || fail "Binary not found: $bin"
    chmod +x "$bin"

    # Architecture Red Line #1: Linux CLI must be a pure static musl binary with ZERO dynamic NEEDED deps.
    if command -v readelf >/dev/null 2>&1; then
      needed="$(readelf -d "$bin" 2>/dev/null | grep '(NEEDED)' || true)"
      if [ -n "$needed" ]; then
        fail "$bin is NOT a zero-dependency static binary! Found NEEDED libs:\n$needed"
      fi
      echo "[verify-release-artifacts] Static ELF check PASS (0 NEEDED libs): $bin"
    fi

    if [ "$skip_exec" != "--skip-exec" ]; then
      ver_out="$("$bin" --version)"
      echo "[verify-release-artifacts] --version output: $ver_out"
      printf '%s\n' "$ver_out" | grep -Fq "$expected" || fail "Expected version $expected in '$ver_out'"

      tmp_home="$(mktemp -d)"
      trap 'rm -rf "$tmp_home"' EXIT
      ORBIT_HOME="$tmp_home" "$bin" --help >/dev/null
      ORBIT_HOME="$tmp_home" "$bin" doctor >/dev/null
      echo "[verify-release-artifacts] Smoke execution (--version, --help, doctor) PASS: $bin"
    fi
    ;;

  cli-native)
    bin="${1:?missing binary path}"
    expected="$(normalize_ver "${2:?missing expected version}")"

    [ -f "$bin" ] || fail "Binary not found: $bin"
    ver_out="$("$bin" --version)"
    echo "[verify-release-artifacts] --version output: $ver_out"
    printf '%s\n' "$ver_out" | grep -Fq "$expected" || fail "Expected version $expected in '$ver_out'"

      tmp_home="$(mktemp -d)"
      trap 'rm -rf "$tmp_home"' EXIT
      orbit_home="$tmp_home"
      if command -v cygpath >/dev/null 2>&1; then
        orbit_home="$(cygpath -w "$tmp_home")"
      fi
      ORBIT_HOME="$orbit_home" "$bin" --help >/dev/null
      ORBIT_HOME="$orbit_home" "$bin" doctor >/dev/null
      echo "[verify-release-artifacts] Native CLI smoke PASS: $bin"
    ;;

  pe-arch)
    bin="${1:?missing PE binary path}"
    expected_arch="${2:?missing expected arch (x64|arm64)}"
    [ -f "$bin" ] || fail "PE binary not found: $bin"
    python3 - "$bin" "$expected_arch" <<'PY'
import os, struct, sys

bin_path, expected_arch = sys.argv[1], sys.argv[2].lower()
expected_machine = {"x64": 0x8664, "x86_64": 0x8664, "arm64": 0xAA64, "aarch64": 0xAA64}.get(expected_arch)
if expected_machine is None:
    print(f"[verify-release-artifacts] ERROR: unsupported Windows arch '{expected_arch}'", file=sys.stderr)
    sys.exit(1)

size = os.path.getsize(bin_path)
if size < 64:
    print(f"[verify-release-artifacts] ERROR: {bin_path} is too small ({size} bytes)", file=sys.stderr)
    sys.exit(1)

with open(bin_path, "rb") as fh:
    header = fh.read(64)
    if header[:2] != b"MZ":
        print(f"[verify-release-artifacts] ERROR: {bin_path} does not start with MZ PE header", file=sys.stderr)
        sys.exit(1)
    pe_offset = struct.unpack_from("<I", header, 0x3C)[0]
    fh.seek(pe_offset)
    pe_sig = fh.read(4)
    if pe_sig != b"PE\x00\x00":
        print(f"[verify-release-artifacts] ERROR: {bin_path} missing PE signature at offset {pe_offset}", file=sys.stderr)
        sys.exit(1)
    machine = struct.unpack("<H", fh.read(2))[0]

if machine != expected_machine:
    print(
        f"[verify-release-artifacts] ERROR: PE machine mismatch for {bin_path}: "
        f"expected 0x{expected_machine:04X} ({expected_arch}), got 0x{machine:04X}",
        file=sys.stderr,
    )
    sys.exit(1)

print(f"[verify-release-artifacts] PE machine check PASS (0x{machine:04X} / {expected_arch}, {size} bytes): {bin_path}")
PY
    ;;

  cli-windows)
    bin="${1:?missing Windows CLI binary path}"
    arch="${2:?missing arch (x64|arm64)}"
    expected="$(normalize_ver "${3:?missing expected version}")"

    [ -f "$bin" ] || fail "Windows CLI binary not found: $bin"
    bash "$0" pe-arch "$bin" "$arch"

    host_arch="$(uname -m | tr '[:upper:]' '[:lower:]')"
    can_exec=0
    case "$arch" in
      x64|x86_64)
        case "$host_arch" in
          x86_64|amd64|aarch64|arm64) can_exec=1 ;;
        esac
        ;;
      arm64|aarch64)
        case "$host_arch" in
          aarch64|arm64) can_exec=1 ;;
        esac
        ;;
    esac

    if [ "$can_exec" = "1" ]; then
      bash "$0" cli-native "$bin" "$expected"
    else
      echo "[verify-release-artifacts] Cross-compiled Windows ${arch} CLI PE check PASS (execution skipped on ${host_arch} runner): $bin"
    fi
    ;;

  windows-installer)
    nsis_path="${1:?missing NSIS setup.exe path}"
    msi_path="${2:?missing MSI path}"

    [ -f "$nsis_path" ] || fail "NSIS installer not found: $nsis_path"
    [ -f "$msi_path" ] || fail "MSI installer not found: $msi_path"

    python3 - "$nsis_path" "$msi_path" <<'PY'
import os, struct, sys

nsis_path, msi_path = sys.argv[1], sys.argv[2]

nsis_size = os.path.getsize(nsis_path)
if nsis_size < 1_000_000:
    print(f"[verify-release-artifacts] ERROR: NSIS installer unexpectedly small ({nsis_size} bytes): {nsis_path}", file=sys.stderr)
    sys.exit(1)
with open(nsis_path, "rb") as fh:
    head = fh.read(64)
    if head[:2] != b"MZ":
        print(f"[verify-release-artifacts] ERROR: NSIS installer missing MZ PE header: {nsis_path}", file=sys.stderr)
        sys.exit(1)
    pe_offset = struct.unpack_from("<I", head, 0x3C)[0]
    fh.seek(pe_offset)
    if fh.read(4) != b"PE\x00\x00":
        print(f"[verify-release-artifacts] ERROR: NSIS installer missing PE signature: {nsis_path}", file=sys.stderr)
        sys.exit(1)

msi_size = os.path.getsize(msi_path)
if msi_size < 1_000_000:
    print(f"[verify-release-artifacts] ERROR: MSI installer unexpectedly small ({msi_size} bytes): {msi_path}", file=sys.stderr)
    sys.exit(1)
with open(msi_path, "rb") as fh:
    ole_magic = fh.read(8)
    if ole_magic != b"\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1":
        print(f"[verify-release-artifacts] ERROR: MSI installer missing OLE2 CFBF header: {msi_path}", file=sys.stderr)
        sys.exit(1)

print(f"[verify-release-artifacts] Windows installers PASS (NSIS={nsis_size} bytes, MSI={msi_size} bytes)")
PY
    ;;

  install-ps1)
    [ "$#" -ge 1 ] || fail "Missing PowerShell script path(s)"
    for ps_file in "$@"; do
      [ -f "$ps_file" ] || fail "PowerShell script not found: $ps_file"
    done

    if command -v pwsh >/dev/null 2>&1; then
      printf '%s\n' "$@" | pwsh -NoProfile -NonInteractive -Command '
        $failed = $false
        $files = @($input | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        foreach ($f in $files) {
          $tokens = $null
          $errors = $null
          $resolved = (Resolve-Path -LiteralPath $f).Path
          [void][System.Management.Automation.Language.Parser]::ParseFile($resolved, [ref]$tokens, [ref]$errors)
          if ($errors.Count -gt 0) {
            foreach ($err in $errors) {
              Write-Error "[verify-release-artifacts] PowerShell parse error in ${f}: $($err.ToString())"
            }
            $failed = $true
          }
          else {
            Write-Host "[verify-release-artifacts] PowerShell AST parse PASS: $f"
          }
        }
        if ($failed) { exit 1 }
      '
    fi

    python3 - "$@" <<'PY'
import re, sys

errors = []
for ps_file in sys.argv[1:]:
    with open(ps_file, "rb") as fh:
        raw = fh.read()
    if not raw.strip():
        errors.append(f"{ps_file}: file is empty")
        continue
    if b"\x00" in raw:
        errors.append(f"{ps_file}: contains NUL bytes")
        continue
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        errors.append(f"{ps_file}: invalid UTF-8 ({exc})")
        continue

    # deploy/install.ps1 must stay compatible with Windows PowerShell 5.1 and safe under `irm | iex`.
    if ps_file.replace("\\", "/").endswith("deploy/install.ps1"):
        for lineno, line in enumerate(text.splitlines(), 1):
            stripped = line.lstrip()
            if stripped.startswith("#"):
                continue
            if re.search(r"(^|\s)exit\s+\d+", stripped):
                errors.append(f"{ps_file}:{lineno}: avoid 'exit' in install.ps1 (closes user shell during 'irm | iex')")
            if re.search(r"\s&&\s|\s\|\|\s", stripped):
                errors.append(f"{ps_file}:{lineno}: avoid PowerShell 7-only '&&'/'||' operators in install.ps1 (breaks PowerShell 5.1)")
            if "??" in stripped and not stripped.startswith('"') and not stripped.startswith("'"):
                errors.append(f"{ps_file}:{lineno}: avoid PowerShell 7-only '??' operator in install.ps1 (breaks PowerShell 5.1)")

if errors:
    for err in errors:
        print(f"[verify-release-artifacts] ERROR: {err}", file=sys.stderr)
    sys.exit(1)

print(f"[verify-release-artifacts] PowerShell static checks PASS ({len(sys.argv) - 1} file(s))")
PY
    ;;

  elf-16k)
    so_path="${1:?missing .so path}"
    [ -f "$so_path" ] || fail "Shared library not found: $so_path"
    command -v readelf >/dev/null 2>&1 || fail "readelf not installed"

    # Verify every PT_LOAD segment has p_align >= 0x4000 (16384 bytes) for Google Play / HarmonyOS 16KB pages.
    python3 - "$so_path" <<'PY'
import subprocess, sys
so_path = sys.argv[1]
out = subprocess.check_output(["readelf", "-lW", so_path], text=True)
bad = []
load_count = 0
for line in out.splitlines():
    parts = line.split()
    if parts and parts[0] == "LOAD":
        load_count += 1
        align = int(parts[-1], 0)
        if align < 16384:
            bad.append(line.strip())
if load_count == 0:
    print(f"[verify-release-artifacts] ERROR: no PT_LOAD segments found in {so_path}", file=sys.stderr)
    sys.exit(1)
if bad:
    print(f"[verify-release-artifacts] ERROR: ELF 16KB alignment FAILED for {so_path}:", file=sys.stderr)
    for row in bad:
        print(f"  {row}", file=sys.stderr)
    sys.exit(1)
print(f"[verify-release-artifacts] ELF 16KB PT_LOAD alignment PASS ({load_count} LOAD segments): {so_path}")
PY
    ;;

  deb)
    deb_path="${1:?missing .deb path}"
    [ -f "$deb_path" ] || fail "Debian package not found: $deb_path"
    contents="$(dpkg-deb -c "$deb_path")"
    printf '%s\n' "$contents" | grep -Eq 'orbit-desktop' || fail "$deb_path missing orbit-desktop binary"
    printf '%s\n' "$contents" | grep -Eq '/orbit$' || fail "$deb_path missing bundled orbit sidecar binary"
    echo "[verify-release-artifacts] .deb package contents PASS: $deb_path"
    ;;

  apk)
    apk_path="${1:?missing .apk path}"
    expected_abi="${2:-arm64-v8a}"
    [ -f "$apk_path" ] || fail "APK not found: $apk_path"
    listing="$(unzip -l "$apk_path")"
    printf '%s\n' "$listing" | grep -Fq "lib/${expected_abi}/liborbit_ffi_uniffi.so" \
      || fail "$apk_path missing lib/${expected_abi}/liborbit_ffi_uniffi.so"
    echo "[verify-release-artifacts] APK contents PASS (${expected_abi}): $apk_path"
    ;;

  hap)
    hap_path="${1:?missing .hap path}"
    [ -f "$hap_path" ] || fail "HAP not found: $hap_path"
    listing="$(unzip -l "$hap_path")"
    printf '%s\n' "$listing" | grep -Fq "libs/arm64-v8a/liborbit_ohos.so" \
      || fail "$hap_path missing libs/arm64-v8a/liborbit_ohos.so"
    echo "[verify-release-artifacts] HAP contents PASS: $hap_path"
    ;;

  *)
    fail "Unknown subcommand '$cmd'. Expected: cli-linux | cli-native | cli-windows | pe-arch | windows-installer | install-ps1 | elf-16k | deb | apk | hap"
    ;;
esac
