#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

STATE_DIR="${ARCHDEVEL_VM_STATE_DIR:-${REPO_ROOT}/.vm-state}"
CACHE_DIR="${ARCHDEVEL_VM_CACHE:-${XDG_CACHE_HOME:-${HOME}/.cache}/archdevel-vm}"
IMAGE_NAME="Arch-Linux-x86_64-cloudimg.qcow2"
DEFAULT_IMAGE_URL="${ARCHDEVEL_VM_IMAGE_URL:-https://geo.mirror.pkgbuild.com/images/latest/${IMAGE_NAME}}"

MEMORY_DEFAULT="${ARCHDEVEL_VM_MEMORY:-2048}"
CPUS_DEFAULT="${ARCHDEVEL_VM_CPUS:-2}"
DISK_SIZE_DEFAULT="${ARCHDEVEL_VM_DISK_SIZE:-12G}"
BOOT_TIMEOUT_DEFAULT="${ARCHDEVEL_VM_BOOT_TIMEOUT:-180}"

usage() {
    cat <<'EOF'
Usage: tests/vm/vm.sh <command> [options]

Manage disposable local QEMU/KVM Arch Linux cloud VMs for testing archdevel.

Commands:
  check                     Check host prerequisites (QEMU, KVM, seed tools, etc.)
  fetch [options]           Download and cache the Arch Linux cloud qcow2 image
      --image-url URL       Override download URL
      --force               Re-download even if already cached
  up [options]              Boot a fresh disposable VM with cloud-init
      --image PATH          Path to base qcow2 image (default: cached Arch cloudimg)
      --memory MB           Guest memory in MB (default: 2048)
      --cpus N              Guest vCPU count (default: 2)
      --port PORT           Localhost SSH forward port (default: auto free port)
      --timeout SEC         SSH boot timeout in seconds (default: 180)
      --gui                 Enable virtual GPU + input devices (defaults RAM to 4096 MB)
      --display BACKEND     GUI backend: auto, gtk, sdl, or vnc (implies --gui)
      --force               Tear down any currently running VM first
  sync [options]            Build archdevel and sync binary + stdlib/ + tests/vm/ into VM
      --release             Build with --release instead of debug
  ssh [cmd...]              Open SSH shell or run a command as root inside the VM
  status                    Show VM running state, PID, SSH port, and console log
  logs [--follow]           Print (or follow) the VM serial console log
  reset                     Destroy and reboot a fresh VM from the same base image
  down                      Gracefully power off and remove VM runtime state
  -h, --help                Show this help message

Environment variables:
  ARCHDEVEL_VM_STATE_DIR    Runtime state dir (default: <repo>/.vm-state)
  ARCHDEVEL_VM_CACHE        Image cache dir (default: ~/.cache/archdevel-vm)
  ARCHDEVEL_VM_IMAGE        Default base qcow2 image path
  ARCHDEVEL_VM_IMAGE_URL    Default cloud image download URL
  ARCHDEVEL_VM_MEMORY       Default guest memory in MB
  ARCHDEVEL_VM_CPUS         Default guest vCPU count
  ARCHDEVEL_VM_DISK_SIZE    Overlay disk size (default: 12G)
  ARCHDEVEL_VM_BOOT_TIMEOUT Default boot timeout in seconds (default: 180)
EOF
}

