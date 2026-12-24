#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOSITORY_ROOT="$(cd "${SCRIPT_DIRECTORY}/../.." && pwd)"

PERSISTENT_VM_ROOT="${ARCHDEVEL_PERSISTENT_VM_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/archdevel-vms}"
IMAGE_CACHE_DIRECTORY="${ARCHDEVEL_VM_CACHE:-${XDG_CACHE_HOME:-${HOME}/.cache}/archdevel-vm}"
IMAGE_FILENAME="Arch-Linux-x86_64-cloudimg.qcow2"

DEFAULT_VM_NAME="main"
DEFAULT_DISK_SIZE="30G"
DEFAULT_MEMORY_MB="4096"
DEFAULT_CPU_COUNT="2"
DEFAULT_SSH_PORT="2222"
DEFAULT_BOOT_TIMEOUT_SECONDS="180"


usage() {
    cat <<'EOF'
Usage: tests/vm/persistent.sh <command> [options]

Create and manage permanent, standalone QEMU/KVM Arch Linux VMs initialized from
the same cached Arch Linux cloud image used by the disposable test suite.

Persistent VMs are stored outside the repository under:
  ~/.local/share/archdevel-vms/<name>/

Commands:
  create [options]          Create a new standalone persistent VM disk and config
      --name NAME           VM name (default: main)
      --image PATH          Source qcow2 image (default: cached Arch cloudimg)
      --disk SIZE           Virtual disk size (default: 30G)
      --memory MB           Default RAM in MB (default: 4096)
      --cpus N              Default vCPU count (default: 2)
      --port PORT           Default localhost SSH forward port (default: 2222 or auto)
      --gui                 Default to graphical display mode
      --display BACKEND     Default GUI backend: auto, gtk, sdl, or vnc (implies --gui)
  start [options]           Boot an existing persistent VM (keeps all disk changes)
      --name NAME           VM name (default: main)
      --gui                 Override to graphical mode for this boot
      --headless            Override to headless mode for this boot
      --display BACKEND     GUI backend: auto, gtk, sdl, or vnc (implies --gui)
      --memory MB           Override RAM for this boot
      --cpus N              Override vCPU count for this boot
      --port PORT           Override SSH port for this boot
      --timeout SEC         SSH boot timeout in seconds (default: 180)
  stop [--name NAME]        Gracefully power off the VM (preserves disk and keys)
  sync [options]            Build archdevel and upload binary + stdlib/ + tests/vm/ (and optional configs/examples)
      --name NAME           VM name (default: main)
      --release             Build with --release instead of debug
  ssh [options] [-- cmd...] Open SSH shell or run a command as root inside the VM
      --name NAME           VM name (default: main)
  status [--name NAME]      Show running state, disk usage, SSH port, and hardware
  logs [--name NAME] [-f]   Print or follow the VM serial console log
  snapshot [options] <act>  Manage internal qcow2 snapshots (VM must be stopped to mutate)
      --name NAME           VM name (default: main)
      create SNAP           Create snapshot SNAP
      list                  List snapshots
      restore SNAP          Restore disk to snapshot SNAP
      delete SNAP           Delete snapshot SNAP
  list                      List all persistent VMs
  destroy [options]         Delete a persistent VM permanently
      --name NAME           VM name (default: main)
      --yes                 Confirm permanent deletion
  -h, --help                Show this help message

Environment variables:
  ARCHDEVEL_PERSISTENT_VM_DIR  Override persistent VM root directory
  ARCHDEVEL_VM_CACHE           Override base image cache directory
EOF
}


log_message() {
    printf '==> %s\n' "$*" >&2
}


die_with_error() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}


