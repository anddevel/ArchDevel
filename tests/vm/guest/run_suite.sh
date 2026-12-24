#!/usr/bin/env bash
set -euo pipefail

ARCHDEVEL="${ARCHDEVEL_BIN:-/usr/local/bin/archdevel}"
TEST_ROOT="/opt/archdevel-test"
FIXTURES="${TEST_ROOT}/tests/vm/fixtures"
STATE_DIR="/var/tmp/archdevel-test-states"

FILTER=""
OFFLINE=0

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --filter)
            [[ "$#" -ge 2 ]] || { echo "error: --filter requires a pattern" >&2; exit 1; }
            FILTER="$2"
            shift 2
            ;;
        --offline)
            OFFLINE=1
            shift
            ;;
        -h|--help)
            echo "Usage: run_suite.sh [--filter PATTERN] [--offline]"
            exit 0
            ;;
        *)
            echo "error: unknown option: $1" >&2
            exit 1
            ;;
    esac
done

if [[ "${EUID}" -ne 0 ]]; then
    echo "error: guest test suite must run as root inside the VM" >&2
    exit 1
fi

[[ -x "${ARCHDEVEL}" ]] || { echo "error: archdevel binary not found at ${ARCHDEVEL}" >&2; exit 1; }

rm -rf "${STATE_DIR}"
mkdir -p "${STATE_DIR}"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
FAILED_TESTS=()


log_fail() {
    printf '  FAIL: %s\n' "$*" >&2
}


assert_eq() {
    local actual_value="$1"
    local expected_value="$2"
    local message="${3:-values differ}"
    if [[ "${actual_value}" != "${expected_value}" ]]; then
        log_fail "${message}: expected '${expected_value}', got '${actual_value}'"
        return 1
    fi
}


assert_contains() {
    local haystack="$1"
    local needle="$2"
    local message="${3:-expected substring not found}"
    if [[ "${haystack}" != *"${needle}"* ]]; then
        log_fail "${message}: missing '${needle}'"
        return 1
    fi
}


assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local message="${3:-unexpected substring found}"
    if [[ "${haystack}" == *"${needle}"* ]]; then
        log_fail "${message}: unexpectedly found '${needle}'"
        return 1
    fi
}


assert_file_exists() {
    local target_path="$1"
    if [[ ! -e "${target_path}" && ! -L "${target_path}" ]]; then
        log_fail "expected path to exist: ${target_path}"
        return 1
    fi
}


assert_file_missing() {
    local target_path="$1"
    if [[ -e "${target_path}" || -L "${target_path}" ]]; then
        log_fail "expected path to be absent: ${target_path}"
        return 1
    fi
}


assert_mode() {
    local target_path="$1"
    local expected_mode="$2"
    local actual_mode
    actual_mode="$(stat -c '%04a' "${target_path}")"
    if [[ "${actual_mode}" != "${expected_mode}" ]]; then
        log_fail "mode mismatch on ${target_path}: expected ${expected_mode}, got ${actual_mode}"
        return 1
    fi
}


assert_owner() {
    local target_path="$1"
    local expected_owner="$2"
    local actual_owner
    actual_owner="$(stat -c '%U:%G' "${target_path}")"
    if [[ "${actual_owner}" != "${expected_owner}" ]]; then
        log_fail "owner mismatch on ${target_path}: expected ${expected_owner}, got ${actual_owner}"
        return 1
    fi
}


run_test() {
    local test_name="$1"
    local test_function="$2"

    if [[ -n "${FILTER}" && "${test_name}" != *"${FILTER}"* ]]; then
        return 0
    fi

    printf '\n=== %s ===\n' "${test_name}"
    local exit_code=0
    set +e
    (
        set -euo pipefail
        "${test_function}"
    )
    exit_code=$?
    set -e

    if [[ "${exit_code}" -eq 0 ]]; then
        printf '  [PASS] %s\n' "${test_name}"
        PASS_COUNT=$((PASS_COUNT + 1))
    elif [[ "${exit_code}" -eq 77 ]]; then
        printf '  [SKIP] %s\n' "${test_name}"
        SKIP_COUNT=$((SKIP_COUNT + 1))
    else
        printf '  [FAIL] %s (exit %d)\n' "${test_name}" "${exit_code}"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAILED_TESTS+=("${test_name}")
    fi
}


# 1. Non-root validate succeeds; non-root apply fails cleanly
test_non_root_refusal() {
    local validate_output
    validate_output="$(runuser -u nobody -- "${ARCHDEVEL}" validate "${FIXTURES}/01_files")"
    assert_contains "${validate_output}" "valid:" "non-root validate should succeed"

    local error_output=""
    local exit_code=0
    error_output="$(runuser -u nobody -- "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip --no-pager --state "${STATE_DIR}/01_nonroot.json" 2>&1)" || exit_code=$?
    if [[ "${exit_code}" -eq 0 ]]; then
        log_fail "non-root apply unexpectedly succeeded"
        return 1
    fi
    assert_contains "${error_output}" "requires root privileges" "non-root apply refusal"
}


