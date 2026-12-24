#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
VM_SH="${SCRIPT_DIR}/vm.sh"

usage() {
    cat <<'EOF'
Usage: tests/vm/run.sh [options]

Build archdevel on the host, sync into a disposable local Arch VM (or an
already-running VM via --ssh), and run the end-to-end guest test suite.

Options:
  --release              Build and test the release binary
  --image PATH           Custom qcow2 base image for vm.sh up
  --memory MB            Guest memory in MB (forwarded to vm.sh up)
  --cpus N               Guest vCPU count (forwarded to vm.sh up)
  --ssh USER@HOST:PORT   Run against an existing VM over SSH (skips QEMU)
  --ssh-key PATH         SSH private key to use with --ssh
  --reuse                Reuse an already-running managed VM (do not tear down)
  --keep                 Keep the managed VM running after tests complete
  --keep-on-fail         Keep the managed VM running only if tests fail
  --filter PATTERN       Only run guest tests whose name matches PATTERN
  --offline              Skip tests requiring live pacman mirror access
  -h, --help             Show this help message

Examples:
  ./tests/vm/run.sh
  ./tests/vm/run.sh --offline --keep-on-fail
  ./tests/vm/run.sh --filter conflicts --reuse
  ./tests/vm/run.sh --ssh root@127.0.0.1:2222 --ssh-key ~/.ssh/id_ed25519
EOF
}

log() {
    printf '==> %s\n' "$*" >&2
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

PROFILE="debug"
IMAGE_PATH=""
MEMORY=""
CPUS=""
EXT_SSH=""
EXT_SSH_KEY=""
REUSE=0
KEEP=0
KEEP_ON_FAIL=0
FILTER=""
OFFLINE=0

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --release)
            PROFILE="release"
            shift
            ;;
        --image)
            [[ "$#" -ge 2 ]] || die "--image requires a value"
            IMAGE_PATH="$2"
            shift 2
            ;;
        --memory)
            [[ "$#" -ge 2 ]] || die "--memory requires a value"
            MEMORY="$2"
            shift 2
            ;;
        --cpus)
            [[ "$#" -ge 2 ]] || die "--cpus requires a value"
            CPUS="$2"
            shift 2
            ;;
        --ssh)
            [[ "$#" -ge 2 ]] || die "--ssh requires USER@HOST:PORT"
            EXT_SSH="$2"
            shift 2
            ;;
        --ssh-key)
            [[ "$#" -ge 2 ]] || die "--ssh-key requires a path"
            EXT_SSH_KEY="$2"
            shift 2
            ;;
        --reuse)
            REUSE=1
            shift
            ;;
        --keep)
            KEEP=1
            shift
            ;;
        --keep-on-fail)
            KEEP_ON_FAIL=1
            shift
            ;;
        --filter)
            [[ "$#" -ge 2 ]] || die "--filter requires a pattern"
            FILTER="$2"
            shift 2
            ;;
        --offline)
            OFFLINE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1"
            ;;
    esac
done

MANAGED_BOOT=0
SUITE_RC=1

cleanup() {
    local rc=$?
    if [[ "${MANAGED_BOOT}" -eq 1 ]]; then
        if [[ "${KEEP}" -eq 1 ]]; then
            log "Keeping managed VM running (--keep)."
        elif [[ "${KEEP_ON_FAIL}" -eq 1 && "${rc}" -ne 0 ]]; then
            log "Keeping managed VM running for inspection (--keep-on-fail)."
        else
            "${VM_SH}" down || true
        fi
    fi
}
trap cleanup EXIT

log "Building archdevel (${PROFILE})..."
if [[ "${PROFILE}" == "release" ]]; then
    (cd "${REPO_ROOT}" && cargo build --locked --release)
else
    (cd "${REPO_ROOT}" && cargo build --locked)
fi
BIN_PATH="${REPO_ROOT}/target/${PROFILE}/archdevel"
[[ -x "${BIN_PATH}" ]] || die "compiled binary not found: ${BIN_PATH}"

SSH_USER="root"
SSH_HOST="127.0.0.1"
SSH_PORT=""
SSH_KEY=""

