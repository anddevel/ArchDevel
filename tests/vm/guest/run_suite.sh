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
    local actual="$1"
    local expected="$2"
    local msg="${3:-values differ}"
    if [[ "${actual}" != "${expected}" ]]; then
        log_fail "${msg}: expected '${expected}', got '${actual}'"
        return 1
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-expected substring not found}"
    if [[ "${haystack}" != *"${needle}"* ]]; then
        log_fail "${msg}: missing '${needle}'"
        return 1
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-unexpected substring found}"
    if [[ "${haystack}" == *"${needle}"* ]]; then
        log_fail "${msg}: unexpectedly found '${needle}'"
        return 1
    fi
}

assert_file_exists() {
    local path="$1"
    if [[ ! -e "${path}" && ! -L "${path}" ]]; then
        log_fail "expected path to exist: ${path}"
        return 1
    fi
}

assert_file_missing() {
    local path="$1"
    if [[ -e "${path}" || -L "${path}" ]]; then
        log_fail "expected path to be absent: ${path}"
        return 1
    fi
}

assert_mode() {
    local path="$1"
    local expected="$2"
    local actual
    actual="$(stat -c '%04a' "${path}")"
    if [[ "${actual}" != "${expected}" ]]; then
        log_fail "mode mismatch on ${path}: expected ${expected}, got ${actual}"
        return 1
    fi
}

assert_owner() {
    local path="$1"
    local expected="$2"
    local actual
    actual="$(stat -c '%U:%G' "${path}")"
    if [[ "${actual}" != "${expected}" ]]; then
        log_fail "owner mismatch on ${path}: expected ${expected}, got ${actual}"
        return 1
    fi
}

run_test() {
    local name="$1"
    local fn="$2"

    if [[ -n "${FILTER}" && "${name}" != *"${FILTER}"* ]]; then
        return 0
    fi

    printf '\n=== %s ===\n' "${name}"
    local rc=0
    set +e
    (
        set -euo pipefail
        "${fn}"
    )
    rc=$?
    set -e

    if [[ "${rc}" -eq 0 ]]; then
        printf '  [PASS] %s\n' "${name}"
        PASS_COUNT=$((PASS_COUNT + 1))
    elif [[ "${rc}" -eq 77 ]]; then
        printf '  [SKIP] %s\n' "${name}"
        SKIP_COUNT=$((SKIP_COUNT + 1))
    else
        printf '  [FAIL] %s (exit %d)\n' "${name}" "${rc}"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAILED_TESTS+=("${name}")
    fi
}

# 1. Validate & diff bundled configs (read-only)
test_bundled_configs_validate_and_diff() {
    local out
    out="$("${ARCHDEVEL}" validate "${TEST_ROOT}/configs/simple")"
    assert_contains "${out}" "archdevel config valid" "configs/simple validate"
    out="$("${ARCHDEVEL}" diff "${TEST_ROOT}/configs/simple")"
    assert_contains "${out}" "archdevel diff (mode: additive)" "configs/simple diff"

    out="$("${ARCHDEVEL}" validate "${TEST_ROOT}/configs/sway-minimal")"
    assert_contains "${out}" "archdevel config valid" "configs/sway-minimal validate"
    out="$("${ARCHDEVEL}" diff "${TEST_ROOT}/configs/sway-minimal")"
    assert_contains "${out}" "archdevel diff (mode: additive)" "configs/sway-minimal diff"

    out="$("${ARCHDEVEL}" validate "${TEST_ROOT}/examples/cachyos-minimal")"
    assert_contains "${out}" "archdevel config valid" "examples/cachyos-minimal validate"
    out="$("${ARCHDEVEL}" diff "${TEST_ROOT}/examples/cachyos-minimal")"
    assert_contains "${out}" "archdevel diff (mode: additive)" "examples/cachyos-minimal diff"
}

# 2. Non-root apply refusal
test_non_root_refusal() {
    local out
    out="$(runuser -u nobody -- "${ARCHDEVEL}" validate "${FIXTURES}/01_files")"
    assert_contains "${out}" "archdevel config valid" "non-root validate should succeed"

    local err_out=""
    local rc=0
    err_out="$(runuser -u nobody -- "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --skip --state /tmp/nobody-state.json 2>&1)" || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        log_fail "non-root apply unexpectedly succeeded"
        return 1
    fi
    assert_contains "${err_out}" "must be run as root" "expected root privilege error"
}