validate_vm_name() {
    local candidate_name="$1"
    if [[ -z "${candidate_name}" ]]; then
        die_with_error "VM name cannot be empty"
    fi
    if [[ ! "${candidate_name}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        die_with_error "invalid VM name '${candidate_name}' (use letters, digits, '.', '_', or '-')"
    fi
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


build_seed_image() {
    local seed_image_path="$1"
    local user_data_path="$2"
    local meta_data_path="$3"
    local seed_tool
    seed_tool="$(detect_seed_tool)"
    [[ -n "${seed_tool}" ]] || die_with_error "no cloud-init seed image tool found (install xorriso, cloud-image-utils, or dosfstools + mtools)"

    rm -f "${seed_image_path}"
    case "${seed_tool}" in
        cloud-localds)
            cloud-localds "${seed_image_path}" "${user_data_path}" "${meta_data_path}" >/dev/null
            ;;
        xorriso)
            xorriso -as genisoimage \
                -output "${seed_image_path}" \
                -volid cidata \
                -joliet -rock \
                "${user_data_path}" "${meta_data_path}" >/dev/null 2>&1
            ;;
        genisoimage)
            genisoimage \
                -output "${seed_image_path}" \
                -volid cidata \
                -joliet -rock \
                "${user_data_path}" "${meta_data_path}" >/dev/null 2>&1
            ;;
        mkisofs)
            mkisofs \
                -output "${seed_image_path}" \
                -volid cidata \
                -joliet -rock \
                "${user_data_path}" "${meta_data_path}" >/dev/null 2>&1
            ;;
        vfat)
            truncate -s 2M "${seed_image_path}"
            mkfs.vfat -n CIDATA "${seed_image_path}" >/dev/null
            mcopy -i "${seed_image_path}" "${user_data_path}" ::user-data
            mcopy -i "${seed_image_path}" "${meta_data_path}" ::meta-data
            ;;
    esac
}


check_host_prerequisites() {
    local required_tool
    for required_tool in qemu-system-x86_64 qemu-img ssh scp ssh-keygen python3; do
        if ! command -v "${required_tool}" >/dev/null 2>&1; then
            die_with_error "missing required host tool: ${required_tool}"
        fi
    done
    if [[ -z "$(detect_seed_tool)" ]]; then
        die_with_error "missing cloud-init seed generator (install xorriso, cloud-image-utils, or dosfstools + mtools)"
    fi
}


is_tcp_port_available() {
    local candidate_port="$1"
    python3 - "${candidate_port}" <<'PY'
import socket
import sys

port = int(sys.argv[1])
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe_socket:
    try:
        probe_socket.bind(("127.0.0.1", port))
    except OSError:
        sys.exit(1)
PY
}


pick_free_tcp_port() {
    python3 - <<'PY'
import socket

with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe_socket:
    probe_socket.bind(("127.0.0.1", 0))
    print(probe_socket.getsockname()[1])
PY
}


pick_free_vnc_display() {
    python3 - <<'PY'
import socket

for display_index in range(0, 100):
    candidate_port = 5900 + display_index
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe_socket:
        try:
            probe_socket.bind(("127.0.0.1", candidate_port))
            print(display_index)
            break
        except OSError:
            continue
PY
}


resolve_vga_device() {
    local device_help_output
    device_help_output="$(qemu-system-x86_64 -device help 2>/dev/null || true)"
    if grep -q 'name "virtio-vga"' <<<"${device_help_output}"; then
        echo "virtio-vga"
    elif grep -q 'name "virtio-gpu-pci"' <<<"${device_help_output}"; then
        echo "virtio-gpu-pci"
    elif grep -q 'name "VGA"' <<<"${device_help_output}"; then
        echo "VGA"
    else
        die_with_error "no supported virtual GPU device found in qemu-system-x86_64 -device help"
    fi
}


resolve_gui_backend() {
    local requested_backend="$1"
    local display_help_output
    display_help_output="$(qemu-system-x86_64 -display help 2>/dev/null || true)"
    case "${requested_backend}" in
        auto)
            if grep -qx 'gtk' <<<"${display_help_output}"; then
                echo "gtk"
            elif grep -qx 'sdl' <<<"${display_help_output}"; then
                echo "sdl"
            else
                echo "vnc"
            fi
            ;;
        gtk|sdl)
            if ! grep -qx "${requested_backend}" <<<"${display_help_output}"; then
                die_with_error "QEMU display backend '${requested_backend}' is not available (install qemu-desktop on Arch/CachyOS, or use --display vnc)"
            fi
            echo "${requested_backend}"
            ;;
        vnc)
            echo "vnc"
            ;;
        *)
            die_with_error "invalid --display backend '${requested_backend}' (expected auto, gtk, sdl, or vnc)"
            ;;
    esac
}


get_vm_directory() {
    local vm_name="$1"
    validate_vm_name "${vm_name}"
    printf '%s/%s\n' "${PERSISTENT_VM_ROOT}" "${vm_name}"
}