log() {
    printf '==> %s\n' "$*" >&2
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

detect_seed_tool() {
    if command -v cloud-localds >/dev/null 2>&1; then
        echo "cloud-localds"
    elif command -v xorriso >/dev/null 2>&1; then
        echo "xorriso"
    elif command -v genisoimage >/dev/null 2>&1; then
        echo "genisoimage"
    elif command -v mkisofs >/dev/null 2>&1; then
        echo "mkisofs"
    elif command -v mkfs.vfat >/dev/null 2>&1 && command -v mcopy >/dev/null 2>&1; then
        echo "vfat"
    else
        echo ""
    fi
}

cmd_check() {
    local ok=1
    local missing_qemu=0

    echo "Checking host prerequisites for local VM testing:"
    for tool in qemu-system-x86_64 qemu-img ssh scp ssh-keygen curl python3 cargo; do
        if command -v "${tool}" >/dev/null 2>&1; then
            printf '  [OK]      %s (%s)\n' "${tool}" "$(command -v "${tool}")"
        else
            printf '  [MISSING] %s\n' "${tool}"
            ok=0
            if [[ "${tool}" == "qemu-system-x86_64" || "${tool}" == "qemu-img" ]]; then
                missing_qemu=1
            fi
        fi
    done

    local seed_tool
    seed_tool="$(detect_seed_tool)"
    if [[ -n "${seed_tool}" ]]; then
        printf '  [OK]      cloud-init seed generator (%s)\n' "${seed_tool}"
    else
        printf '  [MISSING] cloud-init seed generator (need one of: cloud-localds, xorriso, genisoimage, mkisofs, or mkfs.vfat + mcopy)\n'
        ok=0
    fi

    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        printf '  [OK]      /dev/kvm (hardware virtualization enabled)\n'
    elif [[ -e /dev/kvm ]]; then
        printf '  [WARN]    /dev/kvm exists but is not read/write for current user (will fall back to slower TCG emulation)\n'
    else
        printf '  [WARN]    /dev/kvm not found (will fall back to slower TCG emulation)\n'
    fi

    if command -v qemu-system-x86_64 >/dev/null 2>&1; then
        local gui_backends=()
        local display_help
        display_help="$(qemu-system-x86_64 -display help 2>/dev/null || true)"
        if grep -qx 'gtk' <<<"${display_help}"; then
            gui_backends+=("gtk")
        fi
        if grep -qx 'sdl' <<<"${display_help}"; then
            gui_backends+=("sdl")
        fi
        if [[ "${#gui_backends[@]}" -gt 0 ]]; then
            printf '  [OK]      GUI display backends (%s)\n' "${gui_backends[*]}"
        else
            printf '  [INFO]    GUI native window backends absent (vm.sh up --gui will fall back to VNC; install qemu-desktop for GTK/SDL)\n'
        fi
    fi

    if [[ "${missing_qemu}" -eq 1 ]]; then
        echo ""
        echo "Hint (Arch/CachyOS): sudo pacman -S qemu-base"
    fi

    if [[ "${ok}" -ne 1 ]]; then
        return 1
    fi
}

is_vm_running() {
    local pid_file="${STATE_DIR}/qemu.pid"
    if [[ ! -f "${pid_file}" ]]; then
        return 1
    fi
    local pid
    pid="$(cat "${pid_file}" 2>/dev/null || true)"
    if [[ -z "${pid}" ]]; then
        return 1
    fi
    kill -0 "${pid}" 2>/dev/null
}

load_meta() {
    local meta_file="${STATE_DIR}/meta.env"
    [[ -f "${meta_file}" ]] || die "no VM metadata found at ${meta_file} (is a VM running?)"
    # shellcheck disable=SC1090
    source "${meta_file}"
}

ssh_base_args() {
    local port="$1"
    local key="$2"
    SSH_ARGS=(
        -i "${key}"
        -p "${port}"
        -o StrictHostKeyChecking=no
        -o UserKnownHostsFile=/dev/null
        -o LogLevel=ERROR
        -o BatchMode=yes
        -o ConnectTimeout=5
    )
}

scp_base_args() {
    local port="$1"
    local key="$2"
    SCP_ARGS=(
        -i "${key}"
        -P "${port}"
        -o StrictHostKeyChecking=no
        -o UserKnownHostsFile=/dev/null
        -o LogLevel=ERROR
        -o BatchMode=yes
        -o ConnectTimeout=5
    )
}

pick_free_port() {
    python3 - <<'PY'
import socket
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
PY
}

build_seed_image() {
    local seed_img="$1"
    local user_data="$2"
    local meta_data="$3"
    local tool
    tool="$(detect_seed_tool)"
    [[ -n "${tool}" ]] || die "no cloud-init seed image tool found (install xorriso, cloud-image-utils, or dosfstools + mtools)"

    rm -f "${seed_img}"
    case "${tool}" in
        cloud-localds)
            cloud-localds "${seed_img}" "${user_data}" "${meta_data}" >/dev/null
            ;;
        xorriso)
            xorriso -as genisoimage \
                -output "${seed_img}" \
                -volid cidata \
                -joliet -rock \
                "${user_data}" "${meta_data}" >/dev/null 2>&1
            ;;
        genisoimage)
            genisoimage \
                -output "${seed_img}" \
                -volid cidata \
                -joliet -rock \
                "${user_data}" "${meta_data}" >/dev/null 2>&1
            ;;
        mkisofs)
            mkisofs \
                -output "${seed_img}" \
                -volid cidata \
                -joliet -rock \
                "${user_data}" "${meta_data}" >/dev/null 2>&1
            ;;
        vfat)
            truncate -s 2M "${seed_img}"
            mkfs.vfat -n CIDATA "${seed_img}" >/dev/null
            mcopy -i "${seed_img}" "${user_data}" ::user-data
            mcopy -i "${seed_img}" "${meta_data}" ::meta-data
            ;;
    esac
}