# 3. Global files, merge override, mode drift, hooks, state & idempotency
test_global_files_mode_drift_and_idempotency() {
    local state="${STATE_DIR}/01_files.json"
    local hooks_log="/var/tmp/archdevel-test-hooks.log"
    rm -rf /etc/archdevel-test /var/lib/archdevel "${hooks_log}"

    "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip --state "${state}"

    assert_file_exists /etc/archdevel-test/inline.conf
    assert_eq "$(cat /etc/archdevel-test/inline.conf)" "inline-value=true" "inline.conf content (merged override)"
    assert_mode /etc/archdevel-test/inline.conf 0600

    assert_file_exists /etc/archdevel-test/from-source.conf
    assert_contains "$(cat /etc/archdevel-test/from-source.conf)" "hello from source file" "from-source.conf content"
    assert_mode /etc/archdevel-test/from-source.conf 0644

    [[ -L /etc/archdevel-test/link.conf ]] || { log_fail "link.conf is not a symlink"; return 1; }
    assert_eq "$(readlink /etc/archdevel-test/link.conf)" "/etc/archdevel-test/inline.conf" "symlink target"

    local hooks
    hooks="$(cat "${hooks_log}")"
    assert_contains "${hooks}" "inline_changed" "inline on_change"
    assert_contains "${hooks}" "source_changed" "source on_change"
    assert_contains "${hooks}" "link_changed" "symlink on_change"
    assert_contains "${hooks}" "module_post" "module post_apply"
    assert_contains "${hooks}" "post_apply" "init post_apply"

    assert_file_exists "${state}"
    assert_contains "$(cat "${state}")" "/etc/archdevel-test/inline.conf" "state tracks inline.conf"

    # Second diff must be empty; second apply must not re-fire on_change hooks.
    local diff_out
    diff_out="$("${ARCHDEVEL}" diff "${FIXTURES}/01_files" --state "${state}")"
    assert_contains "${diff_out}" "no changes required" "idempotent diff"

    : > "${hooks_log}"
    "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip --state "${state}"
    assert_eq "$(wc -l < "${hooks_log}" | tr -d ' ')" "0" "idempotent apply must not run hooks"

    # Mode-only drift detection and remediation.
    chmod 0644 /etc/archdevel-test/inline.conf
    diff_out="$("${ARCHDEVEL}" diff "${FIXTURES}/01_files" --state "${state}")"
    assert_contains "${diff_out}" "0644" "mode drift diff shows old mode"
    assert_contains "${diff_out}" "0600" "mode drift diff shows new mode"
    "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip --state "${state}"
    assert_mode /etc/archdevel-test/inline.conf 0600
    assert_contains "$(cat "${hooks_log}")" "inline_changed" "mode-only change triggers on_change"

    # Verify default /var/lib/archdevel/state.json works when --state is omitted.
    rm -f /etc/archdevel-test/inline.conf
    "${ARCHDEVEL}" apply "${FIXTURES}/01_files" --no-packages --skip
    assert_file_exists /var/lib/archdevel/state.json
    assert_file_exists /etc/archdevel-test/inline.conf
}