# 2. Global files, archdevel.merge override, symlinks, hooks, mode drift, idempotency, and v2 state
test_global_files_mode_drift_and_idempotency() {
    local state_path="${STATE_DIR}/02_files.json"
    local hooks_log="/var/tmp/archdevel-test-hooks.log"
    rm -rf /etc/archdevel-test/inline.conf /etc/archdevel-test/from-source.conf /etc/archdevel-test/link.conf "${hooks_log}" "${state_path}"

    "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip --no-pager --state "${state_path}"

    assert_file_exists /etc/archdevel-test/inline.conf
    assert_eq "$(cat /etc/archdevel-test/inline.conf)" "inline-value=true" "merged inline content"
    assert_mode /etc/archdevel-test/inline.conf 0600

    assert_file_exists /etc/archdevel-test/from-source.conf
    assert_contains "$(cat /etc/archdevel-test/from-source.conf)" "hello from source file" "source file content"
    assert_mode /etc/archdevel-test/from-source.conf 0644

    if [[ ! -L /etc/archdevel-test/link.conf ]]; then
        log_fail "expected /etc/archdevel-test/link.conf to be a symlink"
        return 1
    fi
    assert_eq "$(readlink /etc/archdevel-test/link.conf)" "/etc/archdevel-test/inline.conf" "symlink target"

    assert_file_exists "${hooks_log}"
    local hook_lines
    hook_lines="$(cat "${hooks_log}")"
    assert_contains "${hook_lines}" "inline_changed" "inline on_change hook"
    assert_contains "${hook_lines}" "source_changed" "source on_change hook"
    assert_contains "${hook_lines}" "link_changed" "link on_change hook"
    assert_contains "${hook_lines}" "post_apply" "post_apply hook"

    assert_contains "$(cat "${state_path}")" '"version": 2' "state schema v2"

    # Idempotent re-diff returns exit code 0
    local diff_output=""
    local diff_code=0
    diff_output="$("${ARCHDEVEL}" diff "${FIXTURES}/01_files" --no-packages --no-pager --color never --exit-code --state "${state_path}")" || diff_code=$?
    assert_eq "${diff_code}" "0" "idempotent diff exit code"
    assert_contains "${diff_output}" "No changes planned." "idempotent diff text"

    # Mode drift detection and remediation without conflict prompt
    chmod 0644 /etc/archdevel-test/inline.conf
    local drift_output=""
    local drift_code=0
    drift_output="$("${ARCHDEVEL}" diff "${FIXTURES}/01_files" --no-packages --no-pager --color never --exit-code --state "${state_path}")" || drift_code=$?
    assert_eq "${drift_code}" "2" "mode drift diff exit code"
    assert_contains "${drift_output}" "0644 -> 0600" "mode drift reported"

    "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip --no-pager --state "${state_path}"
    assert_mode /etc/archdevel-test/inline.conf 0600

    # Already-managed file content change auto-overwrites without prompting
    printf 'external-edit\n' > /etc/archdevel-test/inline.conf
    "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip --no-pager --state "${state_path}"
    assert_eq "$(cat /etc/archdevel-test/inline.conf)" "inline-value=true" "managed file auto-overwrite"
}


# 3. Interactive conflicts ([y/N], [s]kip, [b]ackup, [d]iff + [o]verwrite) and symlink replacement safety
test_interactive_conflicts_and_symlink_safety() {
    local state_path="${STATE_DIR}/03_conflicts.json"
    local hooks_log="/var/tmp/archdevel-test-conflict-hooks.log"
    local target_file="/etc/archdevel-test/conflict.conf"
    mkdir -p /etc/archdevel-test
    rm -f "${target_file}" "${target_file}.bak" "${hooks_log}" "${state_path}"
    printf 'hand-edited\n' > "${target_file}"

    # Top-level [y/N] abort
    local abort_output
    abort_output="$(printf 'n\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts" --no-packages --no-pager --color never --state "${state_path}")"
    assert_contains "${abort_output}" "Aborted." "top-level abort"
    assert_eq "$(cat "${target_file}")" "hand-edited" "file untouched on abort"
    assert_file_missing "${state_path}"

    # Interactive [s]kip leaves file untouched, skips hook, and does not adopt into state
    printf 'y\ns\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts" --no-packages --no-pager --color never --state "${state_path}" >/dev/null
    assert_eq "$(cat "${target_file}")" "hand-edited" "file untouched on skip"
    assert_file_missing "${hooks_log}"
    assert_not_contains "$(cat "${state_path}")" "${target_file}" "skipped file not adopted"

    # --skip auto-backs up unmanaged conflict to .bak and overwrites
    "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts" --no-packages --skip --no-pager --color never --state "${state_path}" >/dev/null
    assert_eq "$(cat "${target_file}")" "declared-v1" "auto-backup overwrite content"
    assert_file_exists "${target_file}.bak"
    assert_eq "$(cat "${target_file}.bak")" "hand-edited" "backup preserves original"

    # Reset and verify interactive [d]iff + [o]verwrite
    rm -f "${target_file}.bak" "${hooks_log}" "${state_path}"
    printf 'hand-edited-2\n' > "${target_file}"
    printf 'y\nd\no\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts" --no-packages --no-pager --color never --state "${state_path}" >/dev/null
    assert_eq "$(cat "${target_file}")" "declared-v1" "overwrite content after diff"
    assert_file_exists "${hooks_log}"
    assert_contains "$(cat "${hooks_log}")" "conflict_changed" "on_change ran on overwrite"

    # Symlink-to-file replacement safety
    local real_target="/var/tmp/adtest-real-target.txt"
    local symlink_path="/etc/archdevel-test/sym-target-test.conf"
    rm -f "${real_target}" "${symlink_path}"
    printf 'preserve-me\n' > "${real_target}"
    ln -s "${real_target}" "${symlink_path}"
    printf 'y\no\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts/symlink_replace" --no-packages --no-pager --color never --state "${STATE_DIR}/03_sym.json" >/dev/null
    if [[ -L "${symlink_path}" ]]; then
        log_fail "expected symlink to be replaced with a regular file"
        return 1
    fi
    assert_eq "$(cat "${symlink_path}")" "replaced-regular" "replaced regular file content"
    assert_eq "$(cat "${real_target}")" "preserve-me" "original symlink target untouched"
}