cmd_fetch() {
    local image_url="${DEFAULT_IMAGE_URL}"
    local force=0
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --image-url)
                [[ "$#" -ge 2 ]] || die "--image-url requires a value"
                image_url="$2"
                shift 2
                ;;
            --force)
                force=1
                shift
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die "unknown fetch option: $1"
                ;;
        esac
    done

    mkdir -p "${CACHE_DIR}"
    local dest="${CACHE_DIR}/${IMAGE_NAME}"
    if [[ -f "${dest}" && "${force}" -eq 0 ]]; then
        log "Using cached base image: ${dest}"
        return 0
    fi

    local part="${dest}.part"
    local sha_file="${CACHE_DIR}/${IMAGE_NAME}.SHA256"
    local sha_url="${image_url}.SHA256"
    rm -f "${part}" "${sha_file}"

    log "Downloading Arch Linux cloud image from ${image_url}..."
    curl -fSL --progress-bar "${image_url}" -o "${part}"

    if curl -fsSL "${sha_url}" -o "${sha_file}"; then
        log "Verifying SHA256 checksum..."
        local expected
        expected="$(awk '{print $1}' "${sha_file}" | head -n 1)"
        local actual
        actual="$(sha256sum "${part}" | awk '{print $1}')"
        if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
            rm -f "${part}" "${sha_file}"
            die "SHA256 verification failed for downloaded image (expected ${expected:-<empty>}, got ${actual})"
        fi
        rm -f "${sha_file}"
    else
        log "Warning: checksum file ${sha_url} unavailable; skipping verification"
        rm -f "${sha_file}"
    fi

    mv -f "${part}" "${dest}"
    log "Cached base image at ${dest}"
}

pick_free_vnc_display() {
    python3 - <<'PY'
import socket
for idx in range(0, 100):
    port = 5900 + idx
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        try:
            s.bind(("127.0.0.1", port))
            print(idx)
            break
        except OSError:
            continue
PY
}

resolve_vga_device() {
    local device_help
    device_help="$(qemu-system-x86_64 -device help 2>/dev/null || true)"
    if grep -q 'name "virtio-vga"' <<<"${device_help}"; then
        echo "virtio-vga"
    elif grep -q 'name "virtio-gpu-pci"' <<<"${device_help}"; then
        echo "virtio-gpu-pci"
    elif grep -q 'name "VGA"' <<<"${device_help}"; then
        echo "VGA"
    else
        die "no supported virtual GPU device found in qemu-system-x86_64 -device help"
    fi
}