# 4. Interactive confirm/abort, conflict actions ([s]kip, [b]ackup, [d]iff+[o]verwrite),
#    skip-safe state tracking, and symlink overwrite safety.
test_interactive_conflicts_and_symlink_safety() {
    local state="${STATE_DIR}/02_conflicts.json"
    local hooks_log="/var/tmp/archdevel-test-conflict-hooks.log"
    rm -rf /etc/archdevel-test/conflict.conf /etc/archdevel-test/conflict.conf.bak "${hooks_log}" "${state}"
    mkdir -p /etc/archdevel-test
    printf 'custom-on-disk\n' > /etc/archdevel-test/conflict.conf

    # Top-level [y/N] abort
    printf 'n\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts" --no-packages --state "${state}" >/dev/null
    assert_eq "$(cat /etc/archdevel-test/conflict.conf)" "custom-on-disk" "abort preserves existing file"
    assert_file_missing "${state}"

    # Conflict [s]kip (must not add newly skipped file to managed_files)
    printf 's\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts" --no-packages --skip --state "${state}" >/dev/null
    assert_eq "$(cat /etc/archdevel-test/conflict.conf)" "custom-on-disk" "skip preserves existing file"
    assert_file_missing "${hooks_log}"
    assert_not_contains "$(cat "${state}")" "/etc/archdevel-test/conflict.conf" "skip-safe state excludes skipped file"

    # Conflict [b]ackup (preserves extension: conflict.conf.bak)
    printf 'b\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts" --no-packages --skip --state "${state}" >/dev/null
    assert_eq "$(cat /etc/archdevel-test/conflict.conf)" "declared-v1" "backup writes declared content"
    assert_file_exists /etc/archdevel-test/conflict.conf.bak
    assert_eq "$(cat /etc/archdevel-test/conflict.conf.bak)" "custom-on-disk" "backup preserves old content"
    assert_contains "$(cat "${hooks_log}")" "conflict_changed" "backup triggers on_change"
    assert_contains "$(cat "${state}")" "/etc/archdevel-test/conflict.conf" "applied file tracked in state"

    # Conflict [d]iff then [o]verwrite
    printf 'drift-again\n' > /etc/archdevel-test/conflict.conf
    local out
    out="$(printf 'd\no\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts" --no-packages --skip --state "${state}")"
    assert_contains "${out}" "-drift-again" "diff redisplays removed line"
    assert_eq "$(cat /etc/archdevel-test/conflict.conf)" "declared-v1" "overwrite replaces content"

    # Symlink-to-file overwrite safety (must not clobber symlink target)
    local real_target="/var/tmp/adtest-real-target.txt"
    local sym_path="/etc/archdevel-test/sym-target-test.conf"
    rm -f "${real_target}" "${sym_path}"
    printf 'preserve-me\n' > "${real_target}"
    ln -s "${real_target}" "${sym_path}"
    printf 'o\n' | "${ARCHDEVEL}" apply "${FIXTURES}/02_conflicts/symlink_replace" --no-packages --skip --state "${STATE_DIR}/02_sym.json" >/dev/null
    if [[ -L "${sym_path}" ]]; then
        log_fail "expected symlink to be replaced with a regular file"
        return 1
    fi
    assert_eq "$(cat "${sym_path}")" "replaced-regular" "replaced regular file content"
    assert_eq "$(cat "${real_target}")" "preserve-me" "original symlink target must remain untouched"
}

# 5. User creation, updates, nested ancestor chown, and $HOME dotfiles
test_users_and_nested_dotfiles() {
    local state="${STATE_DIR}/03_users.json"
    local hooks_log="/var/tmp/archdevel-user-hooks.log"
    rm -f "${hooks_log}" "${state}"

    "${ARCHDEVEL}" apply "${FIXTURES}/03_users/v1" --no-packages --skip --state "${state}"

    id adtest1 >/dev/null
    id adtest2 >/dev/null
    assert_contains "$(id -nG adtest1)" "wheel" "adtest1 in wheel"
    assert_eq "$(getent passwd adtest1 | cut -d: -f7)" "/bin/bash" "adtest1 v1 shell"

    # Nested ancestor chown check
    assert_file_exists /home/adtest1/.config/adtest/sub/app.conf
    assert_owner /home/adtest1/.config adtest1:adtest1
    assert_owner /home/adtest1/.config/adtest adtest1:adtest1
    assert_owner /home/adtest1/.config/adtest/sub adtest1:adtest1
    assert_owner /home/adtest1/.config/adtest/sub/app.conf adtest1:adtest1
    assert_mode /home/adtest1/.config/adtest/sub/app.conf 0600

    assert_file_exists /home/adtest1/.adtest_abs
    assert_owner /home/adtest1/.adtest_abs adtest1:adtest1
    assert_contains "$(cat "${hooks_log}")" "user_file_v1" "user file v1 hook"

    # Update user group, shell, and dotfile content
    printf 'o\n' | "${ARCHDEVEL}" apply "${FIXTURES}/03_users/v2" --no-packages --skip --state "${state}" >/dev/null
    assert_contains "$(id -nG adtest1)" "audio" "adtest1 added to audio"
    assert_eq "$(getent passwd adtest1 | cut -d: -f7)" "/bin/sh" "adtest1 v2 shell"
    assert_eq "$(cat /home/adtest1/.config/adtest/sub/app.conf)" "user-v2=true" "user dotfile v2 content"
    assert_contains "$(cat "${hooks_log}")" "user_file_v2" "user file v2 hook"

    local diff_out
    diff_out="$("${ARCHDEVEL}" diff "${FIXTURES}/03_users/v2" --state "${state}")"
    assert_contains "${diff_out}" "no changes required" "users v2 idempotent diff"
}

