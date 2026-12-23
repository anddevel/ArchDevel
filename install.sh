#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "error: install.sh must be run as root (try: sudo $0 $*)" >&2
    exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
    echo "error: curl is required to download archdevel" >&2
    exit 1
fi

if ! command -v sha256sum >/dev/null 2>&1; then
    echo "error: sha256sum is required to verify the downloaded binary" >&2
    exit 1
fi

ARCHDEVEL_REPO="${ARCHDEVEL_REPO:-anddevel/ArchDevel}"
ARCHDEVEL_VERSION="${ARCHDEVEL_VERSION:-latest}"
ASSET_TARGET="${ARCHDEVEL_TARGET:-archlinux-x86_64}"
ASSET_FILENAME="archdevel-${ASSET_TARGET}"
CHECKSUM_FILENAME="${ASSET_FILENAME}.sha256"
INSTALL_PATH="/usr/local/bin/archdevel"

if [[ "${ARCHDEVEL_VERSION}" == "latest" ]]; then
    DOWNLOAD_BASE_URL="https://github.com/${ARCHDEVEL_REPO}/releases/latest/download"
else
    DOWNLOAD_BASE_URL="https://github.com/${ARCHDEVEL_REPO}/releases/download/${ARCHDEVEL_VERSION}"
fi

TEMP_DOWNLOAD_DIR="$(mktemp -d)"
trap 'rm -rf "${TEMP_DOWNLOAD_DIR}"' EXIT

echo "==> Downloading archdevel (${ARCHDEVEL_VERSION}) from ${DOWNLOAD_BASE_URL}/${ASSET_FILENAME}..."
curl -fsSL "${DOWNLOAD_BASE_URL}/${ASSET_FILENAME}" -o "${TEMP_DOWNLOAD_DIR}/${ASSET_FILENAME}"
curl -fsSL "${DOWNLOAD_BASE_URL}/${CHECKSUM_FILENAME}" -o "${TEMP_DOWNLOAD_DIR}/${CHECKSUM_FILENAME}"

echo "==> Verifying SHA-256 checksum..."
(cd "${TEMP_DOWNLOAD_DIR}" && sha256sum -c "${CHECKSUM_FILENAME}")

install -m 0755 "${TEMP_DOWNLOAD_DIR}/${ASSET_FILENAME}" "${INSTALL_PATH}"
echo "==> Installed ${INSTALL_PATH}"

if [[ "$#" -ge 1 ]]; then
    CONFIG_ARG="$1"
    shift
    echo "==> Running archdevel apply ${CONFIG_ARG}..."
    exec "${INSTALL_PATH}" apply "${CONFIG_ARG}" "$@"
fi