resolve_gui_backend() {
    local requested="$1"
    local display_help
    display_help="$(qemu-system-x86_64 -display help 2>/dev/null || true)"
    case "${requested}" in
        auto)
            if grep -qx 'gtk' <<<"${display_help}"; then
                echo "gtk"
            elif grep -qx 'sdl' <<<"${display_help}"; then
                echo "sdl"
            else
                echo "vnc"
            fi
            ;;
        gtk|sdl)
            if ! grep -qx "${requested}" <<<"${display_help}"; then
                die "QEMU display backend '${requested}' is not available (install qemu-desktop on Arch/CachyOS, or use --display vnc)"
            fi
            echo "${requested}"
            ;;
        vnc)
            echo "vnc"
            ;;
        *)
            die "invalid --display backend '${requested}' (expected auto, gtk, sdl, or vnc)"
            ;;
    esac
}

cmd_up() {
    local image_path="${ARCHDEVEL_VM_IMAGE:-}"
    local memory="${MEMORY_DEFAULT}"
    local memory_explicit=0
    local cpus="${CPUS_DEFAULT}"
    local port=""
    local timeout="${BOOT_TIMEOUT_DEFAULT}"
    local gui=0
    local display_req="auto"
    local force=0

    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --image)
                [[ "$#" -ge 2 ]] || die "--image requires a value"
                image_path="$2"
                shift 2
                ;;
            --memory)
                [[ "$#" -ge 2 ]] || die "--memory requires a value"
                memory="$2"
                memory_explicit=1
                shift 2
                ;;
            --cpus)
                [[ "$#" -ge 2 ]] || die "--cpus requires a value"
                cpus="$2"
                shift 2
                ;;
            --port)
                [[ "$#" -ge 2 ]] || die "--port requires a value"
                port="$2"
                shift 2
                ;;
            --timeout)
                [[ "$#" -ge 2 ]] || die "--timeout requires a value"
                timeout="$2"
                shift 2
                ;;
            --gui)
                gui=1
                shift
                ;;
            --display)
                [[ "$#" -ge 2 ]] || die "--display requires a backend (auto|gtk|sdl|vnc)"
                gui=1
                display_req="$2"
                shift 2
                ;;
            --force)
                force=1
                shift
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die "unknown up option: $1"
                ;;
        esac
    done

    if [[ "${gui}" -eq 1 && "${memory_explicit}" -eq 0 && "${memory}" -lt 4096 ]]; then
        memory=4096
    fi

    if is_vm_running; then
        if [[ "${force}" -eq 1 ]]; then
            log "Existing VM is running; tearing it down (--force)..."
            cmd_down
        else
            die "VM is already running (PID $(cat "${STATE_DIR}/qemu.pid")). Use 'down', 'reset', or 'up --force'."
        fi
    fi

    if ! command -v qemu-system-x86_64 >/dev/null 2>&1 || ! command -v qemu-img >/dev/null 2>&1 || [[ -z "$(detect_seed_tool)" ]]; then
        cmd_check || true
        die "missing required VM host prerequisites"
    fi

    if [[ -z "${image_path}" ]]; then
        image_path="${CACHE_DIR}/${IMAGE_NAME}"
        if [[ ! -f "${image_path}" ]]; then
            cmd_fetch
        fi
    fi
    [[ -f "${image_path}" ]] || die "base image not found: ${image_path}"
    image_path="$(realpath "${image_path}")"

    if [[ -z "${port}" ]]; then
        port="$(pick_free_port)"
    fi

    rm -rf "${STATE_DIR}"
    mkdir -p "${STATE_DIR}"
    chmod 0700 "${STATE_DIR}"

    local key_path="${STATE_DIR}/id_ed25519"
    ssh-keygen -q -t ed25519 -N "" -C "archdevel-vm" -f "${key_path}"
    chmod 0600 "${key_path}"
    local pubkey
    pubkey="$(cat "${key_path}.pub")"

    log "Creating COW overlay disk (${DISK_SIZE_DEFAULT}) from ${image_path}..."
    qemu-img create -q -f qcow2 -F qcow2 -b "${image_path}" "${STATE_DIR}/overlay.qcow2" "${DISK_SIZE_DEFAULT}"

    local instance_id="archdevel-vm-$(date +%s)"
    local meta_data="${STATE_DIR}/meta-data"
    local user_data="${STATE_DIR}/user-data"
    cat >"${meta_data}" <<EOF