# 6. Systemd system and user units
test_systemd_system_and_user_units() {
    local state="${STATE_DIR}/04_systemd.json"
    rm -f /var/tmp/archdevel-systemd-ran "${state}"

    "${ARCHDEVEL}" apply "${FIXTURES}/04_systemd/enable" --no-packages --skip --state "${state}"
    systemctl is-enabled archdevel-test.service >/dev/null
    assert_file_exists /var/tmp/archdevel-systemd-ran

    local diff_out
    diff_out="$("${ARCHDEVEL}" diff "${FIXTURES}/04_systemd/enable" --state "${state}")"
    assert_contains "${diff_out}" "no changes required" "systemd enable idempotent diff"

    "${ARCHDEVEL}" apply "${FIXTURES}/04_systemd/disable" --no-packages --skip --state "${state}"
    if systemctl is-enabled archdevel-test.service >/dev/null 2>&1; then
        log_fail "archdevel-test.service should be disabled"
        return 1
    fi

    # User unit test (requires adtest1 and user systemd instance via lingering)
    if ! id adtest1 >/dev/null 2>&1; then
        useradd -m -s /bin/bash -G wheel adtest1
    fi
    if command -v loginctl >/dev/null 2>&1 && systemctl is-active systemd-logind >/dev/null 2>&1; then
        loginctl enable-linger adtest1
        local uid
        uid="$(id -u adtest1)"
        for _ in $(seq 1 15); do
            if [[ -S "/run/user/${uid}/bus" ]]; then
                break
            fi
            sleep 1
        done
        if [[ -S "/run/user/${uid}/bus" ]]; then
            local user_state="${STATE_DIR}/04_user_systemd.json"
            rm -f "/home/adtest1/.adtest-user-systemd-ran" "${user_state}"
            "${ARCHDEVEL}" apply "${FIXTURES}/04_systemd/user_unit" --no-packages --skip --state "${user_state}"
            systemctl --machine=adtest1@.host --user is-enabled archdevel-user-test.service >/dev/null
            assert_file_exists "/home/adtest1/.adtest-user-systemd-ran"
        else
            echo "  (note: user bus /run/user/${uid}/bus not ready; skipping user unit subcheck)"
        fi
    else
        echo "  (note: systemd-logind not active; skipping user unit subcheck)"
    fi
}

# 7. Custom package backends (root + as_user = true) and strict removal
test_custom_backends() {
    local root_db="/var/tmp/adtest-root.db"
    local user_dir="/var/tmp/adtest-user-dir"
    local user_db="${user_dir}/user.db"
    local user_log="${user_dir}/backend.log"
    local state="${STATE_DIR}/05_backends.json"

    if ! id adtest1 >/dev/null 2>&1; then
        useradd -m -s /bin/bash -G wheel adtest1
    fi

    rm -rf "${root_db}" "${user_dir}" "${state}"
    touch "${root_db}"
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

    "${ARCHDEVEL}" apply "${FIXTURES}/05_backends/v1" --offline --skip --state "${state}"
    assert_contains "$(cat "${root_db}")" "alpha" "mockroot alpha installed"
    assert_contains "$(cat "${root_db}")" "beta" "mockroot beta installed"
    assert_contains "$(cat "${user_db}")" "u-one" "mockuser u-one installed"
    assert_contains "$(cat "${user_log}")" "adtest1 install u-one" "mockuser ran as adtest1"

    "${ARCHDEVEL}" apply "${FIXTURES}/05_backends/v2" --offline --skip --state "${state}"
    assert_contains "$(cat "${root_db}")" "alpha" "mockroot alpha kept"
    assert_not_contains "$(cat "${root_db}")" "beta" "mockroot beta removed in strict mode"
    assert_not_contains "$(cat "${user_db}")" "u-one" "mockuser u-one removed in strict mode"

    rm -f /usr/local/bin/adtest-mock-pkg /usr/local/bin/adtest-mock-user-pkg
}