# 4. User creation, additive updates, nested ancestor chown, and $HOME dotfiles
test_users_and_nested_dotfiles() {
    local state_path="${STATE_DIR}/04_users.json"
    local hooks_log="/var/tmp/archdevel-user-hooks.log"
    rm -f "${hooks_log}" "${state_path}"

    "${ARCHDEVEL}" apply "${FIXTURES}/03_users/v1" --no-packages --skip --no-pager --state "${state_path}"

    id adtest1 >/dev/null
    id adtest2 >/dev/null
    assert_contains "$(id -nG adtest1)" "wheel" "adtest1 in wheel"
    assert_eq "$(getent passwd adtest1 | cut -d: -f7)" "/bin/bash" "adtest1 v1 shell"

    assert_file_exists /home/adtest1/.config/adtest/sub/app.conf
    assert_owner /home/adtest1/.config adtest1:adtest1
    assert_owner /home/adtest1/.config/adtest adtest1:adtest1
    assert_owner /home/adtest1/.config/adtest/sub adtest1:adtest1
    assert_owner /home/adtest1/.config/adtest/sub/app.conf adtest1:adtest1
    assert_mode /home/adtest1/.config/adtest/sub/app.conf 0600

    assert_file_exists /home/adtest1/.adtest_home
    assert_owner /home/adtest1/.adtest_home adtest1:adtest1
    assert_contains "$(cat "${hooks_log}")" "user_file_v1" "user file v1 hook"

    # Update user group, shell, and already-managed dotfile (auto-overwrites without prompting)
    "${ARCHDEVEL}" apply "${FIXTURES}/03_users/v2" --no-packages --skip --no-pager --state "${state_path}"
    assert_contains "$(id -nG adtest1)" "audio" "adtest1 added to audio"
    assert_eq "$(getent passwd adtest1 | cut -d: -f7)" "/bin/sh" "adtest1 v2 shell"
    assert_eq "$(cat /home/adtest1/.config/adtest/sub/app.conf)" "user-v2=true" "user dotfile v2 content"
    assert_contains "$(cat "${hooks_log}")" "user_file_v2" "user file v2 hook"

    local diff_output=""
    local diff_code=0
    diff_output="$("${ARCHDEVEL}" diff "${FIXTURES}/03_users/v2" --no-packages --no-pager --color never --exit-code --state "${state_path}")" || diff_code=$?
    assert_eq "${diff_code}" "0" "users v2 idempotent diff exit code"
    assert_contains "${diff_output}" "No changes planned." "users v2 idempotent diff"
}


