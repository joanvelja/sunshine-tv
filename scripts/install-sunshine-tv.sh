#!/usr/bin/env bash
# Sunshine TV macOS installer & local code-signer.
# Stamps Sunshine.app with a persistent local signing certificate in your Login Keychain so
# macOS remembers Screen Recording, Accessibility, and System Audio permissions across updates.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CERT_NAME="Sunshine TV Local Signing"
DEST_DIR="/Applications"
APP_SOURCE=""
DO_BUILD=0
FORCE_ADHOC=0
LINK_CLI=1

usage() {
  cat <<'EOF'
Usage: ./scripts/install-sunshine-tv.sh [options]

Options:
  --build           Build Sunshine.app and tvscreen from source before installing
  --app <path>      Path to an existing Sunshine.app bundle to install
  --dest <dir>      Destination folder (default: /Applications)
  --adhoc           Sign with ad-hoc identity (-) instead of a persistent Login Keychain cert
  --no-cli-link     Skip linking `tvscreen` into ~/.local/bin
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build)
      DO_BUILD=1
      shift
      ;;
    --app)
      [[ $# -ge 2 ]] || { echo "error: --app requires a path to Sunshine.app" >&2; exit 1; }
      APP_SOURCE="$2"
      shift 2
      ;;
    --dest)
      [[ $# -ge 2 ]] || { echo "error: --dest requires a directory path" >&2; exit 1; }
      DEST_DIR="$2"
      shift 2
      ;;
    --adhoc)
      FORCE_ADHOC=1
      shift
      ;;
    --no-cli-link)
      LINK_CLI=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: install-sunshine-tv.sh only runs on macOS." >&2
  exit 1
fi

ensure_homebrew_deps() {
  if ! command -v brew >/dev/null 2>&1; then
    echo "error: Homebrew is required for --build. Install it from https://brew.sh first." >&2
    exit 1
  fi
  local formulas=(cmake ninja pkgconf openssl@3 qt@6 opus miniupnpc curl node)
  local missing=()
  for f in "${formulas[@]}"; do
    if ! brew list --versions "$f" >/dev/null 2>&1; then
      missing+=("$f")
    fi
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "==> Installing missing Homebrew build dependencies: ${missing[*]}"
    brew install "${missing[@]}"
  fi
}

build_from_source() {
  ensure_homebrew_deps
  local openssl_prefix
  openssl_prefix="$(brew --prefix openssl@3)"
  local build_dir="${REPO_ROOT}/cmake-build-release"
  local stage_dir="${build_dir}/install-stage"

  if [[ ! -f "${REPO_ROOT}/third-party/lizardbyte-common/CMakeLists.txt" ]]; then
    echo "==> Initializing git submodules..."
    git -C "${REPO_ROOT}" submodule update --init --recursive third-party/lizardbyte-common
  fi

  echo "==> Configuring Sunshine TV (Release)..."
  cmake -S "${REPO_ROOT}" -B "${build_dir}" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_TESTS=OFF \
    -DBUILD_DOCS=OFF \
    -DOPENSSL_ROOT_DIR="${openssl_prefix}"

  echo "==> Building Sunshine.app and tvscreen..."
  ninja -C "${build_dir}"

  echo "==> Staging self-contained Sunshine.app bundle..."
  rm -rf "${stage_dir}"
  SHOULD_SIGN=false cmake --install "${build_dir}" --prefix "${stage_dir}"
  APP_SOURCE="${stage_dir}/Sunshine.app"
}

resolve_app_source() {
  if [[ -n "${APP_SOURCE}" ]]; then
    [[ -d "${APP_SOURCE}" ]] || { echo "error: Sunshine.app not found at '${APP_SOURCE}'" >&2; exit 1; }
    return
  fi

  local candidates=(
    "${REPO_ROOT}/Sunshine.app"
    "${REPO_ROOT}/cmake-build-release/install-stage/Sunshine.app"
    "${REPO_ROOT}/cmake-build-release/Sunshine.app"
  )
  for c in "${candidates[@]}"; do
    if [[ -d "$c" ]]; then
      # If this is an un-staged build-tree .app without bundled Frameworks, stage it via cmake --install.
      if [[ "$c" == "${REPO_ROOT}/cmake-build-release/Sunshine.app" && ! -d "$c/Contents/Frameworks" ]]; then
        echo "==> Staging self-contained Sunshine.app from cmake-build-release..."
        local stage_dir="${REPO_ROOT}/cmake-build-release/install-stage"
        rm -rf "${stage_dir}"
        SHOULD_SIGN=false cmake --install "${REPO_ROOT}/cmake-build-release" --prefix "${stage_dir}"
        APP_SOURCE="${stage_dir}/Sunshine.app"
      else
        APP_SOURCE="$c"
      fi
      return
    fi
  done

  echo "No prebuilt Sunshine.app found yet."
  echo "Run './scripts/install-sunshine-tv.sh --build' to build and install Sunshine TV from source."
  exit 1
}

ensure_local_signing_identity() {
  if [[ "${FORCE_ADHOC}" -eq 1 ]]; then
    echo "-"
    return
  fi

  if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
    echo "${CERT_NAME}"
    return
  fi

  local keychain
  keychain="$(security login-keychain 2>/dev/null | tr -d ' "' || true)"
  if [[ -z "${keychain}" || ! -f "${keychain}" ]]; then
    echo "-"
    return
  fi

  echo "==> Creating '${CERT_NAME}' in your Login Keychain so macOS remembers your permissions..." >&2
  local tmpdir
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "${tmpdir}"' RETURN

  cat > "${tmpdir}/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_codesign
prompt = no

[dn]
CN = ${CERT_NAME}
O = Sunshine TV Local

[v3_codesign]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

  local openssl_bin="openssl"
  if command -v brew >/dev/null 2>&1 && [[ -x "$(brew --prefix openssl@3 2>/dev/null)/bin/openssl" ]]; then
    openssl_bin="$(brew --prefix openssl@3)/bin/openssl"
  fi

  if ! "${openssl_bin}" req -x509 -newkey rsa:2048 -nodes \
      -keyout "${tmpdir}/key.pem" \
      -out "${tmpdir}/cert.pem" \
      -days 3650 \
      -config "${tmpdir}/cert.cnf" >/dev/null 2>&1; then
    echo "    (Could not generate local certificate; falling back to ad-hoc signing.)" >&2
    echo "-"
    return
  fi

  local p12_pass="sunshine-tv-local"
  if ! "${openssl_bin}" pkcs12 -export -legacy \
      -inkey "${tmpdir}/key.pem" \
      -in "${tmpdir}/cert.pem" \
      -out "${tmpdir}/cert.p12" \
      -name "${CERT_NAME}" \
      -passout "pass:${p12_pass}" >/dev/null 2>&1; then
    if ! "${openssl_bin}" pkcs12 -export \
        -inkey "${tmpdir}/key.pem" \
        -in "${tmpdir}/cert.pem" \
        -out "${tmpdir}/cert.p12" \
        -name "${CERT_NAME}" \
        -passout "pass:${p12_pass}" >/dev/null 2>&1; then
      echo "    (Could not package PKCS#12 identity; falling back to ad-hoc signing.)" >&2
      echo "-"
      return
    fi
  fi

  if security import "${tmpdir}/cert.p12" -k "${keychain}" -P "${p12_pass}" -T /usr/bin/codesign >/dev/null 2>&1; then
    security add-trusted-cert -d -r trustRoot -p codeSigning -k "${keychain}" "${tmpdir}/cert.pem" >/dev/null 2>&1 || true
  fi

  if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
    echo "${CERT_NAME}"
  else
    echo "    (Keychain trust approval skipped or unavailable; using ad-hoc signing instead.)" >&2
    echo "-"
  fi
}

sign_installed_app() {
  local app_path="$1"
  local sign_id="$2"
  local entitlements="${REPO_ROOT}/src_assets/macos/entitlements.plist"
  local tmp_ent=""

  if [[ ! -f "${entitlements}" ]]; then
    tmp_ent="$(mktemp)"
    if ! /usr/bin/codesign -d --entitlements :- "${app_path}" > "${tmp_ent}" 2>/dev/null || [[ ! -s "${tmp_ent}" ]]; then
      cat > "${tmp_ent}" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.device.audio-input</key>
  <true/>
</dict>
</plist>
EOF
    fi
    entitlements="${tmp_ent}"
  fi

  echo "==> Clearing quarantine attributes and signing ${app_path} (identity: ${sign_id})..."
  /usr/bin/xattr -cr "${app_path}"
  /usr/bin/codesign --remove-signature --force --deep "${app_path}" >/dev/null 2>&1 || true

  if [[ -d "${app_path}/Contents/PlugIns" ]]; then
    while IFS= read -r -d '' dylib; do
      /usr/bin/codesign --force --sign "${sign_id}" "${dylib}"
    done < <(find "${app_path}/Contents/PlugIns" -type f -name "*.dylib" -print0)
  fi

  if [[ -d "${app_path}/Contents/Frameworks" ]]; then
    while IFS= read -r -d '' dylib; do
      /usr/bin/codesign --force --sign "${sign_id}" "${dylib}"
    done < <(find "${app_path}/Contents/Frameworks" -type f -name "*.dylib" -print0)

    while IFS= read -r -d '' fw; do
      /usr/bin/codesign --force --sign "${sign_id}" "${fw}"
    done < <(find "${app_path}/Contents/Frameworks" -maxdepth 1 -type d -name "*.framework" -print0)
  fi

  if [[ -f "${app_path}/Contents/Resources/tvscreen" ]]; then
    chmod +x "${app_path}/Contents/Resources/tvscreen"
    /usr/bin/codesign --force --sign "${sign_id}" "${app_path}/Contents/Resources/tvscreen"
  fi

  /usr/bin/codesign --force --sign "${sign_id}" --entitlements "${entitlements}" "${app_path}"
  /usr/bin/codesign --verify --deep --strict "${app_path}"

  if [[ -n "${tmp_ent}" ]]; then
    rm -f "${tmp_ent}"
  fi
}

if [[ "${DO_BUILD}" -eq 1 ]]; then
  build_from_source
else
  resolve_app_source
fi

mkdir -p "${DEST_DIR}"
TARGET_APP="${DEST_DIR}/Sunshine.app"

if pgrep -x "sunshine" >/dev/null 2>&1 || pgrep -x "Sunshine" >/dev/null 2>&1; then
  echo "==> Stopping currently running Sunshine instance before updating..."
  pkill -x "sunshine" >/dev/null 2>&1 || true
  pkill -x "Sunshine" >/dev/null 2>&1 || true
  sleep 1
fi

echo "==> Copying Sunshine.app to ${TARGET_APP}..."
rm -rf "${TARGET_APP}"
ditto "${APP_SOURCE}" "${TARGET_APP}"

SIGN_IDENTITY="$(ensure_local_signing_identity)"
sign_installed_app "${TARGET_APP}" "${SIGN_IDENTITY}"

if [[ "${LINK_CLI}" -eq 1 && -x "${TARGET_APP}/Contents/Resources/tvscreen" ]]; then
  mkdir -p "${HOME}/.local/bin"
  ln -sf "${TARGET_APP}/Contents/Resources/tvscreen" "${HOME}/.local/bin/tvscreen"
  if [[ -d "/usr/local/bin" && -w "/usr/local/bin" ]]; then
    ln -sf "${TARGET_APP}/Contents/Resources/tvscreen" "/usr/local/bin/tvscreen"
  fi
  echo "==> Linked tvscreen CLI -> ${HOME}/.local/bin/tvscreen"
fi

cat <<EOF

======================================================================
  Sunshine TV is installed at: ${TARGET_APP}
  Signed with: ${SIGN_IDENTITY}
======================================================================

Next steps (takes ~2 minutes):
  1. Open Sunshine from Applications (look for the sun icon in your top-right menu bar)
     and click "Open Sunshine" (https://localhost:47990).
  2. Approve "Screen & System Audio Recording" and "Accessibility" when macOS asks.
  3. Open Moonlight on your TV, select your Mac, enter the 4-digit PIN in the Sunshine
     PIN tab, and launch Desktop!
EOF