# 8. AUR privilege drop runs paru as the FIRST declared user
test_aur_privilege_drop() {
    local paru_log="/var/tmp/adtest-paru.log"
    local paru_stub="/usr/local/bin/paru"
    local state="${STATE_DIR}/06_aur.json"
    rm -f "${paru_log}" "${state}"
    touch "${paru_log}"
    chmod 0666 "${paru_log}"

    trap 'rm -f /usr/local/bin/paru' RETURN
    cat >"${paru_stub}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$(id -un) $*" >> /var/tmp/adtest-paru.log
echo "HOME=${HOME:-} XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-}" >> /var/tmp/adtest-paru.log
EOF
    chmod 0755 "${paru_stub}"

    "${ARCHDEVEL}" apply "${FIXTURES}/06_aur" --offline --skip --state "${state}"
    assert_contains "$(cat "${paru_log}")" "adtest1 -S --needed --noconfirm -- adtest-aur-pkg adtest-aur-pkg-two" "paru batched and invoked as first user"
    assert_contains "$(cat "${paru_log}")" "HOME=/home/adtest1 XDG_RUNTIME_DIR=" "runuser sanitized target user env"
}

# 9. Strict mode pruning (managed file, managed user, managed unit)
test_strict_mode_pruning() {
    local state="${STATE_DIR}/07_strict.json"
    local unmanaged="/etc/archdevel-test/unmanaged.conf"
    mkdir -p /etc/archdevel-test
    printf 'leave-me-alone\n' > "${unmanaged}"
    rm -f "${state}"

    "${ARCHDEVEL}" apply "${FIXTURES}/07_strict/v1" --offline --skip --state "${state}"
    assert_file_exists /etc/archdevel-test/strict-drop.conf
    id adstrict >/dev/null
    systemctl is-enabled archdevel-strict.service >/dev/null

    "${ARCHDEVEL}" apply "${FIXTURES}/07_strict/v2" --offline --skip --state "${state}"
    assert_file_missing /etc/archdevel-test/strict-drop.conf
    if id adstrict >/dev/null 2>&1; then
        log_fail "managed user adstrict should have been removed in strict mode"
        return 1
    fi
    if systemctl is-enabled archdevel-strict.service >/dev/null 2>&1; then
        log_fail "managed unit archdevel-strict.service should have been disabled in strict mode"
        return 1
    fi
    assert_file_exists "${unmanaged}"
    assert_eq "$(cat "${unmanaged}")" "leave-me-alone" "unmanaged file preserved"
}

# 10. Real pacman install and strict-mode removal
test_real_pacman_install_and_strict_remove() {
    if [[ "${OFFLINE}" -eq 1 ]]; then
        echo "  --offline specified; skipping live pacman test"
        return 77
    fi

    if ! pacman -Sy --noconfirm >/dev/null 2>&1; then
        echo "  pacman mirror sync unavailable; skipping live pacman test"
        return 77
    fi

    local state="${STATE_DIR}/08_pacman.json"
    rm -f "${state}"

    "${ARCHDEVEL}" apply "${FIXTURES}/08_pacman/install" --skip --state "${state}"
    pacman -Q tree >/dev/null

    local diff_out
    diff_out="$("${ARCHDEVEL}" diff "${FIXTURES}/08_pacman/install" --state "${state}")"
    assert_contains "${diff_out}" "no changes required" "pacman install idempotent diff"

    "${ARCHDEVEL}" apply "${FIXTURES}/08_pacman/remove" --offline --skip --state "${state}"
    if pacman -Q tree >/dev/null 2>&1; then
        log_fail "tree should have been removed by strict mode"
        return 1
    fi
}