# 5. Systemd system and per-user units
test_systemd_system_and_user_units() {
    local state_path="${STATE_DIR}/05_systemd.json"
    rm -f /var/tmp/archdevel-systemd-ran "${state_path}"

    "${ARCHDEVEL}" apply "${FIXTURES}/04_systemd/enable" --no-packages --skip --no-pager --state "${state_path}"
    systemctl is-enabled archdevel-test.service >/dev/null
    assert_file_exists /var/tmp/archdevel-systemd-ran

    local diff_output
    diff_output="$("${ARCHDEVEL}" diff "${FIXTURES}/04_systemd/enable" --no-packages --no-pager --color never --state "${state_path}")"
    assert_contains "${diff_output}" "No changes planned." "systemd enable idempotent diff"

    "${ARCHDEVEL}" apply "${FIXTURES}/04_systemd/disable" --no-packages --skip --no-pager --state "${state_path}"
    if systemctl is-enabled archdevel-test.service >/dev/null 2>&1; then
        log_fail "archdevel-test.service should be disabled"
        return 1
    fi

    if ! id adtest1 >/dev/null 2>&1; then
        useradd -m -s /bin/bash -G wheel adtest1
    fi
    if command -v loginctl >/dev/null 2>&1 && systemctl is-active systemd-logind >/dev/null 2>&1; then
        loginctl enable-linger adtest1
        local user_uid
        user_uid="$(id -u adtest1)"
        for _ in $(seq 1 15); do
            if [[ -S "/run/user/${user_uid}/bus" ]]; then
                break
            fi
            sleep 1
        done
        if [[ -S "/run/user/${user_uid}/bus" ]]; then
            local user_state="${STATE_DIR}/05_user_systemd.json"
            rm -f "/home/adtest1/.adtest-user-systemd-ran" "${user_state}"
            "${ARCHDEVEL}" apply "${FIXTURES}/04_systemd/user_unit" --no-packages --skip --no-pager --state "${user_state}"
            systemctl --machine=adtest1@.host --user is-enabled archdevel-user-test.service >/dev/null
            assert_file_exists "/home/adtest1/.adtest-user-systemd-ran"
        else
            echo "  (note: user bus /run/user/${user_uid}/bus not ready; skipping user unit subcheck)"
        fi
    else
        echo "  (note: systemd-logind not active; skipping user unit subcheck)"
    fi
}


# 6. Strict-mode pruning (file, user, unit) and SUDO_USER lockout failsafe
test_strict_mode_pruning_and_lockout_failsafe() {
    local state_path="${STATE_DIR}/06_strict.json"
    local unmanaged_file="/etc/archdevel-test/unmanaged.conf"
    mkdir -p /etc/archdevel-test
    printf 'leave-me-alone\n' > "${unmanaged_file}"
    rm -f "${state_path}"

    "${ARCHDEVEL}" apply "${FIXTURES}/07_strict/v1" --no-packages --skip --no-pager --state "${state_path}"
    assert_file_exists /etc/archdevel-test/strict-drop.conf
    id adstrict >/dev/null
    systemctl is-enabled archdevel-strict.service >/dev/null

    # SUDO_USER lockout failsafe must block diff/plan before removing active sudo user
    local failsafe_output=""
    local failsafe_code=0
    failsafe_output="$(SUDO_USER=adstrict "${ARCHDEVEL}" diff "${FIXTURES}/07_strict/v2" --no-packages --no-pager --color never --state "${state_path}" 2>&1)" || failsafe_code=$?
    if [[ "${failsafe_code}" -eq 0 ]]; then
        log_fail "lockout failsafe unexpectedly allowed removing SUDO_USER=adstrict"
        return 1
    fi
    assert_contains "${failsafe_output}" "safety failsafe" "lockout failsafe error"

    "${ARCHDEVEL}" apply "${FIXTURES}/07_strict/v2" --no-packages --skip --no-pager --state "${state_path}"
    assert_file_missing /etc/archdevel-test/strict-drop.conf
    if id adstrict >/dev/null 2>&1; then
        log_fail "managed user adstrict should have been removed in strict mode"
        return 1
    fi
    if systemctl is-enabled archdevel-strict.service >/dev/null 2>&1; then
        log_fail "managed unit archdevel-strict.service should have been disabled in strict mode"
        return 1
    fi
    assert_file_exists "${unmanaged_file}"
    assert_eq "$(cat "${unmanaged_file}")" "leave-me-alone" "unmanaged file preserved"
}


# 7. Pre-commit validate_cmd rejection, atomic backup, binary files, and UTF-8 JSON safety
test_validate_cmd_and_binary_files() {
    local state_path="${STATE_DIR}/07_validate.json"
    local target_file="/etc/archdevel-test/validated.conf"
    local binary_file="/etc/archdevel-test/blob.bin"
    rm -f "${target_file}" "${target_file}.bak" "${binary_file}" "${state_path}"
    mkdir -p /etc/archdevel-test
    printf 'existing-safe\n' > "${target_file}"

    local error_output=""
    local exit_code=0
    error_output="$("${ARCHDEVEL}" apply "${FIXTURES}/09_validate_and_binary/bad" --no-packages --skip --no-pager --state "${state_path}" 2>&1)" || exit_code=$?
    if [[ "${exit_code}" -eq 0 ]]; then
        log_fail "invalid validate_cmd unexpectedly succeeded"
        return 1
    fi
    assert_contains "${error_output}" "validate_cmd" "validate_cmd error message"
    assert_eq "$(cat "${target_file}")" "existing-safe" "failed validation leaves live file untouched"
    assert_file_missing "${target_file}.bak"
    if ls /etc/archdevel-test/.archdevel-tmp-* >/dev/null 2>&1; then
        log_fail "leftover staged temp file found after failed validation"
        return 1
    fi

    # --skip auto-backs up unmanaged file after validate_cmd succeeds
    "${ARCHDEVEL}" apply "${FIXTURES}/09_validate_and_binary/good" --no-packages --skip --no-pager --state "${state_path}" >/dev/null
    assert_eq "$(cat "${target_file}")" "VALID_MARKER=ok" "valid file committed atomically"
    assert_mode "${target_file}" 0640
    assert_file_exists "${target_file}.bak"
    assert_eq "$(cat "${target_file}.bak")" "existing-safe" "backup saved after validate_cmd passed"
    assert_file_exists "${binary_file}"

    local source_sum destination_sum
    source_sum="$(sha256sum "${FIXTURES}/09_validate_and_binary/good/files/blob.bin" | awk '{print $1}')"
    destination_sum="$(sha256sum "${binary_file}" | awk '{print $1}')"
    assert_eq "${destination_sum}" "${source_sum}" "binary file sha256 matches"

    # diff --json must remain valid UTF-8 even with binary files
    "${ARCHDEVEL}" diff "${FIXTURES}/09_validate_and_binary/good" --no-packages --json --state "${state_path}" >/dev/null

    local diff_output
    diff_output="$("${ARCHDEVEL}" diff "${FIXTURES}/09_validate_and_binary/good" --no-packages --no-pager --color never --state "${state_path}")"
    assert_contains "${diff_output}" "No changes planned." "binary file idempotent diff"
}


