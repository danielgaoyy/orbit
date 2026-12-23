#!/bin/sh
# Universal 1-line Orbit CLI / Daemon / Relay installer for Linux, macOS, and Windows (Git Bash / MSYS2 / Cygwin).
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.sh | sh
# Optional overrides:
#   ORBIT_GITHUB_REPO=owner/repo  (default: danielgaoyy/orbit)
#   ORBIT_VERSION=0.9.5           (default: latest GitHub release)
# Note: On Windows PowerShell, prefer:
#   irm https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.ps1 | iex

set -eu

REPO="${ORBIT_GITHUB_REPO:-${ORBIT_REPO:-danielgaoyy/orbit}}"
NL='
'
CR="$(printf '\r')"
case "${REPO}" in
  *"${NL}"*|*"${CR}"*|*..*|./*|*/.|*/*/*)
    echo "Error: invalid Orbit GitHub repository '${REPO}' (expected owner/repo)" >&2
    exit 1
    ;;
esac
if ! printf '%s\n' "${REPO}" | LC_ALL=C grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'; then
  echo "Error: invalid Orbit GitHub repository '${REPO}' (expected owner/repo)" >&2
  exit 1
fi

OS="$(uname -s)"
ARCH="$(uname -m)"
IS_WINDOWS=0
BIN_NAME="orbit"
FALLBACK_ASSET=""

case "${OS}" in
  MINGW*|MSYS*|CYGWIN*)
    IS_WINDOWS=1
    BIN_NAME="orbit.exe"
    WIN_ARCH="${PROCESSOR_ARCHITEW6432:-${PROCESSOR_ARCHITECTURE:-${ARCH}}}"
    case "${WIN_ARCH}" in
      ARM64|arm64|aarch64)
        ASSET="orbit-windows-aarch64.exe"
        FALLBACK_ASSET="orbit-windows-x86_64.exe"
        ;;
      AMD64|amd64|x86_64|x64|EM64T)
        ASSET="orbit-windows-x86_64.exe"
        ;;
      *)
        echo "Unsupported Windows architecture: ${OS}/${WIN_ARCH}. Please build from source with 'cargo build --release -p orbit-cli'." >&2
        exit 1
        ;;
    esac
    ;;
  *)
    case "${OS}-${ARCH}" in
      Linux-x86_64|Linux-amd64)
        ASSET="orbit-cli-linux-x64"
        ;;
      Linux-aarch64|Linux-arm64)
        ASSET="orbit-cli-linux-arm64"
        ;;
      Darwin-arm64|Darwin-aarch64)
        ASSET="orbit-cli-macos-arm64"
        ;;
      *)
        echo "Unsupported platform: ${OS}/${ARCH}. Please build from source with 'cargo build --release -p orbit-cli'." >&2
        exit 1
        ;;
    esac
    ;;
esac

if [ -n "${ORBIT_VERSION:-}" ]; then
  case "${ORBIT_VERSION}" in
    v*|V*) TAG="v${ORBIT_VERSION#?}" ;;
    *)     TAG="v${ORBIT_VERSION}" ;;
  esac
else
  RESOLVED_URL="$(curl -fsSLg --proto '=https' --proto-redir '=https' -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")"
  RESOLVED_CLEAN="${RESOLVED_URL%%\?*}"
  RESOLVED_CLEAN="${RESOLVED_CLEAN%/}"
  TAG="${RESOLVED_CLEAN##*/}"
fi

case "${TAG}" in
  *"${NL}"*|*"${CR}"*|*..*|*/*)
    echo "Error: invalid Orbit release tag '${TAG}'" >&2
    exit 1
    ;;
esac
if ! printf '%s\n' "${TAG}" | LC_ALL=C grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'; then
  echo "Error: invalid Orbit release tag '${TAG}'" >&2
  exit 1
fi

RELEASE_BASE="https://github.com/${REPO}/releases/download/${TAG}"
SUMS_URL="${RELEASE_BASE}/SHA256SUMS.txt"
URL="${RELEASE_BASE}/${ASSET}"
GZ_ASSET="${ASSET}.gz"
GZ_URL="${RELEASE_BASE}/${GZ_ASSET}"

INSTALL_DIR="${HOME}/.local/bin"
mkdir -p "${INSTALL_DIR}"
TMP_BIN="$(mktemp "${INSTALL_DIR}/orbit.tmp.XXXXXX")"
TMP_GZ="$(mktemp "${INSTALL_DIR}/orbit.gz.XXXXXX")"
TMP_SUMS="$(mktemp "${INSTALL_DIR}/orbit.sha256.XXXXXX")"
trap 'rm -f "${TMP_BIN}" "${TMP_GZ}" "${TMP_SUMS}"' EXIT

lookup_sha256() {
  target_asset="$1"
  awk -v asset="${target_asset}" '
    {
      sub(/\r$/, "")
    }
    /^[[:space:]]*($|#)/ { next }
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sp = index(line, " ")
      tb = index(line, "\t")
      if (sp == 0 || (tb > 0 && tb < sp)) sep = tb
      else sep = sp
      if (sep == 0) next
      hash = tolower(substr(line, 1, sep - 1))
      file = substr(line, sep + 1)
      sub(/^[[:space:]]+/, "", file)
      sub(/^\*/, "", file)
      sub(/^\.\//, "", file)
      if (file == asset) {
        if (hash !~ /^[0-9a-f]+$/ || length(hash) != 64) {
          print "Error: malformed SHA-256 digest for " asset > "/dev/stderr"
          exit 2
        }
        if (found != "" && found != hash) {
          print "Error: conflicting duplicate SHA-256 entries for " asset > "/dev/stderr"
          exit 3
        }
        found = hash
      }
    }
    END {
      if (found != "") print found
    }
  ' "${TMP_SUMS}"
}

