#!/usr/bin/env bash
set -euo pipefail

CONFIG_PATH=""
SNAPSHOT_DIR="/.snapshots/archdevel"
NO_SWITCH=0
STATE_PATH="/var/lib/archdevel/state.json"
ARCHDEVEL_BIN="${ARCHDEVEL_BIN:-archdevel}"
TRANSACTION_LOCK_PATH="/run/archdevel-tx.lock"
PACMAN_CACHE_DIR="/var/cache/pacman/pkg"
CONTAINER_CONFIG_MOUNT="/var/tmp/archdevel-tx-config"
CONTAINER_BINARY_PATH="/var/tmp/archdevel-tx-bin"
EXTRA_APPLY_ARGS=()

usage() {
    echo "Usage: archdevel-btrfs-tx.sh <config> [--snapshot-dir PATH] [--no-switch] [--state PATH] [-- <extra archdevel apply args>]"
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --snapshot-dir|--btrfs-snapshot-dir)
            [[ "$#" -ge 2 ]] || { echo "error: $1 requires a path" >&2; exit 1; }
            SNAPSHOT_DIR="$2"
            shift 2
            ;;
        --no-switch|--btrfs-no-switch)
            NO_SWITCH=1
            shift
            ;;
        --state)
            [[ "$#" -ge 2 ]] || { echo "error: --state requires a path" >&2; exit 1; }
            STATE_PATH="$2"
            shift 2
            ;;
        --)
            shift
            EXTRA_APPLY_ARGS+=("$@")
            break
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            EXTRA_APPLY_ARGS+=("$1")
            shift
            ;;
        *)
            if [[ -z "${CONFIG_PATH}" ]]; then
                CONFIG_PATH="$1"
            else
                EXTRA_APPLY_ARGS+=("$1")
            fi
            shift
            ;;
    esac
done

if [[ -z "${CONFIG_PATH}" ]]; then
    echo "error: config path is required" >&2
    usage >&2
    exit 1
fi

if [[ "${EUID}" -ne 0 ]]; then
    echo "error: archdevel-btrfs-tx.sh must be run as root" >&2
    exit 1
fi

if [[ "${ARCHDEVEL_IN_BTRFS_TRANSACTION:-0}" == "1" ]]; then
    echo "error: refusing to nest archdevel-btrfs-tx.sh inside an active transaction" >&2
    exit 1
fi

if ! awk '$2 == "/" && $3 == "btrfs" { found = 1 } END { exit !found }' /proc/mounts; then
    echo "error: archdevel-btrfs-tx.sh requires '/' to be mounted on a Btrfs filesystem" >&2
    exit 1
fi

if awk '$2 == "/boot" || $2 == "/efi" { found = 1 } END { exit !found }' /proc/mounts; then
    echo "==> Warning: /boot (or /efi) is on a separate mountpoint and will NOT be snapshotted." >&2
    echo "    Kernel/initramfs updates inside the Btrfs snapshot won't be reflected on /boot automatically." >&2
fi

for required_binary in btrfs systemd-nspawn flock "${ARCHDEVEL_BIN}"; do
    if ! command -v "${required_binary}" >/dev/null 2>&1; then
        echo "error: archdevel-btrfs-tx.sh requires '${required_binary}' to be installed and in PATH" >&2
        exit 1
    fi
done

RESOLVED_BIN="$(command -v "${ARCHDEVEL_BIN}")"
CANONICAL_CONFIG="$(realpath "${CONFIG_PATH}")"

if [[ -d "${CANONICAL_CONFIG}" ]]; then
    BIND_SOURCE_DIR="${CANONICAL_CONFIG}"
    CONTAINER_CONFIG_ARG="${CONTAINER_CONFIG_MOUNT}"
else
    BIND_SOURCE_DIR="$(dirname "${CANONICAL_CONFIG}")"
    CONTAINER_CONFIG_ARG="${CONTAINER_CONFIG_MOUNT}/$(basename "${CANONICAL_CONFIG}")"