is_vm_running() {
    local vm_directory="$1"
    local pid_file_path="${vm_directory}/qemu.pid"
    if [[ ! -f "${pid_file_path}" ]]; then
        return 1
    fi
    local process_id
    process_id="$(cat "${pid_file_path}" 2>/dev/null || true)"
    if [[ -z "${process_id}" ]]; then
        return 1
    fi
    kill -0 "${process_id}" 2>/dev/null
}


load_vm_config() {
    local vm_directory="$1"
    local config_file_path="${vm_directory}/config.env"
    [[ -f "${config_file_path}" ]] || die_with_error "persistent VM config not found: ${config_file_path}"
    # shellcheck disable=SC1090
    source "${config_file_path}"
}


load_vm_runtime() {
    local vm_directory="$1"
    local runtime_file_path="${vm_directory}/runtime.env"
    [[ -f "${runtime_file_path}" ]] || die_with_error "persistent VM runtime info not found: ${runtime_file_path} (is the VM running?)"
    # shellcheck disable=SC1090
    source "${runtime_file_path}"
}


build_ssh_args() {
    local target_port="$1"
    local private_key_path="$2"
    SSH_ARGS=(
        -i "${private_key_path}"
        -p "${target_port}"
        -o StrictHostKeyChecking=no
        -o UserKnownHostsFile=/dev/null
        -o LogLevel=ERROR
        -o BatchMode=yes
        -o ConnectTimeout=5
    )
}


build_scp_args() {
    local target_port="$1"
    local private_key_path="$2"
    SCP_ARGS=(
        -i "${private_key_path}"
        -P "${target_port}"
        -o StrictHostKeyChecking=no
        -o UserKnownHostsFile=/dev/null
        -o LogLevel=ERROR
        -o BatchMode=yes
        -o ConnectTimeout=5
    )
}


command_create() {
    local vm_name="${DEFAULT_VM_NAME}"
    local source_image_path=""
    local disk_size="${DEFAULT_DISK_SIZE}"
    local memory_mb="${DEFAULT_MEMORY_MB}"
    local cpu_count="${DEFAULT_CPU_COUNT}"
    local ssh_port=""
    local gui_enabled=0
    local display_request="auto"

    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            --image)
                [[ "$#" -ge 2 ]] || die_with_error "--image requires a path"
                source_image_path="$2"
                shift 2
                ;;
            --disk)
                [[ "$#" -ge 2 ]] || die_with_error "--disk requires a size (e.g. 30G)"
                disk_size="$2"
                shift 2
                ;;
            --memory)
                [[ "$#" -ge 2 ]] || die_with_error "--memory requires MB"
                memory_mb="$2"
                shift 2
                ;;
            --cpus)
                [[ "$#" -ge 2 ]] || die_with_error "--cpus requires a count"
                cpu_count="$2"
                shift 2
                ;;
            --port)
                [[ "$#" -ge 2 ]] || die_with_error "--port requires a port number"
                ssh_port="$2"
                shift 2
                ;;
            --gui)
                gui_enabled=1
                shift
                ;;
            --display)
                [[ "$#" -ge 2 ]] || die_with_error "--display requires auto, gtk, sdl, or vnc"
                gui_enabled=1
                display_request="$2"
                shift 2
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die_with_error "unknown create option: $1"
                ;;
        esac
    done

    check_host_prerequisites
    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    if [[ -e "${vm_directory}" ]]; then
        die_with_error "persistent VM '${vm_name}' already exists at ${vm_directory} (refusing to overwrite)"
    fi

    if [[ -z "${source_image_path}" ]]; then
        source_image_path="${IMAGE_CACHE_DIRECTORY}/${IMAGE_FILENAME}"
        if [[ ! -f "${source_image_path}" ]]; then
            log_message "Cached Arch cloud image missing; fetching via tests/vm/vm.sh fetch..."
            "${SCRIPT_DIRECTORY}/vm.sh" fetch
        fi
    fi
    [[ -f "${source_image_path}" ]] || die_with_error "source image not found: ${source_image_path}"
    source_image_path="$(realpath "${source_image_path}")"

    if [[ -z "${ssh_port}" ]]; then
        if is_tcp_port_available "${DEFAULT_SSH_PORT}"; then
            ssh_port="${DEFAULT_SSH_PORT}"
        else
            ssh_port="$(pick_free_tcp_port)"
        fi
    fi

    mkdir -p "${vm_directory}"
    chmod 0700 "${vm_directory}"

    local private_key_path="${vm_directory}/id_ed25519"
    ssh-keygen -q -t ed25519 -N "" -C "archdevel-persistent-${vm_name}" -f "${private_key_path}"
    chmod 0600 "${private_key_path}"
    local public_key_text
    public_key_text="$(cat "${private_key_path}.pub")"

    log_message "Converting base image into standalone disk (${vm_directory}/disk.qcow2)..."
    qemu-img convert -f qcow2 -O qcow2 "${source_image_path}" "${vm_directory}/disk.qcow2"
    log_message "Resizing standalone disk to ${disk_size}..."
    qemu-img resize "${vm_directory}/disk.qcow2" "${disk_size}"

    local meta_data_path="${vm_directory}/meta-data"
    local user_data_path="${vm_directory}/user-data"
    cat >"${meta_data_path}" <<EOF