instance-id: ${instance_id}
local-hostname: archdevel-vm
EOF

    cat >"${user_data}" <<EOF
#cloud-config
disable_root: false
ssh_pwauth: false
users:
  - name: root
    ssh_authorized_keys:
      - ${pubkey}
write_files:
  - path: /etc/ssh/sshd_config.d/99-archdevel-vm.conf
    permissions: '0644'
    content: |
      PermitRootLogin prohibit-password
      PubkeyAuthentication yes
runcmd:
  - systemctl reload-or-restart sshd || true
EOF

    log "Generating cloud-init seed image..."
    build_seed_image "${STATE_DIR}/seed.img" "${user_data}" "${meta_data}"

    local -a accel_args
    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        accel_args=(-enable-kvm -cpu host)
    else
        log "Warning: /dev/kvm unavailable; falling back to TCG software emulation (slow)"
        accel_args=(-cpu max)
    fi

    local gui_backend="none"
    local vga_dev=""
    local vnc_addr=""
    local daemonize=1
    local -a display_args=(-display none)
    local -a extra_hw_args=()

    if [[ "${gui}" -eq 1 ]]; then
        gui_backend="$(resolve_gui_backend "${display_req}")"
        vga_dev="$(resolve_vga_device)"
        if [[ "${vga_dev}" == "VGA" ]]; then
            log "Note: virtio-vga not available in this QEMU build; using standard VGA (install qemu-desktop for virtio-vga)"
        fi
        extra_hw_args=(-device "${vga_dev}" -device qemu-xhci -device usb-tablet -device usb-kbd)
        case "${gui_backend}" in
            gtk|sdl)
                display_args=(-display "${gui_backend}")
                daemonize=0
                ;;
            vnc)
                local vnc_idx
                vnc_idx="$(pick_free_vnc_display)"
                [[ -n "${vnc_idx}" ]] || die "could not find a free VNC port in 5900..5999"
                local vnc_port=$((5900 + vnc_idx))
                vnc_addr="127.0.0.1:${vnc_port}"
                display_args=(-display none -vnc "127.0.0.1:${vnc_idx}")
                if [[ "${display_req}" == "auto" ]]; then
                    log "Note: GTK/SDL display not available in this QEMU build; using VNC at ${vnc_addr} (install qemu-desktop for a native window)"
                fi
                ;;
        esac
    fi

    cat >"${STATE_DIR}/meta.env" <<EOF