fi

exec 9>"${TRANSACTION_LOCK_PATH}"
if ! flock -n 9; then
    echo "error: another Btrfs transaction is already running (${TRANSACTION_LOCK_PATH})" >&2
    exit 1
fi

mkdir -p "${SNAPSHOT_DIR}"
TIMESTAMP="$(date +%s)"
SNAPSHOT_PATH="${SNAPSHOT_DIR}/tx-${TIMESTAMP}-$$"
COMMITTED=0
STAGED_BIN="${SNAPSHOT_PATH}${CONTAINER_BINARY_PATH}"
CONFIG_MOUNTPOINT="${SNAPSHOT_PATH}${CONTAINER_CONFIG_MOUNT}"

cleanup() {
    rm -f "${STAGED_BIN}" >/dev/null 2>&1 || true
    rmdir "${CONFIG_MOUNTPOINT}" >/dev/null 2>&1 || true
    if [[ "${COMMITTED}" -eq 0 && -d "${SNAPSHOT_PATH}" ]]; then
        echo "==> Discarding failed/incomplete Btrfs snapshot ${SNAPSHOT_PATH}" >&2
        btrfs subvolume delete "${SNAPSHOT_PATH}" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

echo "==> Creating writable Btrfs snapshot at ${SNAPSHOT_PATH}"
btrfs subvolume snapshot / "${SNAPSHOT_PATH}" >/dev/null

mkdir -p "${SNAPSHOT_PATH}/var/tmp" "${CONFIG_MOUNTPOINT}"
cp -f "${RESOLVED_BIN}" "${STAGED_BIN}"
chmod 0755 "${STAGED_BIN}"

NSPAWN_ARGS=(
    -D "${SNAPSHOT_PATH}"
    --as-pid2
    --register=no
    --console=pipe
    --quiet
    "--bind-ro=${BIND_SOURCE_DIR}:${CONTAINER_CONFIG_MOUNT}"
)
if [[ -d "${PACMAN_CACHE_DIR}" ]]; then
    NSPAWN_ARGS+=("--bind=${PACMAN_CACHE_DIR}:${PACMAN_CACHE_DIR}")
fi
NSPAWN_ARGS+=(
    --setenv=ARCHDEVEL_IN_BTRFS_TRANSACTION=1
    "${CONTAINER_BINARY_PATH}"
    apply
    "${CONTAINER_CONFIG_ARG}"
    --state "${STATE_PATH}"
    "${EXTRA_APPLY_ARGS[@]}"
)

echo "==> Applying inside snapshot via systemd-nspawn (${SNAPSHOT_PATH})"
systemd-nspawn "${NSPAWN_ARGS[@]}"

COMMITTED=1
SUBVOLUME_ID="$(btrfs subvolume show "${SNAPSHOT_PATH}" | awk -F':' '/^[[:space:]]*Subvolume ID:/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')"
if [[ -z "${SUBVOLUME_ID}" ]]; then
    echo "error: could not parse Subvolume ID from 'btrfs subvolume show ${SNAPSHOT_PATH}'" >&2
    exit 1
fi

if [[ "${NO_SWITCH}" -eq 1 ]]; then
    echo "==> Transactional apply succeeded in ${SNAPSHOT_PATH} (subvolume ID ${SUBVOLUME_ID})."
    echo "    Default subvolume unchanged (--no-switch)."
    echo "    To activate it manually: sudo btrfs subvolume set-default ${SUBVOLUME_ID} /"
    exit 0
fi

btrfs subvolume set-default "${SUBVOLUME_ID}" /
echo "==> Transactional apply succeeded! Default subvolume set to ${SUBVOLUME_ID} (${SNAPSHOT_PATH})."
echo "    Reboot to activate the new snapshot."
echo "    Note: if your bootloader pins rootflags=subvol=..., update that boot entry."