instance-id: archdevel-persistent-${vm_name}
local-hostname: archdevel-${vm_name}
EOF

    cat >"${user_data_path}" <<EOF
#cloud-config
disable_root: false
ssh_pwauth: false
users:
  - name: root
    ssh_authorized_keys:
      - ${public_key_text}
write_files:
  - path: /etc/ssh/sshd_config.d/99-archdevel-vm.conf
    permissions: '0644'
    content: |
      PermitRootLogin prohibit-password
      PubkeyAuthentication yes
runcmd:
  - systemctl reload-or-restart sshd || true
EOF

    log_message "Generating cloud-init seed image..."
    build_seed_image "${vm_directory}/seed.img" "${user_data_path}" "${meta_data_path}"

    cat >"${vm_directory}/config.env" <<EOF
VM_NAME=$(printf '%q' "${vm_name}")
DISK_SIZE=$(printf '%q' "${disk_size}")
MEMORY_MB=$(printf '%q' "${memory_mb}")
CPU_COUNT=$(printf '%q' "${cpu_count}")
SSH_PORT=$(printf '%q' "${ssh_port}")
GUI_ENABLED=$(printf '%q' "${gui_enabled}")
DISPLAY_REQUEST=$(printf '%q' "${display_request}")
SOURCE_IMAGE=$(printf '%q' "${source_image_path}")
EOF

    log_message "Created persistent VM '${vm_name}' at ${vm_directory}"
    echo "  disk: ${vm_directory}/disk.qcow2 (${disk_size}, standalone)"
    echo "  ssh:  root@127.0.0.1:${ssh_port}"
    echo "  ram:  ${memory_mb} MB, cpus: ${cpu_count}"
    echo ""
    echo "Start it with:"
    if [[ "${vm_name}" == "${DEFAULT_VM_NAME}" ]]; then
        echo "  ./tests/vm/persistent.sh start"
    else
        echo "  ./tests/vm/persistent.sh start --name ${vm_name}"
    fi
}