# 8. Hooks previewed in diff and concurrent apply lockfile protection
test_diff_hooks_and_lockfile() {
    local state_path="${STATE_DIR}/08_hooks_lock.json"
    rm -rf /etc/archdevel-test/inline.conf /etc/archdevel-test/from-source.conf /etc/archdevel-test/link.conf "${state_path}" "${state_path}.lock"

    local diff_output
    diff_output="$("${ARCHDEVEL}" diff "${FIXTURES}/01_files" --no-packages --no-pager --color never --state "${state_path}")"
    assert_contains "${diff_output}" "== Planned Hooks ==" "diff shows planned hooks section"
    assert_contains "${diff_output}" "inline_changed" "diff lists on_change hook"
    assert_contains "${diff_output}" "post_apply" "diff lists post_apply hook"

    # PID 1 is always alive, simulating an active concurrent apply lock
    echo "1" > "${state_path}.lock"
    local error_output=""
    local exit_code=0
    error_output="$("${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip --no-pager --state "${state_path}" 2>&1)" || exit_code=$?
    rm -f "${state_path}.lock"
    if [[ "${exit_code}" -eq 0 ]]; then
        log_fail "concurrent apply unexpectedly succeeded despite active lockfile"
        return 1
    fi
    assert_contains "${error_output}" "lock already held" "lockfile contention error"
}


# 9. Boot-only system units, global user units, bus-less per-user units, and archdevel.dir_files
test_systemd_boot_only_and_global_user() {
    local state_path="${STATE_DIR}/09_graphical.json"
    rm -f /var/tmp/archdevel-bootonly-ran "${state_path}"

    "${ARCHDEVEL}" apply "${FIXTURES}/12_systemd_graphical/enable" --no-packages --skip --no-pager --state "${state_path}"

    systemctl is-enabled archdevel-bootonly.service >/dev/null
    assert_file_missing /var/tmp/archdevel-bootonly-ran

    systemctl --global is-enabled archdevel-global-user.service >/dev/null
    runuser -u adnobus -- env -u XDG_RUNTIME_DIR -u DBUS_SESSION_BUS_ADDRESS systemctl --user --root=/ is-enabled archdevel-nobus.service >/dev/null
    assert_file_exists /home/adnobus/.config/systemd/user/default.target.wants/archdevel-nobus.service
    assert_eq "$(readlink /home/adnobus/.config/systemd/user/default.target.wants/archdevel-nobus.service)" "/home/adnobus/.config/systemd/user/archdevel-nobus.service" "bus-less user unit symlink target"

    local diff_output
    diff_output="$("${ARCHDEVEL}" diff "${FIXTURES}/12_systemd_graphical/enable" --no-packages --no-pager --color never --state "${state_path}")"
    assert_contains "${diff_output}" "No changes planned." "graphical systemd enable idempotent diff"

    "${ARCHDEVEL}" apply "${FIXTURES}/12_systemd_graphical/disable" --no-packages --skip --no-pager --state "${state_path}"

    if systemctl is-enabled archdevel-bootonly.service >/dev/null 2>&1; then
        log_fail "archdevel-bootonly.service should be disabled"
        return 1
    fi
    if systemctl --global is-enabled archdevel-global-user.service >/dev/null 2>&1; then
        log_fail "archdevel-global-user.service should be globally disabled"
        return 1
    fi
    if runuser -u adnobus -- env -u XDG_RUNTIME_DIR -u DBUS_SESSION_BUS_ADDRESS systemctl --user --root=/ is-enabled archdevel-nobus.service >/dev/null 2>&1; then
        log_fail "archdevel-nobus.service should be disabled for adnobus"
        return 1
    fi
    assert_file_missing /home/adnobus/.config/systemd/user/default.target.wants/archdevel-nobus.service
}


