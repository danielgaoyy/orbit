#!/usr/bin/env bash
# End-to-end release artifact verification (run inside release build/bundle jobs).
#
# Subcommands:
#   cli-linux <binary> <expected_version> [--skip-exec]
#   cli-native <binary> <expected_version>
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
    fail "Unknown subcommand '$cmd'. Expected: cli-linux | cli-native | elf-16k | deb | apk | hap"
    ;;
esac