# 11. Pre-commit validate_cmd rejection & atomic commit + binary file handling
test_validate_cmd_and_binary_files() {
    local state="${STATE_DIR}/09_validate.json"
    local target="/etc/archdevel-test/validated.conf"
    local blob="/etc/archdevel-test/blob.bin"
    rm -f "${target}" "${target}.bak" "${blob}" "${state}"
    mkdir -p /etc/archdevel-test
    printf 'existing-safe\n' > "${target}"

    local err_out=""
    local rc=0
    err_out="$(printf 'b\n' | "${ARCHDEVEL}" apply "${FIXTURES}/09_validate_and_binary/bad" --no-packages --skip --state "${state}" 2>&1)" || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        log_fail "invalid validate_cmd unexpectedly succeeded"
        return 1
    fi
    assert_contains "${err_out}" "validation failed" "validate_cmd error message"
    assert_eq "$(cat "${target}")" "existing-safe" "failed validation leaves live file untouched"
    assert_file_missing "${target}.bak"
    if ls /etc/archdevel-test/.archdevel.*.tmp >/dev/null 2>&1; then
        log_fail "leftover staged temp file found after failed validation"
        return 1
    fi

    printf 'o\n' | "${ARCHDEVEL}" apply "${FIXTURES}/09_validate_and_binary/good" --no-packages --skip --state "${state}" >/dev/null
    assert_eq "$(cat "${target}")" "VALID_MARKER=ok" "valid file committed atomically"
    assert_mode "${target}" 0640
    assert_file_exists "${blob}"

    local src_sum dst_sum
    src_sum="$(sha256sum "${FIXTURES}/09_validate_and_binary/good/files/blob.bin" | awk '{print $1}')"
    dst_sum="$(sha256sum "${blob}" | awk '{print $1}')"
    assert_eq "${dst_sum}" "${src_sum}" "binary file sha256 matches"

    local diff_out
    diff_out="$("${ARCHDEVEL}" diff "${FIXTURES}/09_validate_and_binary/good" --state "${state}")"
    assert_contains "${diff_out}" "no changes required" "binary file idempotent diff"
}

# 12. Hooks shown in diff + concurrent apply lockfile protection
test_diff_hooks_and_lockfile() {
    local state="${STATE_DIR}/12_hooks_lock.json"
    rm -rf /etc/archdevel-test/inline.conf /etc/archdevel-test/from-source.conf /etc/archdevel-test/link.conf "${state}" "${state}.lock"

    local diff_out
    diff_out="$("${ARCHDEVEL}" diff "${FIXTURES}/01_files" --state "${state}")"
    assert_contains "${diff_out}" "[hooks]" "diff shows hooks section"
    assert_contains "${diff_out}" "(on_change)" "diff labels on_change hooks"
    assert_contains "${diff_out}" "(post_apply)" "diff labels post_apply hooks"

    # Simulate an active apply process holding the lockfile (PID 1 is always alive).
    echo "1" > "${state}.lock"
    local err_out=""
    local rc=0
    err_out="$("${ARCHDEVEL}" apply "${FIXTURES}/01_files" --skip --state "${state}" 2>&1)" || rc=$?
    rm -f "${state}.lock"
    if [[ "${rc}" -eq 0 ]]; then
        log_fail "concurrent apply unexpectedly bypassed live lockfile"
        return 1
    fi
    assert_contains "${err_out}" "already running" "lockfile contention error"
}

# 13. Strict-mode failsafe blocks removing `base` or the last remaining kernel
test_strict_base_and_kernel_failsafe() {
    local state="${STATE_DIR}/13_failsafe.json"
    rm -f "${state}"

    local err_out=""
    local rc=0
    err_out="$("${ARCHDEVEL}" apply "${FIXTURES}/10_ordering_and_failsafe/base_remove" --offline --skip --state "${state}" 2>&1)" || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        log_fail "strict mode unexpectedly allowed removing base"
        return 1
    fi
    assert_contains "${err_out}" "base" "base failsafe error message"
    pacman -Q base >/dev/null

    rc=0
    err_out="$("${ARCHDEVEL}" apply "${FIXTURES}/10_ordering_and_failsafe/kernel_remove" --offline --skip --state "${state}" 2>&1)" || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        log_fail "strict mode unexpectedly allowed removing all kernels"
        return 1
    fi
    assert_contains "${err_out}" "kernel" "kernel failsafe error message"
}

# 14. Offline reinstall from /var/cache/pacman/pkg/
test_offline_cache_reinstall() {
    if [[ "${OFFLINE}" -eq 1 ]]; then
        if ! ls /var/cache/pacman/pkg/tree-*.pkg.tar.* >/dev/null 2>&1; then
            echo "  --offline and tree not cached; skipping offline cache reinstall test"
            return 77
        fi
    else
        pacman -Sw --noconfirm tree >/dev/null 2>&1 || {
            echo "  unable to download tree into cache; skipping offline cache reinstall test"
            return 77
        }
    fi

    if pacman -Q tree >/dev/null 2>&1; then
        pacman -Rns --noconfirm tree >/dev/null
    fi

    local state="${STATE_DIR}/14_offline.json"
    rm -f "${state}"
    "${ARCHDEVEL}" apply "${FIXTURES}/08_pacman/install" --offline --skip --state "${state}"
    pacman -Q tree >/dev/null
}