# 10. Built-in serializers (to_json/to_ini/to_toml) and --boot-only CLI flag
test_serializers_and_boot_only_flag() {
    local state_path="${STATE_DIR}/10_serializers.json"
    rm -rf /var/tmp/archdevel-flag-bootonly-ran "${state_path}"

    "${ARCHDEVEL}" apply "${FIXTURES}/13_serializers_and_boot_only" --no-packages --boot-only --skip --no-pager --state "${state_path}"

    assert_contains "$(cat /etc/archdevel-test/serialized.json)" '"app": "archdevel"' "serialized json app"
    assert_contains "$(cat /etc/archdevel-test/serialized.json)" '"enabled": true' "serialized json enabled"
    assert_contains "$(cat /etc/archdevel-test/serialized.ini)" "[main]" "serialized ini section"
    assert_contains "$(cat /etc/archdevel-test/serialized.ini)" "item = alpha" "serialized ini repeated key"
    assert_contains "$(cat /etc/archdevel-test/serialized.toml)" "[default_session]" "serialized toml section"
    assert_contains "$(cat /etc/archdevel-test/serialized.toml)" 'command = "sway"' "serialized toml value"

    systemctl is-enabled archdevel-flag-bootonly.service >/dev/null
    assert_file_missing /var/tmp/archdevel-flag-bootonly-ran

    systemctl disable archdevel-flag-bootonly.service >/dev/null 2>&1 || true
}


# 11. Custom backends (root template, as_user template, Lua-native callback) and strict removals
test_custom_backends() {
    local root_db="/var/tmp/adtest-root.db"
    local user_dir="/var/tmp/adtest-user-dir"
    local user_db="${user_dir}/user.db"
    local user_log="${user_dir}/backend.log"
    local lua_db="/var/tmp/adtest-lua.db"
    local lua_offline_marker="/var/tmp/adtest-lua-offline.marker"
    local state_path="${STATE_DIR}/11_backends.json"

    if ! id adtest1 >/dev/null 2>&1; then
        useradd -m -s /bin/bash -G wheel adtest1
    fi

    rm -rf "${root_db}" "${user_dir}" "${lua_db}" "${lua_offline_marker}" "${state_path}"
    touch "${root_db}" "${lua_db}"
    mkdir -p "${user_dir}"
    touch "${user_db}" "${user_log}"
    chown -R adtest1:adtest1 "${user_dir}"

    cat >/usr/local/bin/adtest-mock-pkg <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
db="$1"
action="$2"
pkg="${3:-}"
touch "${db}"
case "${action}" in
    list) cat "${db}" ;;
    install) grep -qxF "${pkg}" "${db}" || echo "${pkg}" >> "${db}" ;;
    remove) grep -vxF "${pkg}" "${db}" > "${db}.tmp" || true; mv -f "${db}.tmp" "${db}" ;;
    *) exit 1 ;;
esac
EOF
    chmod 0755 /usr/local/bin/adtest-mock-pkg

    cat >/usr/local/bin/adtest-mock-user-pkg <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
user_dir="/var/tmp/adtest-user-dir"
db="${user_dir}/user.db"
whoami_now="$(id -un)"
if [[ "${whoami_now}" != "adtest1" ]]; then
    echo "expected as_user backend to run as adtest1, got ${whoami_now}" >&2
    exit 1
fi
echo "${whoami_now} $*" >> "${user_dir}/backend.log"
exec /usr/local/bin/adtest-mock-pkg "${db}" "$@"
EOF
    chmod 0755 /usr/local/bin/adtest-mock-user-pkg

    "${ARCHDEVEL}" apply "${FIXTURES}/05_backends/v1" --offline --skip --no-pager --state "${state_path}"
    assert_contains "$(cat "${root_db}")" "alpha" "mockroot alpha installed"
    assert_contains "$(cat "${root_db}")" "beta" "mockroot beta installed"
    assert_contains "$(cat "${user_db}")" "u-one" "mockuser u-one installed"
    assert_contains "$(cat "${user_log}")" "adtest1 install u-one" "mockuser ran as adtest1"
    assert_contains "$(cat "${lua_db}")" "lua-one" "mocklua lua-one installed"
    assert_contains "$(cat "${lua_db}")" "lua-two" "mocklua lua-two installed"
    assert_file_exists "${lua_offline_marker}"

    "${ARCHDEVEL}" apply "${FIXTURES}/05_backends/v2" --offline --skip --no-pager --state "${state_path}"
    assert_contains "$(cat "${root_db}")" "alpha" "mockroot alpha kept"
    assert_not_contains "$(cat "${root_db}")" "beta" "mockroot beta removed in strict mode"
    assert_not_contains "$(cat "${user_db}")" "u-one" "mockuser u-one removed in strict mode"
    assert_contains "$(cat "${lua_db}")" "lua-one" "mocklua lua-one kept"
    assert_not_contains "$(cat "${lua_db}")" "lua-two" "mocklua lua-two removed in strict mode"

    rm -f /usr/local/bin/adtest-mock-pkg /usr/local/bin/adtest-mock-user-pkg
}


