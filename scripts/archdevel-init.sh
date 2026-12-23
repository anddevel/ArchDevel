#!/usr/bin/env bash
set -euo pipefail

OUTPUT_DIRECTORY=""
LEAF_ONLY=0
WITH_SYSTEMD=0
FORCE=0

usage() {
    echo "Usage: archdevel-init.sh <output-dir> [--leaf-only] [--with-systemd] [--force]"
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --leaf-only)
            LEAF_ONLY=1
            shift
            ;;
        --with-systemd)
            WITH_SYSTEMD=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "error: unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            if [[ -z "${OUTPUT_DIRECTORY}" ]]; then
                OUTPUT_DIRECTORY="$1"
            else
                echo "error: unexpected argument: $1" >&2
                usage >&2
                exit 1
            fi
            shift
            ;;
    esac
done

if [[ -z "${OUTPUT_DIRECTORY}" ]]; then
    echo "error: output directory is required" >&2
    usage >&2
    exit 1
fi

INIT_FILE_PATH="${OUTPUT_DIRECTORY}/init.lua"
PROFILES_DIRECTORY="${OUTPUT_DIRECTORY}/profiles"
PACKAGES_FILE_PATH="${PROFILES_DIRECTORY}/packages.lua"

if [[ "${FORCE}" -eq 0 ]]; then
    if [[ -e "${INIT_FILE_PATH}" ]]; then
        echo "error: refusing to overwrite existing file ${INIT_FILE_PATH} (re-run with --force)" >&2
        exit 1
    fi
    if [[ -e "${PACKAGES_FILE_PATH}" ]]; then
        echo "error: refusing to overwrite existing file ${PACKAGES_FILE_PATH} (re-run with --force)" >&2
        exit 1
    fi
fi

lua_string_literal() {
    local raw_text="$1"
    raw_text="${raw_text//\\/\\\\}"
    raw_text="${raw_text//\"/\\\"}"
    raw_text="${raw_text//$'\n'/\\n}"
    raw_text="${raw_text//$'\r'/\\r}"
    raw_text="${raw_text//$'\t'/\\t}"
    printf '"%s"' "${raw_text}"
}

query_pacman_packages() {
    local query_flag="$1"
    local query_output=""
    local query_status=0
    query_output="$(LC_ALL=C pacman "${query_flag}" 2>&1)" || query_status=$?
    if [[ "${query_status}" -ne 0 ]]; then
        if [[ -z "${query_output//[[:space:]]/}" ]]; then
            return 0
        fi
        echo "error: pacman ${query_flag} failed with status ${query_status}: ${query_output}" >&2
        exit 1
    fi
    printf '%s\n' "${query_output}" | sed '/^[[:space:]]*$/d' | LC_ALL=C sort -u
}

detect_aur_helper() {
    local helper_name
    for helper_name in paru yay pikaur trizen; do
        if command -v "${helper_name}" >/dev/null 2>&1; then
            printf '%s' "${helper_name}"
            return 0
        fi
    done
    printf 'paru'
}

is_display_manager_unit() {
    case "$1" in
        greetd.service|sddm.service|gdm.service|lightdm.service|ly.service|lxdm.service)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

if [[ "${LEAF_ONLY}" -eq 1 ]]; then
    NATIVE_FLAG="-Qqettn"
    FOREIGN_FLAG="-Qqettm"
else
    NATIVE_FLAG="-Qqen"
    FOREIGN_FLAG="-Qqem"
fi

mapfile -t NATIVE_PACKAGES < <(query_pacman_packages "${NATIVE_FLAG}")
mapfile -t FOREIGN_PACKAGES < <(query_pacman_packages "${FOREIGN_FLAG}")
AUR_HELPER="$(detect_aur_helper)"