if [[ -n "${EXT_SSH}" ]]; then
    # Parse [USER@]HOST[:PORT]
    target="${EXT_SSH}"
    if [[ "${target}" == *"@"* ]]; then
        SSH_USER="${target%%@*}"
        target="${target#*@}"
    fi
    if [[ "${target}" == *":"* ]]; then
        SSH_HOST="${target%%:*}"
        SSH_PORT="${target##*:}"
    else
        SSH_HOST="${target}"
        SSH_PORT="22"
    fi
    SSH_KEY="${EXT_SSH_KEY}"
    log "Using existing VM at ${SSH_USER}@${SSH_HOST}:${SSH_PORT}"
else
    STATE_DIR="${ARCHDEVEL_VM_STATE_DIR:-${REPO_ROOT}/.vm-state}"
    if [[ "${REUSE}" -eq 1 ]]; then
        [[ -f "${STATE_DIR}/meta.env" ]] || die "--reuse specified but no managed VM state found at ${STATE_DIR}"
        log "Reusing running managed VM..."
    else
        up_args=(--force)
        [[ -n "${IMAGE_PATH}" ]] && up_args+=(--image "${IMAGE_PATH}")
        [[ -n "${MEMORY}" ]] && up_args+=(--memory "${MEMORY}")
        [[ -n "${CPUS}" ]] && up_args+=(--cpus "${CPUS}")
        "${VM_SH}" up "${up_args[@]}"
        MANAGED_BOOT=1
    fi
    # shellcheck disable=SC1090
    source "${STATE_DIR}/meta.env"
    SSH_USER="root"
    SSH_HOST="127.0.0.1"
    SSH_KEY="${STATE_DIR}/id_ed25519"
fi

SSH_OPTS=(
    -p "${SSH_PORT}"
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o LogLevel=ERROR
    -o BatchMode=yes
)
SCP_OPTS=(
    -P "${SSH_PORT}"
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o LogLevel=ERROR
    -o BatchMode=yes
)
if [[ -n "${SSH_KEY}" ]]; then
    SSH_OPTS+=(-i "${SSH_KEY}")
    SCP_OPTS+=(-i "${SSH_KEY}")
fi

REMOTE="${SSH_USER}@${SSH_HOST}"

log "Uploading binary to ${REMOTE}:/usr/local/bin/archdevel..."
scp "${SCP_OPTS[@]}" "${BIN_PATH}" "${REMOTE}:/usr/local/bin/archdevel.new"
ssh "${SSH_OPTS[@]}" "${REMOTE}" "chmod 0755 /usr/local/bin/archdevel.new && mv -f /usr/local/bin/archdevel.new /usr/local/bin/archdevel"

SYNC_PATHS=()
for candidate_path in configs examples scripts stdlib tests/vm/fixtures tests/vm/guest; do
    if [[ -e "${REPO_ROOT}/${candidate_path}" ]]; then
        SYNC_PATHS+=("${candidate_path}")
    fi
done
log "Syncing ${SYNC_PATHS[*]} to ${REMOTE}:/opt/archdevel-test/..."
tar -C "${REPO_ROOT}" -cf - "${SYNC_PATHS[@]}" \
    | ssh "${SSH_OPTS[@]}" "${REMOTE}" "rm -rf /opt/archdevel-test && mkdir -p /opt/archdevel-test && tar -xf - -C /opt/archdevel-test && if [ -f /opt/archdevel-test/tests/vm/guest/run_suite.sh ]; then chmod +x /opt/archdevel-test/tests/vm/guest/run_suite.sh; fi && if [ -d /opt/archdevel-test/scripts ]; then chmod +x /opt/archdevel-test/scripts/*.sh; fi"

GUEST_ARGS=()
[[ -n "${FILTER}" ]] && GUEST_ARGS+=(--filter "${FILTER}")
[[ "${OFFLINE}" -eq 1 ]] && GUEST_ARGS+=(--offline)

log "Running guest E2E test suite..."
set +e
ssh "${SSH_OPTS[@]}" "${REMOTE}" /opt/archdevel-test/tests/vm/guest/run_suite.sh "${GUEST_ARGS[@]}"
SUITE_RC=$?
set -e

exit "${SUITE_RC}"