command_start() {
    local vm_name="${DEFAULT_VM_NAME}"
    local gui_override=""
    local display_override=""
    local memory_override=""
    local cpu_override=""
    local port_override=""
    local boot_timeout_seconds="${DEFAULT_BOOT_TIMEOUT_SECONDS}"

    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            --gui)
                gui_override="1"
                shift
                ;;
            --headless)
                gui_override="0"
                shift
                ;;
            --display)
                [[ "$#" -ge 2 ]] || die_with_error "--display requires auto, gtk, sdl, or vnc"
                gui_override="1"
                display_override="$2"
                shift 2
                ;;
            --memory)
                [[ "$#" -ge 2 ]] || die_with_error "--memory requires MB"
                memory_override="$2"
                shift 2
                ;;
            --cpus)
                [[ "$#" -ge 2 ]] || die_with_error "--cpus requires a count"
                cpu_override="$2"
                shift 2
                ;;
            --port)
                [[ "$#" -ge 2 ]] || die_with_error "--port requires a port number"
                port_override="$2"
                shift 2
                ;;
            --timeout)
                [[ "$#" -ge 2 ]] || die_with_error "--timeout requires seconds"
                boot_timeout_seconds="$2"
                shift 2
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die_with_error "unknown start option: $1"
                ;;
        esac
    done

    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    load_vm_config "${vm_directory}"
    [[ -f "${vm_directory}/disk.qcow2" ]] || die_with_error "persistent disk not found: ${vm_directory}/disk.qcow2"

    if is_vm_running "${vm_directory}"; then
        die_with_error "persistent VM '${vm_name}' is already running (PID $(cat "${vm_directory}/qemu.pid"))"
    fi

    local active_memory_mb="${memory_override:-${MEMORY_MB}}"
    local active_cpu_count="${cpu_override:-${CPU_COUNT}}"
    local active_ssh_port="${port_override:-${SSH_PORT}}"
    local active_gui_enabled="${gui_override:-${GUI_ENABLED}}"
    local active_display_request="${display_override:-${DISPLAY_REQUEST}}"

    if ! is_tcp_port_available "${active_ssh_port}"; then
        die_with_error "SSH port 127.0.0.1:${active_ssh_port} is already in use (pass --port to choose another)"
    fi

    local -a acceleration_args
    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        acceleration_args=(-enable-kvm -cpu host)
    else
        log_message "Warning: /dev/kvm unavailable; falling back to TCG software emulation (slow)"
        acceleration_args=(-cpu max)
    fi

    local gui_backend="none"
    local gpu_device=""
    local vnc_address=""
    local should_daemonize=1
    local -a display_args=(-display none)
    local -a extra_hardware_args=()

    if [[ "${active_gui_enabled}" -eq 1 ]]; then
        gui_backend="$(resolve_gui_backend "${active_display_request}")"
        gpu_device="$(resolve_vga_device)"
        extra_hardware_args=(-device "${gpu_device}" -device qemu-xhci -device usb-tablet -device usb-kbd)
        case "${gui_backend}" in
            gtk|sdl)
                display_args=(-display "${gui_backend}")
                should_daemonize=0
                ;;
            vnc)
                local vnc_display_index
                vnc_display_index="$(pick_free_vnc_display)"
                [[ -n "${vnc_display_index}" ]] || die_with_error "could not find a free VNC port in 5900..5999"
                local vnc_port=$((5900 + vnc_display_index))
                vnc_address="127.0.0.1:${vnc_port}"
                display_args=(-display none -vnc "127.0.0.1:${vnc_display_index}")
                log_message "VNC display listening on ${vnc_address}"
                ;;
        esac
    fi

    cat >"${vm_directory}/runtime.env" <<EOF
SSH_PORT=${active_ssh_port}
MEMORY_MB=${active_memory_mb}
CPU_COUNT=${active_cpu_count}
GUI_MODE=$(printf '%q' "${gui_backend}")
GPU_DEVICE=$(printf '%q' "${gpu_device}")
VNC_ADDR=$(printf '%q' "${vnc_address}")
EOF

    local console_log_path="${vm_directory}/console.log"
    local pid_file_path="${vm_directory}/qemu.pid"
    local private_key_path="${vm_directory}/id_ed25519"

    log_message "Starting persistent VM '${vm_name}' (${active_cpu_count} vCPU, ${active_memory_mb} MB RAM, display=${gui_backend}, SSH 127.0.0.1:${active_ssh_port})..."
    local -a qemu_command=(
        qemu-system-x86_64
        "${acceleration_args[@]}"
        -m "${active_memory_mb}"
        -smp "${active_cpu_count}"
        "${display_args[@]}"
        "${extra_hardware_args[@]}"
        -serial "file:${console_log_path}"
        -monitor none
        -drive "file=${vm_directory}/disk.qcow2,if=virtio,format=qcow2"
        -drive "file=${vm_directory}/seed.img,if=virtio,format=raw,readonly=on"
        -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${active_ssh_port}-:22"
        -device virtio-net-pci,netdev=net0
    )

    if [[ "${should_daemonize}" -eq 1 ]]; then
        qemu_command+=(-daemonize -pidfile "${pid_file_path}")
        "${qemu_command[@]}"
    else
        "${qemu_command[@]}" >/dev/null 2>&1 &
        echo "$!" >"${pid_file_path}"
        disown "$!" 2>/dev/null || true
    fi

    build_ssh_args "${active_ssh_port}" "${private_key_path}"
    log_message "Waiting up to ${boot_timeout_seconds}s for SSH on 127.0.0.1:${active_ssh_port}..."
    local deadline_timestamp=$(( $(date +%s) + boot_timeout_seconds ))
    while true; do
        if ! is_vm_running "${vm_directory}"; then
            echo "--- Last 40 lines of ${console_log_path} ---" >&2
            tail -n 40 "${console_log_path}" >&2 || true
            rm -f "${pid_file_path}" "${vm_directory}/runtime.env"
            die_with_error "QEMU process exited unexpectedly during boot"
        fi
        if ssh "${SSH_ARGS[@]}" "root@127.0.0.1" true >/dev/null 2>&1; then
            break
        fi
        if [[ "$(date +%s)" -ge "${deadline_timestamp}" ]]; then
            echo "--- Last 40 lines of ${console_log_path} ---" >&2
            tail -n 40 "${console_log_path}" >&2 || true
            die_with_error "timed out waiting for SSH after ${boot_timeout_seconds}s"
        fi
        sleep 2
    done

    ssh "${SSH_ARGS[@]}" "root@127.0.0.1" 'cloud-init status --wait >/dev/null 2>&1 || true'
    log_message "Persistent VM '${vm_name}' is ready (PID $(cat "${pid_file_path}"), SSH 127.0.0.1:${active_ssh_port})"
}