compute_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  else
    echo "Error: neither sha256sum nor shasum is installed; refusing to install unverified binary." >&2
    exit 1
  fi
}

echo "Fetching SHA-256 checksums for Orbit ${TAG} from ${SUMS_URL} ..."
curl -fsSLg --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 30 --retry 3 -o "${TMP_SUMS}" "${SUMS_URL}"

EXPECTED_SHA256="$(lookup_sha256 "${ASSET}" || true)"
if ! printf '%s' "${EXPECTED_SHA256}" | grep -Eq '^[0-9a-f]{64}$'; then
  if [ -n "${FALLBACK_ASSET}" ]; then
    echo "Release ${TAG} has no ${ASSET}; falling back to ${FALLBACK_ASSET} ..." >&2
    ASSET="${FALLBACK_ASSET}"
    URL="${RELEASE_BASE}/${ASSET}"
    GZ_ASSET="${ASSET}.gz"
    GZ_URL="${RELEASE_BASE}/${GZ_ASSET}"
    EXPECTED_SHA256="$(lookup_sha256 "${ASSET}" || true)"
  fi
fi
if ! printf '%s' "${EXPECTED_SHA256}" | grep -Eq '^[0-9a-f]{64}$'; then
  echo "Error: valid SHA-256 entry for ${ASSET} not found in ${SUMS_URL}" >&2
  exit 1
fi

EXPECTED_GZ_SHA256="$(lookup_sha256 "${GZ_ASSET}" || true)"
USED_GZ=0
if command -v gzip >/dev/null 2>&1 && printf '%s' "${EXPECTED_GZ_SHA256}" | grep -Eq '^[0-9a-f]{64}$'; then
  echo "Downloading Orbit ${TAG} (${OS}/${ARCH}, gzip) from ${GZ_URL} ..."
  if curl -fsSLg --proto '=https' --proto-redir '=https' --connect-timeout 15 --speed-limit 1024 --speed-time 45 --retry 3 -o "${TMP_GZ}" "${GZ_URL}"; then
    ACTUAL_GZ_SHA256="$(compute_sha256 "${TMP_GZ}")"
    if [ "${ACTUAL_GZ_SHA256}" != "${EXPECTED_GZ_SHA256}" ]; then
      echo "Error: SHA-256 checksum mismatch for ${GZ_ASSET}!" >&2
      echo "  expected: ${EXPECTED_GZ_SHA256}" >&2
      echo "  actual:   ${ACTUAL_GZ_SHA256}" >&2
      exit 1
    fi
    gzip -dc "${TMP_GZ}" > "${TMP_BIN}"
    USED_GZ=1
  else
    echo "Compressed asset ${GZ_ASSET} unavailable; falling back to ${ASSET} ..." >&2
  fi
fi

if [ "${USED_GZ}" != "1" ]; then
  echo "Downloading Orbit ${TAG} (${OS}/${ARCH}) from ${URL} ..."
  curl -fsSLg --proto '=https' --proto-redir '=https' --connect-timeout 15 --speed-limit 1024 --speed-time 45 --retry 3 -o "${TMP_BIN}" "${URL}"
fi

ACTUAL_SHA256="$(compute_sha256 "${TMP_BIN}")"
if [ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]; then
  echo "Error: SHA-256 checksum mismatch for ${ASSET}!" >&2
  echo "  expected: ${EXPECTED_SHA256}" >&2
  echo "  actual:   ${ACTUAL_SHA256}" >&2
  exit 1
fi
echo "[✓] Verified SHA-256 checksum for ${ASSET} (${ACTUAL_SHA256})"

chmod 755 "${TMP_BIN}"
TARGET_BIN="${INSTALL_DIR}/${BIN_NAME}"

