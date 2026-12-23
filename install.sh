#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "error: install.sh must be run as root (try: sudo $0 $*)" >&2
    exit 1
fi

ARCHDEVEL_REPO="${ARCHDEVEL_REPO:-anddevel/ArchDevel}"
ARCHDEVEL_VERSION="${ARCHDEVEL_VERSION:-latest}"
ASSET_TARGET="${ARCHDEVEL_TARGET:-archlinux-x86_64}"
INSTALL_PATH="/usr/local/bin/archdevel"

if [[ "${ARCHDEVEL_VERSION}" == "latest" ]]; then
    DOWNLOAD_URL="https://github.com/${ARCHDEVEL_REPO}/releases/latest/download/archdevel-${ASSET_TARGET}"
else
    DOWNLOAD_URL="https://github.com/${ARCHDEVEL_REPO}/releases/download/${ARCHDEVEL_VERSION}/archdevel-${ASSET_TARGET}"
fi

TMP_BIN="$(mktemp)"
trap 'rm -f "${TMP_BIN}"' EXIT

echo "==> Downloading archdevel (${ARCHDEVEL_VERSION}) from ${DOWNLOAD_URL}..."
curl -fsSL "${DOWNLOAD_URL}" -o "${TMP_BIN}"
install -m 0755 "${TMP_BIN}" "${INSTALL_PATH}"
echo "==> Installed ${INSTALL_PATH}"

if [[ "$#" -ge 1 ]]; then
    CONFIG_ARG="$1"
    shift
    echo "==> Running archdevel apply ${CONFIG_ARG}..."
    exec "${INSTALL_PATH}" apply "${CONFIG_ARG}" "$@"
fi