stop_vm_directory() {
    local vm_directory="$1"
    local pid_file_path="${vm_directory}/qemu.pid"
    if [[ -f "${pid_file_path}" ]]; then
        local process_id
        process_id="$(cat "${pid_file_path}" 2>/dev/null || true)"
        if [[ -n "${process_id}" ]] && kill -0 "${process_id}" 2>/dev/null; then
            if [[ -f "${vm_directory}/runtime.env" && -f "${vm_directory}/id_ed25519" ]]; then
                # shellcheck disable=SC1090
                source "${vm_directory}/runtime.env"
                build_ssh_args "${SSH_PORT}" "${vm_directory}/id_ed25519"
                log_message "Sending graceful poweroff to VM (PID ${process_id})..."
                ssh "${SSH_ARGS[@]}" -o ConnectTimeout=2 "root@127.0.0.1" "poweroff" >/dev/null 2>&1 || true
            fi
            for _ in $(seq 1 20); do
                if ! kill -0 "${process_id}" 2>/dev/null; then
                    break
                fi
                sleep 1
            done
            if kill -0 "${process_id}" 2>/dev/null; then
                log_message "Stopping QEMU process ${process_id} (SIGTERM)..."
                kill -TERM "${process_id}" 2>/dev/null || true
                sleep 3
            fi
            if kill -0 "${process_id}" 2>/dev/null; then
                log_message "Killing QEMU process ${process_id} (SIGKILL)..."
                kill -KILL "${process_id}" 2>/dev/null || true
            fi
        fi
    fi
    rm -f "${pid_file_path}" "${vm_directory}/runtime.env"
}


command_stop() {
    local vm_name="${DEFAULT_VM_NAME}"
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die_with_error "unknown stop option: $1"
                ;;
        esac
    done

    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    [[ -d "${vm_directory}" ]] || die_with_error "persistent VM '${vm_name}' not found at ${vm_directory}"
    stop_vm_directory "${vm_directory}"
    log_message "Persistent VM '${vm_name}' stopped (disk preserved at ${vm_directory}/disk.qcow2)."
}


command_sync() {
    local vm_name="${DEFAULT_VM_NAME}"
    local build_profile="debug"
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            --release)
                build_profile="release"
                shift
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die_with_error "unknown sync option: $1"
                ;;
        esac
    done

    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    is_vm_running "${vm_directory}" || die_with_error "persistent VM '${vm_name}' is not running"
    load_vm_runtime "${vm_directory}"

    local private_key_path="${vm_directory}/id_ed25519"
    build_ssh_args "${SSH_PORT}" "${private_key_path}"
    build_scp_args "${SSH_PORT}" "${private_key_path}"

    log_message "Building archdevel (${build_profile})..."
    if [[ "${build_profile}" == "release" ]]; then
        (cd "${REPOSITORY_ROOT}" && cargo build --locked --release)
    else
        (cd "${REPOSITORY_ROOT}" && cargo build --locked)
    fi

    local binary_path="${REPOSITORY_ROOT}/target/${build_profile}/archdevel"
    [[ -x "${binary_path}" ]] || die_with_error "built binary not found: ${binary_path}"

    log_message "Uploading binary to /usr/local/bin/archdevel..."
    scp "${SCP_ARGS[@]}" "${binary_path}" "root@127.0.0.1:/usr/local/bin/archdevel.new"
    ssh "${SSH_ARGS[@]}" "root@127.0.0.1" "chmod 0755 /usr/local/bin/archdevel.new && mv -f /usr/local/bin/archdevel.new /usr/local/bin/archdevel"

    local sync_paths=()
    for candidate_path in configs examples scripts stdlib tests/vm/fixtures tests/vm/guest; do
        if [[ -e "${REPOSITORY_ROOT}/${candidate_path}" ]]; then
            sync_paths+=("${candidate_path}")
        fi
    done
    log_message "Syncing ${sync_paths[*]} to /opt/archdevel/..."
    tar -C "${REPOSITORY_ROOT}" -cf - "${sync_paths[@]}" \
        | ssh "${SSH_ARGS[@]}" "root@127.0.0.1" "mkdir -p /opt/archdevel && tar -xf - -C /opt/archdevel && if [ -f /opt/archdevel/tests/vm/guest/run_suite.sh ]; then chmod +x /opt/archdevel/tests/vm/guest/run_suite.sh; fi && if [ -d /opt/archdevel/scripts ]; then chmod +x /opt/archdevel/scripts/*.sh; fi"
    log_message "Sync complete."
}