SSH_PORT=${port}
BASE_IMAGE=$(printf '%q' "${image_path}")
STATE_DIR=$(printf '%q' "${STATE_DIR}")
GUI_MODE=$(printf '%q' "${gui_backend}")
GPU_DEVICE=$(printf '%q' "${vga_dev}")
VNC_ADDR=$(printf '%q' "${vnc_addr}")
EOF

    local console_log="${STATE_DIR}/console.log"
    local pid_file="${STATE_DIR}/qemu.pid"

    log "Starting QEMU VM (${cpus} vCPU, ${memory} MB RAM, display=${gui_backend}, SSH 127.0.0.1:${port})..."
    local -a qemu_cmd=(
        qemu-system-x86_64
        "${accel_args[@]}"
        -m "${memory}"
        -smp "${cpus}"
        "${display_args[@]}"
        "${extra_hw_args[@]}"
        -serial "file:${console_log}"
        -monitor none
        -drive "file=${STATE_DIR}/overlay.qcow2,if=virtio,format=qcow2"
        -drive "file=${STATE_DIR}/seed.img,if=virtio,format=raw,readonly=on"
        -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${port}-:22"
        -device virtio-net-pci,netdev=net0
    )

    if [[ "${daemonize}" -eq 1 ]]; then
        qemu_cmd+=(-daemonize -pidfile "${pid_file}")
        "${qemu_cmd[@]}"
    else
        "${qemu_cmd[@]}" >/dev/null 2>&1 &
        echo "$!" >"${pid_file}"
        disown "$!" 2>/dev/null || true
    fi

    ssh_base_args "${port}" "${key_path}"
    log "Waiting up to ${timeout}s for SSH on 127.0.0.1:${port}..."
    local deadline=$(( $(date +%s) + timeout ))
    while true; do
        if ! is_vm_running; then
            echo "--- Last 40 lines of ${console_log} ---" >&2
            tail -n 40 "${console_log}" >&2 || true
            die "QEMU process exited unexpectedly during boot"
        fi
        if ssh "${SSH_ARGS[@]}" "root@127.0.0.1" true >/dev/null 2>&1; then
            break
        fi
        if [[ "$(date +%s)" -ge "${deadline}" ]]; then
            echo "--- Last 40 lines of ${console_log} ---" >&2
            tail -n 40 "${console_log}" >&2 || true
            die "timed out waiting for SSH after ${timeout}s"
        fi
        sleep 2
    done

    log "SSH ready; waiting for cloud-init to complete..."
    ssh "${SSH_ARGS[@]}" "root@127.0.0.1" 'cloud-init status --wait >/dev/null 2>&1 || true'
    log "VM is ready (PID $(cat "${pid_file}"), SSH port ${port})"
}

cmd_sync() {
    local profile="debug"
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --release)
                profile="release"
                shift
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die "unknown sync option: $1"
                ;;
        esac
    done

    is_vm_running || die "VM is not running (run 'tests/vm/vm.sh up' first)"
    load_meta
    local key_path="${STATE_DIR}/id_ed25519"
    ssh_base_args "${SSH_PORT}" "${key_path}"
    scp_base_args "${SSH_PORT}" "${key_path}"

    log "Building archdevel (${profile})..."
    if [[ "${profile}" == "release" ]]; then
        (cd "${REPO_ROOT}" && cargo build --locked --release)
    else
        (cd "${REPO_ROOT}" && cargo build --locked)
    fi

    local bin_path="${REPO_ROOT}/target/${profile}/archdevel"
    [[ -x "${bin_path}" ]] || die "built binary not found: ${bin_path}"

    log "Uploading binary to /usr/local/bin/archdevel..."
    scp "${SCP_ARGS[@]}" "${bin_path}" "root@127.0.0.1:/usr/local/bin/archdevel.new"
    ssh "${SSH_ARGS[@]}" "root@127.0.0.1" "chmod 0755 /usr/local/bin/archdevel.new && mv -f /usr/local/bin/archdevel.new /usr/local/bin/archdevel"

    local sync_paths=()
    for candidate_path in configs examples scripts stdlib tests/vm/fixtures tests/vm/guest; do
        if [[ -e "${REPO_ROOT}/${candidate_path}" ]]; then
            sync_paths+=("${candidate_path}")
        fi
    done
    log "Syncing ${sync_paths[*]} to /opt/archdevel-test/..."
    tar -C "${REPO_ROOT}" -cf - "${sync_paths[@]}" \
        | ssh "${SSH_ARGS[@]}" "root@127.0.0.1" "rm -rf /opt/archdevel-test && mkdir -p /opt/archdevel-test && tar -xf - -C /opt/archdevel-test && if [ -f /opt/archdevel-test/tests/vm/guest/run_suite.sh ]; then chmod +x /opt/archdevel-test/tests/vm/guest/run_suite.sh; fi && if [ -d /opt/archdevel-test/scripts ]; then chmod +x /opt/archdevel-test/scripts/*.sh; fi"
    log "Sync complete."
}

cmd_ssh() {
    is_vm_running || die "VM is not running"
    load_meta
    local key_path="${STATE_DIR}/id_ed25519"
    ssh_base_args "${SSH_PORT}" "${key_path}"
    exec ssh "${SSH_ARGS[@]}" "root@127.0.0.1" "$@"
}