# 15. Companion Btrfs transactional wrapper (success + failure cleanup on Btrfs; preflight refusal otherwise)
test_btrfs_transactional() {
    local state="${STATE_DIR}/15_btrfs.json"
    local snap_dir="/var/tmp/archdevel-btrfs-snaps"
    local tx_file="/etc/archdevel-test/btrfs-tx.conf"
    local tx_bad_file="/etc/archdevel-test/btrfs-tx-bad.conf"
    local btrfs_wrapper="${TEST_ROOT}/scripts/archdevel-btrfs-tx.sh"
    rm -f "${state}" "${tx_file}" "${tx_bad_file}"
    rm -rf "${snap_dir}"

    local fstype
    fstype="$(findmnt -n -o FSTYPE / 2>/dev/null || echo unknown)"
    if [[ "${fstype}" != "btrfs" ]]; then
        local err_out=""
        local rc=0
        err_out="$(ARCHDEVEL_BIN="${ARCHDEVEL}" "${btrfs_wrapper}" "${FIXTURES}/01_files" --skip --state "${state}" 2>&1)" || rc=$?
        if [[ "${rc}" -eq 0 ]]; then
            log_fail "archdevel-btrfs-tx.sh unexpectedly succeeded on ${fstype} root"
            return 1
        fi
        assert_contains "${err_out}" "Btrfs" "Btrfs requirement error message"
        return 0
    fi

    # Success path with --no-switch: snapshot has file, live root does NOT.
    ARCHDEVEL_BIN="${ARCHDEVEL}" "${btrfs_wrapper}" "${FIXTURES}/11_btrfs_tx" \
        --no-switch \
        --snapshot-dir "${snap_dir}" \
        --no-packages --skip --state "${state}"

    assert_file_missing "${tx_file}"
    local created_snap
    created_snap="$(find "${snap_dir}" -maxdepth 1 -mindepth 1 -name 'tx-*' | head -n 1)"
    if [[ -z "${created_snap}" ]]; then
        log_fail "expected transactional snapshot under ${snap_dir}"
        return 1
    fi
    assert_file_exists "${created_snap}${tx_file}"
    assert_eq "$(cat "${created_snap}${tx_file}")" "committed-in-btrfs-snapshot" "file written inside snapshot"
    btrfs subvolume delete "${created_snap}" >/dev/null

    # Failure path: failed apply must discard the snapshot cleanly.
    local fail_rc=0
    set +e
    ARCHDEVEL_BIN="${ARCHDEVEL}" "${btrfs_wrapper}" "${FIXTURES}/11_btrfs_tx_bad" \
        --no-switch \
        --snapshot-dir "${snap_dir}" \
        --no-packages --skip --state "${state}" </dev/null >/dev/null 2>&1
    fail_rc=$?
    set -e
    if [[ "${fail_rc}" -eq 0 ]]; then
        log_fail "expected failing Btrfs transaction to return non-zero"
        return 1
    fi
    local leftover
    leftover="$(find "${snap_dir}" -maxdepth 1 -mindepth 1 -name 'tx-*' | head -n 1 || true)"
    if [[ -n "${leftover}" ]]; then
        btrfs subvolume delete "${leftover}" >/dev/null || true
        log_fail "failed Btrfs transaction left snapshot behind: ${leftover}"
        return 1
    fi
    rm -rf "${snap_dir}"
}