command_ssh() {
    local vm_name="${DEFAULT_VM_NAME}"
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            --)
                shift
                break
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                break
                ;;
        esac
    done

    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    is_vm_running "${vm_directory}" || die_with_error "persistent VM '${vm_name}' is not running"
    load_vm_runtime "${vm_directory}"
    build_ssh_args "${SSH_PORT}" "${vm_directory}/id_ed25519"
    exec ssh "${SSH_ARGS[@]}" "root@127.0.0.1" "$@"
}


command_status() {
    local vm_name="${DEFAULT_VM_NAME}"
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die_with_error "unknown status option: $1"
                ;;
        esac
    done

    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    load_vm_config "${vm_directory}"

    local disk_usage="missing"
    if [[ -f "${vm_directory}/disk.qcow2" ]]; then
        disk_usage="$(du -h "${vm_directory}/disk.qcow2" | awk '{print $1}')"
    fi

    echo "name:    ${VM_NAME}"
    echo "dir:     ${vm_directory}"
    echo "disk:    ${vm_directory}/disk.qcow2 (${disk_usage} used / ${DISK_SIZE} virtual)"
    if is_vm_running "${vm_directory}"; then
        load_vm_runtime "${vm_directory}"
        echo "status:  running (PID $(cat "${vm_directory}/qemu.pid"))"
        echo "ssh:     root@127.0.0.1:${SSH_PORT}"
        echo "memory:  ${MEMORY_MB} MB, cpus: ${CPU_COUNT}"
        echo "display: ${GUI_MODE:-none}"
        if [[ -n "${GPU_DEVICE:-}" ]]; then
            echo "gpu:     ${GPU_DEVICE}"
        fi
        if [[ -n "${VNC_ADDR:-}" ]]; then
            echo "vnc:     ${VNC_ADDR}"
        fi
    else
        echo "status:  stopped"
        echo "ssh:     root@127.0.0.1:${SSH_PORT} (default)"
        echo "memory:  ${MEMORY_MB} MB, cpus: ${CPU_COUNT}"
    fi
    echo "console: ${vm_directory}/console.log"
}


command_logs() {
    local vm_name="${DEFAULT_VM_NAME}"
    local follow_mode=0
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            --follow|-f)
                follow_mode=1
                shift
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die_with_error "unknown logs option: $1"
                ;;
        esac
    done

    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    local console_log_path="${vm_directory}/console.log"
    [[ -f "${console_log_path}" ]] || die_with_error "console log not found: ${console_log_path}"
    if [[ "${follow_mode}" -eq 1 ]]; then
        tail -f "${console_log_path}"
    else
        cat "${console_log_path}"
    fi
}