if [ "${IS_WINDOWS}" = "1" ]; then
  # Best-effort cleanup of renamed images from earlier upgrades whose processes have exited.
  for stale in "${INSTALL_DIR}"/orbit.exe.old.*; do
    [ -e "${stale}" ] && rm -f "${stale}" 2>/dev/null || true
  done
  if [ -e "${TARGET_BIN}" ]; then
    # Windows forbids overwriting a running executable, but allows renaming it aside.
    OLD_BIN="${INSTALL_DIR}/orbit.exe.old.$$"
    mv -f "${TARGET_BIN}" "${OLD_BIN}"
    if ! mv -f "${TMP_BIN}" "${TARGET_BIN}"; then
      mv -f "${OLD_BIN}" "${TARGET_BIN}" 2>/dev/null || true
      echo "Error: failed to install ${TARGET_BIN}" >&2
      exit 1
    fi
    rm -f "${OLD_BIN}" 2>/dev/null || true
  else
    mv -f "${TMP_BIN}" "${TARGET_BIN}"
  fi
else
  mv -f "${TMP_BIN}" "${TARGET_BIN}"
fi

INSTALLED_VER="$("${TARGET_BIN}" --version)"

# Create /usr/local/bin/orbit symlink on Unix only when absent (never overwrite an existing file or symlink).
if [ "${IS_WINDOWS}" != "1" ] && [ -d /usr/local/bin ] && [ ! -e /usr/local/bin/orbit ] && [ ! -L /usr/local/bin/orbit ]; then
  if [ -w /usr/local/bin ]; then
    ln -s "${TARGET_BIN}" /usr/local/bin/orbit
  else
    case ":${PATH}:" in
      *":${INSTALL_DIR}:"*) ;;
      *)
        if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
          sudo ln -s "${TARGET_BIN}" /usr/local/bin/orbit
        fi
        ;;
    esac
  fi
fi

resolve_canonical_path() {
  target="$1"
  depth=0
  while [ -L "${target}" ] && [ "${depth}" -lt 16 ]; do
    link="$(readlink "${target}" 2>/dev/null)" || return 1
    case "${link}" in
      /*) target="${link}" ;;
      *)  target="$(dirname "${target}")/${link}" ;;
    esac
    depth=$((depth + 1))
  done
  [ ! -L "${target}" ] && [ -e "${target}" ] || return 1
  dir="$(cd -P "$(dirname "${target}")" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s\n' "${dir}" "$(basename "${target}")"
}

GLOBAL_SYMLINK_ACTIVE=0
if [ "${IS_WINDOWS}" != "1" ] && [ -L /usr/local/bin/orbit ]; then
  RESOLVED_GLOBAL="$(resolve_canonical_path /usr/local/bin/orbit 2>/dev/null || true)"
  RESOLVED_LOCAL="$(resolve_canonical_path "${TARGET_BIN}" 2>/dev/null || true)"
  if [ -n "${RESOLVED_GLOBAL}" ] && [ "${RESOLVED_GLOBAL}" = "${RESOLVED_LOCAL}" ]; then
    GLOBAL_SYMLINK_ACTIVE=1
  fi
fi

case ":${PATH}:" in
  *":${INSTALL_DIR}:"*)
    echo "[✓] Installed orbit -> ${TARGET_BIN} (${INSTALLED_VER})"
    ;;
  *)
    if [ "${GLOBAL_SYMLINK_ACTIVE}" = "1" ]; then
      echo "[✓] Installed orbit -> ${TARGET_BIN} (symlinked at /usr/local/bin/orbit; ${INSTALLED_VER})"
    else
      echo "[✓] Installed orbit -> ${TARGET_BIN} (${INSTALLED_VER})"
      if [ "${IS_WINDOWS}" = "1" ]; then
        echo "    Add to Git Bash PATH: export PATH=\"\$HOME/.local/bin:\$PATH\""
        echo "    Or run deploy/install.ps1 in PowerShell to register %USERPROFILE%\\.local\\bin in your Windows User PATH."
      else
        RC_FILE="~/.profile"
        case "${SHELL:-}" in
          */zsh)  RC_FILE="~/.zshrc" ;;
          */bash) RC_FILE="~/.bashrc" ;;
        esac
        echo "    Add to PATH (persists across shells):"
        echo "      echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ${RC_FILE} && export PATH=\"\$HOME/.local/bin:\$PATH\""
      fi
    fi
    ;;
esac

echo ""
echo "Next steps:"
echo "  orbit daemon up                    # start the local Orbit engine"
echo "  orbit status                       # verify daemon & detected coding CLIs"
echo "  orbit harness install claude_code  # (optional) one-click install a coding CLI"
echo "  orbit pair                         # display QR code for mobile/remote pairing"