cmd_status() {
    if is_vm_running; then
        load_meta
        local pid
        pid="$(cat "${STATE_DIR}/qemu.pid")"
        echo "status:  running"
        echo "pid:     ${pid}"
        echo "ssh:     root@127.0.0.1:${SSH_PORT}"
        echo "display: ${GUI_MODE:-none}"
        if [[ -n "${GPU_DEVICE:-}" ]]; then
            echo "gpu:     ${GPU_DEVICE}"
        fi
        if [[ -n "${VNC_ADDR:-}" ]]; then
            echo "vnc:     ${VNC_ADDR}"
        fi
        echo "image:   ${BASE_IMAGE}"
        echo "console: ${STATE_DIR}/console.log"
    else
        echo "status:  stopped"
        if [[ -d "${STATE_DIR}" ]]; then
            echo "state:   ${STATE_DIR} (stale)"
        fi
    fi
}

cmd_logs() {
    local console_log="${STATE_DIR}/console.log"
    [[ -f "${console_log}" ]] || die "console log not found: ${console_log}"
    if [[ "${1:-}" == "--follow" || "${1:-}" == "-f" ]]; then
        tail -f "${console_log}"
    else
        cat "${console_log}"
    fi
}

cmd_down() {
    local pid_file="${STATE_DIR}/qemu.pid"
    if [[ -f "${pid_file}" ]]; then
        local pid
        pid="$(cat "${pid_file}" 2>/dev/null || true)"
        if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
            if [[ -f "${STATE_DIR}/meta.env" && -f "${STATE_DIR}/id_ed25519" ]]; then
                # shellcheck disable=SC1090
                source "${STATE_DIR}/meta.env"
                ssh_base_args "${SSH_PORT}" "${STATE_DIR}/id_ed25519"
                log "Sending graceful poweroff to VM (PID ${pid})..."
                ssh "${SSH_ARGS[@]}" -o ConnectTimeout=2 "root@127.0.0.1" "poweroff" >/dev/null 2>&1 || true
            fi
            for _ in $(seq 1 10); do
                if ! kill -0 "${pid}" 2>/dev/null; then
                    break
                fi
                sleep 1
            done
            if kill -0 "${pid}" 2>/dev/null; then
                log "Stopping QEMU process ${pid} (SIGTERM)..."
                kill -TERM "${pid}" 2>/dev/null || true
                sleep 2
            fi
            if kill -0 "${pid}" 2>/dev/null; then
                log "Killing QEMU process ${pid} (SIGKILL)..."
                kill -KILL "${pid}" 2>/dev/null || true
            fi
        fi
    fi
    rm -rf "${STATE_DIR}"
    log "VM stopped and state removed."
}

cmd_reset() {
    local prev_image=""
    if [[ -f "${STATE_DIR}/meta.env" ]]; then
        # shellcheck disable=SC1090
        source "${STATE_DIR}/meta.env"
        prev_image="${BASE_IMAGE:-}"
    fi
    cmd_down
    if [[ -n "${prev_image}" ]]; then
        cmd_up --image "${prev_image}" "$@"
    else
        cmd_up "$@"
    fi
}

main() {
    local cmd="${1:-}"
    if [[ -z "${cmd}" ]]; then
        usage
        exit 1
    fi
    shift || true

    case "${cmd}" in
        check) cmd_check "$@" ;;
        fetch) cmd_fetch "$@" ;;
        up) cmd_up "$@" ;;
        sync) cmd_sync "$@" ;;
        ssh) cmd_ssh "$@" ;;
        status) cmd_status "$@" ;;
        logs) cmd_logs "$@" ;;
        reset) cmd_reset "$@" ;;
        down) cmd_down "$@" ;;
        -h|--help|help) usage ;;
        *)
            usage >&2
            die "unknown command: ${cmd}"
            ;;
    esac
}

main "$@"