command_snapshot() {
    local vm_name="${DEFAULT_VM_NAME}"
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                break
                ;;
        esac
    done

    local snapshot_action="${1:-}"
    shift || true
    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    local disk_image_path="${vm_directory}/disk.qcow2"
    [[ -f "${disk_image_path}" ]] || die_with_error "persistent disk not found: ${disk_image_path}"

    case "${snapshot_action}" in
        list)
            qemu-img snapshot -l "${disk_image_path}"
            ;;
        create)
            local snapshot_name="${1:-}"
            [[ -n "${snapshot_name}" ]] || die_with_error "snapshot create requires a snapshot name"
            if is_vm_running "${vm_directory}"; then
                die_with_error "stop VM '${vm_name}' before creating a snapshot"
            fi
            qemu-img snapshot -c "${snapshot_name}" "${disk_image_path}"
            log_message "Created snapshot '${snapshot_name}' for VM '${vm_name}'."
            ;;
        restore)
            local snapshot_name="${1:-}"
            [[ -n "${snapshot_name}" ]] || die_with_error "snapshot restore requires a snapshot name"
            if is_vm_running "${vm_directory}"; then
                die_with_error "stop VM '${vm_name}' before restoring a snapshot"
            fi
            qemu-img snapshot -a "${snapshot_name}" "${disk_image_path}"
            log_message "Restored VM '${vm_name}' to snapshot '${snapshot_name}'."
            ;;
        delete)
            local snapshot_name="${1:-}"
            [[ -n "${snapshot_name}" ]] || die_with_error "snapshot delete requires a snapshot name"
            if is_vm_running "${vm_directory}"; then
                die_with_error "stop VM '${vm_name}' before deleting a snapshot"
            fi
            qemu-img snapshot -d "${snapshot_name}" "${disk_image_path}"
            log_message "Deleted snapshot '${snapshot_name}' for VM '${vm_name}'."
            ;;
        *)
            die_with_error "snapshot requires an action: create, list, restore, or delete"
            ;;
    esac
}


command_list() {
    if [[ ! -d "${PERSISTENT_VM_ROOT}" ]]; then
        echo "No persistent VMs found (${PERSISTENT_VM_ROOT} does not exist)."
        return 0
    fi
    local found_any=0
    local vm_directory
    for vm_directory in "${PERSISTENT_VM_ROOT}"/*; do
        [[ -d "${vm_directory}" && -f "${vm_directory}/config.env" ]] || continue
        found_any=1
        local vm_name
        vm_name="$(basename "${vm_directory}")"
        local vm_state="stopped"
        if is_vm_running "${vm_directory}"; then
            vm_state="running"
        fi
        local disk_usage="missing"
        if [[ -f "${vm_directory}/disk.qcow2" ]]; then
            disk_usage="$(du -h "${vm_directory}/disk.qcow2" | awk '{print $1}')"
        fi
        printf '%-20s %-10s %s\n' "${vm_name}" "${vm_state}" "${disk_usage}"
    done
    if [[ "${found_any}" -eq 0 ]]; then
        echo "No persistent VMs found under ${PERSISTENT_VM_ROOT}."
    fi
}


command_destroy() {
    local vm_name="${DEFAULT_VM_NAME}"
    local confirmed_delete=0
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --name)
                [[ "$#" -ge 2 ]] || die_with_error "--name requires a value"
                vm_name="$2"
                shift 2
                ;;
            --yes)
                confirmed_delete=1
                shift
                ;;
            -h|--help)
                usage
                return 0
                ;;
            *)
                die_with_error "unknown destroy option: $1"
                ;;
        esac
    done

    local vm_directory
    vm_directory="$(get_vm_directory "${vm_name}")"
    [[ -d "${vm_directory}" ]] || die_with_error "persistent VM '${vm_name}' not found at ${vm_directory}"
    if [[ "${confirmed_delete}" -ne 1 ]]; then
        die_with_error "refusing to delete ${vm_directory} without --yes"
    fi

    stop_vm_directory "${vm_directory}"
    rm -rf "${vm_directory}"
    log_message "Deleted persistent VM '${vm_name}' (${vm_directory})."
}


main() {
    local subcommand="${1:-}"
    if [[ -z "${subcommand}" ]]; then
        usage
        exit 1
    fi
    shift || true

    case "${subcommand}" in
        create) command_create "$@" ;;
        start) command_start "$@" ;;
        stop) command_stop "$@" ;;
        sync) command_sync "$@" ;;
        ssh) command_ssh "$@" ;;
        status) command_status "$@" ;;
        logs) command_logs "$@" ;;
        snapshot) command_snapshot "$@" ;;
        list) command_list "$@" ;;
        destroy) command_destroy "$@" ;;
        -h|--help|help) usage ;;
        *)
            usage >&2
            die_with_error "unknown command: ${subcommand}"
            ;;
    esac
}


main "$@"