# Parse human users (UID 1000..65533, excluding nologin/false, excluding primary group).
declare -A GROUP_NAME_BY_ID=()
declare -A SUPPLEMENTARY_GROUPS_BY_USER=()
while IFS=':' read -r group_name _group_pass group_id group_members; do
    [[ -n "${group_name}" && -n "${group_id}" ]] || continue
    GROUP_NAME_BY_ID["${group_id}"]="${group_name}"
    IFS=',' read -ra member_array <<< "${group_members}"
    for member_name in "${member_array[@]}"; do
        member_name="${member_name#"${member_name%%[![:space:]]*}"}"
        member_name="${member_name%"${member_name##*[![:space:]]}"}"
        [[ -n "${member_name}" ]] || continue
        if [[ -n "${SUPPLEMENTARY_GROUPS_BY_USER[${member_name}]:-}" ]]; then
            SUPPLEMENTARY_GROUPS_BY_USER["${member_name}"]+=$'\n'"${group_name}"
        else
            SUPPLEMENTARY_GROUPS_BY_USER["${member_name}"]="${group_name}"
        fi
    done
done < /etc/group

USER_NAMES=()
USER_SHELLS=()
USER_GROUPS_LIST=()
while IFS=':' read -r username _user_pass user_id primary_group_id _gecos _home login_shell; do
    [[ -n "${username}" && "${user_id}" =~ ^[0-9]+$ ]] || continue
    if (( user_id < 1000 || user_id >= 65534 )); then
        continue
    fi
    if [[ "${login_shell}" == */nologin || "${login_shell}" == */false ]]; then
        continue
    fi
    primary_group_name="${GROUP_NAME_BY_ID[${primary_group_id}]:-}"
    filtered_groups=""
    if [[ -n "${SUPPLEMENTARY_GROUPS_BY_USER[${username}]:-}" ]]; then
        mapfile -t raw_groups < <(printf '%s\n' "${SUPPLEMENTARY_GROUPS_BY_USER[${username}]}" | LC_ALL=C sort -u)
        formatted_items=()
        for group_name in "${raw_groups[@]}"; do
            [[ -n "${group_name}" && "${group_name}" != "${primary_group_name}" ]] || continue
            formatted_items+=("$(lua_string_literal "${group_name}")")
        done
        if [[ "${#formatted_items[@]}" -gt 0 ]]; then
            filtered_groups="$(IFS=', '; printf '%s' "${formatted_items[*]}")"
            filtered_groups="${filtered_groups//,/, }"
        fi
    fi
    USER_NAMES+=("${username}")
    USER_SHELLS+=("${login_shell}")
    USER_GROUPS_LIST+=("${filtered_groups}")
done < /etc/passwd

ENABLED_SERVICES=()
BOOT_ONLY_SERVICES=()
if [[ "${WITH_SYSTEMD}" -eq 1 ]]; then
    if systemd_output="$(LC_ALL=C systemctl list-unit-files --type=service --state=enabled --no-legend --no-pager 2>/dev/null)"; then
        while read -r unit_name _rest; do
            [[ -n "${unit_name}" && "${unit_name}" != *"@."* ]] || continue
            if is_display_manager_unit "${unit_name}"; then
                BOOT_ONLY_SERVICES+=("${unit_name}")
            else
                ENABLED_SERVICES+=("${unit_name}")
            fi
        done <<< "${systemd_output}"
        if [[ "${#ENABLED_SERVICES[@]}" -gt 0 ]]; then
            mapfile -t ENABLED_SERVICES < <(printf '%s\n' "${ENABLED_SERVICES[@]}" | LC_ALL=C sort -u)
        fi
        if [[ "${#BOOT_ONLY_SERVICES[@]}" -gt 0 ]]; then
            mapfile -t BOOT_ONLY_SERVICES < <(printf '%s\n' "${BOOT_ONLY_SERVICES[@]}" | LC_ALL=C sort -u)
        fi
    else
        echo "warning: systemctl list-unit-files failed; omitting systemd units" >&2
    fi
fi

mkdir -p "${PROFILES_DIRECTORY}"

{
    printf 'return {\n'
    if [[ "${#FOREIGN_PACKAGES[@]}" -gt 0 && "${#USER_NAMES[@]}" -gt 0 ]]; then
        printf '  backends = {\n'
        printf '    aur = {\n'
        printf '      install_cmd = { %s, "-S", "--needed", "--noconfirm", "--", "{pkgs}" },\n' "$(lua_string_literal "${AUR_HELPER}")"
        printf '      as_user = true,\n'
        printf '      uses_pacman_db = true,\n'
        printf '    },\n'
        printf '  },\n\n'
    fi
    printf '  packages = {\n'
    printf '    pacman = {\n'
    if [[ "${#NATIVE_PACKAGES[@]}" -gt 0 ]]; then
        for package_name in "${NATIVE_PACKAGES[@]}"; do
            printf '      %s,\n' "$(lua_string_literal "${package_name}")"
        done
    fi
    printf '    },\n'
    if [[ "${#FOREIGN_PACKAGES[@]}" -gt 0 ]]; then
        printf '\n'
        if [[ "${#USER_NAMES[@]}" -gt 0 ]]; then
            printf '    extra = {\n'
            printf '      aur = {\n'
            for package_name in "${FOREIGN_PACKAGES[@]}"; do
                printf '        %s,\n' "$(lua_string_literal "${package_name}")"
            done
            printf '      },\n'
            printf '    },\n'
        else
            printf '    -- Foreign/AUR packages detected, but no human user (UID 1000-65533) was found.\n'
            printf '    -- An `as_user = true` AUR backend requires at least one user declared in init.lua.\n'
            printf '    -- extra = {\n'
            printf '    --   aur = {\n'
            for package_name in "${FOREIGN_PACKAGES[@]}"; do
                printf '    --     %s,\n' "$(lua_string_literal "${package_name}")"
            done
            printf '    --   },\n'
            printf '    -- },\n'
        fi
    fi
    printf '  },\n'
    printf '}\n'
} > "${PACKAGES_FILE_PATH}"

{
    printf 'local packages = require("profiles.packages")\n\n'
    printf 'return archdevel.merge(packages, {\n'
    printf '  -- Start in "additive" mode. Override on the CLI with `--mode strict` once ready.\n'
    printf '  mode = "additive",\n\n'
    if [[ "${#USER_NAMES[@]}" -eq 0 ]]; then
        printf '  users = {},\n\n'
    else
        printf '  users = {\n'
        for index in "${!USER_NAMES[@]}"; do
            printf '    {\n'
            printf '      name = %s,\n' "$(lua_string_literal "${USER_NAMES[${index}]}")"
            if [[ -z "${USER_GROUPS_LIST[${index}]}" ]]; then
                printf '      groups = {},\n'
            else
                printf '      groups = { %s },\n' "${USER_GROUPS_LIST[${index}]}"
            fi
            printf '      shell = %s,\n' "$(lua_string_literal "${USER_SHELLS[${index}]}")"
            printf '      create_home = true,\n'
            printf '      -- files = archdevel.dir_files("files/home", "."),\n'
            printf '    },\n'
        done
        printf '  },\n\n'
    fi
    printf '  -- Add managed /etc files explicitly; init never copies live files automatically.\n'
    printf '  files = {},\n\n'
    printf '  systemd = {\n'
    if [[ "${#ENABLED_SERVICES[@]}" -eq 0 ]]; then
        printf '    enable = {},\n'
    else
        printf '    enable = {\n'
        for unit_name in "${ENABLED_SERVICES[@]}"; do
            printf '      %s,\n' "$(lua_string_literal "${unit_name}")"
        done
        printf '    },\n'
    fi
    if [[ "${#BOOT_ONLY_SERVICES[@]}" -eq 0 ]]; then
        printf '    enable_boot_only = {},\n'
    else
        printf '    enable_boot_only = {\n'
        for unit_name in "${BOOT_ONLY_SERVICES[@]}"; do
            printf '      %s,\n' "$(lua_string_literal "${unit_name}")"
        done
        printf '    },\n'
    fi
    printf '  },\n\n'
    printf '  hooks = {\n'
    printf '    post_apply = {},\n'
    printf '  },\n'
    printf '})\n'
} > "${INIT_FILE_PATH}"

TOTAL_SERVICE_COUNT=$(( ${#ENABLED_SERVICES[@]} + ${#BOOT_ONLY_SERVICES[@]} ))
printf 'archdevel init complete\n'
printf '  init file:        %s\n' "${INIT_FILE_PATH}"
printf '  packages profile: %s\n' "${PACKAGES_FILE_PATH}"
printf '  native packages:  %d\n' "${#NATIVE_PACKAGES[@]}"
printf '  foreign packages: %d\n' "${#FOREIGN_PACKAGES[@]}"
printf '  users:            %d\n' "${#USER_NAMES[@]}"
printf '  systemd units:    %d\n' "${TOTAL_SERVICE_COUNT}"
printf '\nNext steps:\n'
printf '  archdevel validate %s\n' "${OUTPUT_DIRECTORY}"
printf '  archdevel diff %s\n' "${OUTPUT_DIRECTORY}"