# 16. Boot-only system units, global user units, and bus-less per-user unit enable/disable
test_systemd_boot_only_and_global_user() {
    local state="${STATE_DIR}/16_systemd_graphical.json"
    rm -f /var/tmp/archdevel-bootonly-ran "${state}"

    "${ARCHDEVEL}" apply "${FIXTURES}/12_systemd_graphical/enable" --no-packages --skip --state "${state}"

    systemctl is-enabled archdevel-bootonly.service >/dev/null
    assert_file_missing /var/tmp/archdevel-bootonly-ran

    systemctl --global is-enabled archdevel-global-user.service >/dev/null
    runuser -u adnobus -- env -u XDG_RUNTIME_DIR -u DBUS_SESSION_BUS_ADDRESS systemctl --user --root=/ is-enabled archdevel-nobus.service >/dev/null
    assert_file_exists /home/adnobus/.config/systemd/user/default.target.wants/archdevel-nobus.service
    assert_eq "$(readlink /home/adnobus/.config/systemd/user/default.target.wants/archdevel-nobus.service)" "/home/adnobus/.config/systemd/user/archdevel-nobus.service" "bus-less user unit symlink target"

    local diff_out
    diff_out="$("${ARCHDEVEL}" diff "${FIXTURES}/12_systemd_graphical/enable" --state "${state}")"
    assert_contains "${diff_out}" "no changes required" "graphical systemd enable idempotent diff"

    "${ARCHDEVEL}" apply "${FIXTURES}/12_systemd_graphical/disable" --no-packages --skip --state "${state}"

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

# 17. Built-in Lua serializers, --boot-only flag, and read-only archdevel init
test_serializers_boot_only_and_init() {
    local state="${STATE_DIR}/17_serializers.json"
    local init_directory="/var/tmp/archdevel-init-test"
    rm -rf /var/tmp/archdevel-flag-bootonly-ran "${init_directory}" "${state}"

    "${ARCHDEVEL}" apply "${FIXTURES}/13_serializers_and_boot_only" --no-packages --boot-only --skip --state "${state}"

    assert_contains "$(cat /etc/archdevel-test/serialized.json)" '"app": "archdevel"' "serialized json app"
    assert_contains "$(cat /etc/archdevel-test/serialized.json)" '"enabled": true' "serialized json enabled"
    assert_contains "$(cat /etc/archdevel-test/serialized.ini)" "[main]" "serialized ini section"
    assert_contains "$(cat /etc/archdevel-test/serialized.ini)" "item = alpha" "serialized ini repeated key"
    assert_contains "$(cat /etc/archdevel-test/serialized.toml)" "[default_session]" "serialized toml section"
    assert_contains "$(cat /etc/archdevel-test/serialized.toml)" 'command = "sway"' "serialized toml value"

    systemctl is-enabled archdevel-flag-bootonly.service >/dev/null
    assert_file_missing /var/tmp/archdevel-flag-bootonly-ran

    "${TEST_ROOT}/scripts/archdevel-init.sh" "${init_directory}" --with-systemd
    "${ARCHDEVEL}" validate "${init_directory}" >/dev/null
    assert_contains "$(cat "${init_directory}/profiles/packages.lua")" "pacman = {" "init packages lua has pacman table"
    assert_contains "$(cat "${init_directory}/init.lua")" "archdevel-flag-bootonly.service" "init lua includes enabled unit"

    systemctl disable archdevel-flag-bootonly.service >/dev/null 2>&1 || true
    rm -rf "${init_directory}"
}

run_test "01_bundled_configs_validate_and_diff" test_bundled_configs_validate_and_diff
run_test "02_non_root_refusal" test_non_root_refusal
run_test "03_global_files_mode_drift_and_idempotency" test_global_files_mode_drift_and_idempotency
run_test "04_interactive_conflicts_and_symlink_safety" test_interactive_conflicts_and_symlink_safety
run_test "05_users_and_nested_dotfiles" test_users_and_nested_dotfiles
run_test "06_systemd_system_and_user_units" test_systemd_system_and_user_units
run_test "07_custom_backends" test_custom_backends
run_test "08_aur_privilege_drop" test_aur_privilege_drop
run_test "09_strict_mode_pruning" test_strict_mode_pruning
run_test "10_real_pacman_install_and_strict_remove" test_real_pacman_install_and_strict_remove
run_test "11_validate_cmd_and_binary_files" test_validate_cmd_and_binary_files
run_test "12_diff_hooks_and_lockfile" test_diff_hooks_and_lockfile
run_test "13_strict_base_and_kernel_failsafe" test_strict_base_and_kernel_failsafe
run_test "14_offline_cache_reinstall" test_offline_cache_reinstall
run_test "15_btrfs_transactional" test_btrfs_transactional
run_test "16_systemd_boot_only_and_global_user" test_systemd_boot_only_and_global_user
run_test "17_serializers_boot_only_and_init" test_serializers_boot_only_and_init

printf '\n=== Summary ===\n'
printf 'Passed:  %d\n' "${PASS_COUNT}"
printf 'Skipped: %d\n' "${SKIP_COUNT}"
printf 'Failed:  %d\n' "${FAIL_COUNT}"

if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    printf 'Failed tests: %s\n' "${FAILED_TESTS[*]}" >&2
    exit 1
fi