# 12. Real pacman install, idempotent offline diff, online upgrade diff, and strict removal
test_real_pacman_install_and_strict_remove() {
    if [[ "${OFFLINE}" -eq 1 ]]; then
        echo "  --offline specified; skipping live pacman test"
        return 77
    fi

    if ! pacman -Sy --noconfirm >/dev/null 2>&1; then
        echo "  pacman mirror sync unavailable; skipping live pacman test"
        return 77
    fi

    local state_path="${STATE_DIR}/12_pacman.json"
    rm -f "${state_path}"

    "${ARCHDEVEL}" apply "${FIXTURES}/08_pacman/install" --skip --no-pager --state "${state_path}"
    pacman -Q tree >/dev/null

    local offline_diff
    offline_diff="$("${ARCHDEVEL}" diff "${FIXTURES}/08_pacman/install" --offline --no-pager --color never --state "${state_path}")"
    assert_contains "${offline_diff}" "No changes planned." "pacman install idempotent offline diff"

    local online_diff
    online_diff="$("${ARCHDEVEL}" diff "${FIXTURES}/08_pacman/install" --no-pager --color never --state "${state_path}")"
    assert_contains "${online_diff}" "upgrade system" "online diff shows pacman upgrade"
    assert_not_contains "${online_diff}" "install tree" "online diff does not reinstall tree"

    "${ARCHDEVEL}" apply "${FIXTURES}/08_pacman/remove" --offline --skip --no-pager --state "${state_path}"
    if pacman -Q tree >/dev/null 2>&1; then
        log_fail "tree should have been removed by strict mode"
        return 1
    fi
}


# 13. Live-system starter config generator (`archdevel init`)
test_init_live_system_config() {
    local init_directory="/var/tmp/archdevel-init-test"
    local state_path="${STATE_DIR}/13_init.json"
    rm -rf "${init_directory}" "${state_path}"

    "${ARCHDEVEL}" init "${init_directory}" --with-systemd >/dev/null
    assert_file_exists "${init_directory}/init.lua"
    assert_file_exists "${init_directory}/profiles/packages.lua"

    local refuse_output=""
    local refuse_code=0
    refuse_output="$("${ARCHDEVEL}" init "${init_directory}" 2>&1)" || refuse_code=$?
    if [[ "${refuse_code}" -eq 0 ]]; then
        log_fail "archdevel init unexpectedly overwrote existing files without --force"
        return 1
    fi
    assert_contains "${refuse_output}" "--force" "init overwrite refusal mentions --force"

    "${ARCHDEVEL}" init "${init_directory}" --leaf-only --with-systemd --force >/dev/null
    "${ARCHDEVEL}" validate "${init_directory}" >/dev/null
    "${ARCHDEVEL}" diff "${init_directory}" --no-packages --no-pager --color never --state "${state_path}" >/dev/null
    rm -rf "${init_directory}"
}


# 14. Transactional Btrfs apply (`archdevel btrfs-apply`)
test_btrfs_apply_transactional() {
    local state_path="${STATE_DIR}/14_btrfs.json"
    local snapshot_directory="/var/tmp/archdevel-btrfs-snaps"
    local tx_file="/etc/archdevel-test/btrfs-tx.conf"
    rm -rf "${state_path}" "${tx_file}" "${snapshot_directory}"

    local root_fstype
    root_fstype="$(findmnt -n -o FSTYPE / 2>/dev/null || echo unknown)"
    if [[ "${root_fstype}" != "btrfs" ]]; then
        local error_output=""
        local exit_code=0
        error_output="$("${ARCHDEVEL}" btrfs-apply "${FIXTURES}/01_files" --no-packages --skip --state "${state_path}" 2>&1)" || exit_code=$?
        if [[ "${exit_code}" -eq 0 ]]; then
            log_fail "btrfs-apply unexpectedly succeeded on non-btrfs root (${root_fstype})"
            return 1
        fi
        assert_contains "${error_output}" "Btrfs" "non-btrfs refusal message"
        return 0
    fi

    "${ARCHDEVEL}" btrfs-apply "${FIXTURES}/11_btrfs_tx" \
        --no-switch \
        --snapshot-dir "${snapshot_directory}" \
        --no-packages --skip --no-pager --state "${state_path}" >/dev/null

    local created_snapshot
    created_snapshot="$(find "${snapshot_directory}" -maxdepth 1 -mindepth 1 -name 'tx-*' | head -n 1 || true)"
    if [[ -z "${created_snapshot}" ]]; then
        log_fail "expected btrfs-apply --no-switch to keep a snapshot under ${snapshot_directory}"
        return 1
    fi
    assert_file_exists "${created_snapshot}${tx_file}"
    assert_eq "$(cat "${created_snapshot}${tx_file}")" "btrfs-tx-ok" "snapshot contains applied file"
    assert_file_missing "${tx_file}"
    btrfs subvolume delete "${created_snapshot}" >/dev/null

    local fail_code=0
    set +e
    "${ARCHDEVEL}" btrfs-apply "${FIXTURES}/11_btrfs_tx_bad" \
        --no-switch \
        --snapshot-dir "${snapshot_directory}" \
        --no-packages --skip --no-pager --state "${state_path}" </dev/null >/dev/null 2>&1
    fail_code=$?
    set -e
    if [[ "${fail_code}" -eq 0 ]]; then
        log_fail "expected failing btrfs-apply to return non-zero"
        return 1
    fi
    local leftover_snapshot
    leftover_snapshot="$(find "${snapshot_directory}" -maxdepth 1 -mindepth 1 -name 'tx-*' | head -n 1 || true)"
    if [[ -n "${leftover_snapshot}" ]]; then
        btrfs subvolume delete "${leftover_snapshot}" >/dev/null || true
        log_fail "failed btrfs-apply left snapshot behind: ${leftover_snapshot}"
        return 1
    fi
    rm -rf "${snapshot_directory}"
}


# 15. Custom in-config provider + ARCHDEVEL_LIB core.builtin wrapper override
test_custom_provider_and_stdlib_override() {
    local example_directory="${TEST_ROOT}/examples/custom-provider"
    local override_directory="${example_directory}/lib"
    local state_path="${STATE_DIR}/15_custom_provider.json"
    local global_file="/etc/archdevel-custom-example.conf"
    local sysctl_file="/etc/sysctl.d/99-archdevel-example.conf"
    rm -f "${state_path}" "${global_file}" "${sysctl_file}"

    local diff_output
    diff_output="$(ARCHDEVEL_LIB="${override_directory}" "${ARCHDEVEL}" diff "${example_directory}" --no-packages --no-pager --color never --state "${state_path}")"
    assert_contains "${diff_output}" "custom ARCHDEVEL_LIB override:" "ARCHDEVEL_LIB audit warning"
    assert_contains "${diff_output}" "Sysctl Settings" "custom sysctl provider section"

    ARCHDEVEL_LIB="${override_directory}" "${ARCHDEVEL}" apply "${example_directory}" --no-packages --skip --no-pager --state "${state_path}" >/dev/null
    assert_file_exists "${global_file}"
    assert_eq "$(cat "${global_file}")" "managed=true" "custom example global file content"
    assert_file_exists "${sysctl_file}"
    assert_contains "$(cat "${sysctl_file}")" "net.ipv4.ip_forward = 0" "custom sysctl ip_forward"
    assert_contains "$(cat "${sysctl_file}")" "vm.swappiness = 10" "custom sysctl swappiness"

    local idempotent_output=""
    local idempotent_code=0
    idempotent_output="$(ARCHDEVEL_LIB="${override_directory}" "${ARCHDEVEL}" diff "${example_directory}" --no-packages --no-pager --color never --exit-code --state "${state_path}")" || idempotent_code=$?
    assert_eq "${idempotent_code}" "0" "custom provider idempotent diff exit code"
    assert_contains "${idempotent_output}" "No changes planned." "custom provider idempotent diff text"

    rm -f "${global_file}" "${sysctl_file}"
}


run_test "01_non_root_refusal" test_non_root_refusal
run_test "02_global_files_mode_drift_and_idempotency" test_global_files_mode_drift_and_idempotency
run_test "03_interactive_conflicts_and_symlink_safety" test_interactive_conflicts_and_symlink_safety
run_test "04_users_and_nested_dotfiles" test_users_and_nested_dotfiles
run_test "05_systemd_system_and_user_units" test_systemd_system_and_user_units
run_test "06_strict_mode_pruning_and_lockout_failsafe" test_strict_mode_pruning_and_lockout_failsafe
run_test "07_validate_cmd_and_binary_files" test_validate_cmd_and_binary_files
run_test "08_diff_hooks_and_lockfile" test_diff_hooks_and_lockfile
run_test "09_systemd_boot_only_and_global_user" test_systemd_boot_only_and_global_user
run_test "10_serializers_and_boot_only_flag" test_serializers_and_boot_only_flag
run_test "11_custom_backends_and_lua_provider" test_custom_backends
run_test "12_real_pacman_install_and_strict_remove" test_real_pacman_install_and_strict_remove
run_test "13_init_live_system_config" test_init_live_system_config
run_test "14_btrfs_apply_transactional" test_btrfs_apply_transactional
run_test "15_custom_provider_and_stdlib_override" test_custom_provider_and_stdlib_override

printf '\n=== Summary ===\n'
printf 'Passed:  %d\n' "${PASS_COUNT}"
printf 'Skipped: %d\n' "${SKIP_COUNT}"
printf 'Failed:  %d\n' "${FAIL_COUNT}"

if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    printf 'Failed tests: %s\n' "${FAILED_TESTS[*]}" >&2
    exit 1
fi
