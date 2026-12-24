local btrfs_apply_module = {}

local args_module = require("archdevel.args")
local starter_module = require("archdevel.starter")

local DEFAULT_SNAPSHOT_DIRECTORY = "/.snapshots/archdevel"
local DEFAULT_STATE_PATH = "/var/lib/archdevel/state.json"
local DEFAULT_CONSOLE_MODE = "pipe"
local TRANSACTION_LOCK_PATH = "/run/archdevel-tx.lock"
local PACMAN_CACHE_DIRECTORY = "/var/cache/pacman/pkg"
local CONTAINER_CONFIG_MOUNT = "/var/tmp/archdevel-tx-config"
local CONTAINER_LIB_MOUNT = "/var/tmp/archdevel-tx-lib"
local CONTAINER_BINARY_PATH = "/var/tmp/archdevel-tx-bin"
local IN_BTRFS_TRANSACTION_ENV_VAR = "ARCHDEVEL_IN_BTRFS_TRANSACTION"
local ARCHDEVEL_BIN_ENV_VAR = "ARCHDEVEL_BIN"
local ARCHDEVEL_LIB_ENV_VAR = "ARCHDEVEL_LIB"
local PROC_MOUNTS_PATH = "/proc/mounts"
local PROC_SELF_EXE_PATH = "/proc/self/exe"
local PROC_SELF_PATH = "/proc/self"
local STAGED_BINARY_MODE = "0755"

local BTRFS_APPLY_FLAG_SCHEMA = {
    ["snapshot-dir"] = "string",
    ["btrfs-snapshot-dir"] = "string",
    ["no-switch"] = "bool",
    ["btrfs-no-switch"] = "bool",
    console = "string",
    mode = "string",
    state = "string",
    skip = "bool",
    offline = "bool",
    ["no-packages"] = "bool",
    ["boot-only"] = "bool",
    color = "string",
    ["no-pager"] = "bool",
}


local function resolve_dependencies(options_table)
    local provider_options = options_table or {}
    return {
        exec_fn = provider_options.exec_fn or core.exec,
        read_fn = provider_options.read_fn or core.read,
        stat_fn = provider_options.stat_fn or core.stat,
        write_atomic_fn = provider_options.write_atomic_fn or core.write_atomic,
        remove_fn = provider_options.remove_fn or core.remove,
        realpath_fn = provider_options.realpath_fn or core.realpath,
        is_root_fn = provider_options.is_root_fn or core.is_root,
        with_lock_fn = provider_options.with_lock_fn or core.with_lock,
        env_getter = provider_options.env_getter or os.getenv,
        time_fn = provider_options.time_fn or os.time,
        stdout_writer = provider_options.stdout_writer or function(message_text)
            io.write(message_text)
        end,
        stderr_writer = provider_options.stderr_writer or function(message_text)
            io.stderr:write(message_text)
        end,
    }
end


local function trim_whitespace(raw_text)
    if type(raw_text) ~= "string" then
        return ""
    end
    return string.match(raw_text, "^%s*(.-)%s*$") or ""
end


local function strip_trailing_slashes(directory_path)
    if directory_path == "/" then
        return "/"
    end
    local stripped_path = string.gsub(directory_path, "/+$", "")
    if stripped_path == "" then
        return "/"
    end
    return stripped_path
end


local function parent_directory(file_path)
    local normalized_path = strip_trailing_slashes(file_path)
    if normalized_path == "/" then
        return "/"
    end
    local stripped_parent = string.match(normalized_path, "^(.*)/[^/]+$")
    if stripped_parent == nil then
        return "."
    elseif stripped_parent == "" then
        return "/"
    end
    return stripped_parent
end


local function basename_of(file_path)
    local normalized_path = strip_trailing_slashes(file_path)
    if normalized_path == "/" then
        return "/"
    end
    return string.match(normalized_path, "([^/]+)$") or normalized_path
end


local function resolve_current_pid(dependencies)
    local self_metadata = dependencies.stat_fn(PROC_SELF_PATH)
    if self_metadata ~= nil
        and type(self_metadata.target) == "string"
        and string.match(self_metadata.target, "^%d+$") ~= nil
    then
        return self_metadata.target
    end
    return "0"
end


local function resolve_host_binary(dependencies)
    local env_binary = dependencies.env_getter(ARCHDEVEL_BIN_ENV_VAR)
    local candidate_binary_path = nil
    if env_binary ~= nil and env_binary ~= "" then
        candidate_binary_path = starter_module.find_executable_in_path(env_binary, dependencies)
        if candidate_binary_path == nil then
            return nil, "archdevel btrfs-apply could not locate executable '" .. env_binary .. "' from " .. ARCHDEVEL_BIN_ENV_VAR
        end
    else
        candidate_binary_path = PROC_SELF_EXE_PATH
    end

    local canonical_binary_path, realpath_error = dependencies.realpath_fn(candidate_binary_path)
    if canonical_binary_path == nil then
        return nil,
            "failed to resolve archdevel binary path '" .. candidate_binary_path .. "': " .. tostring(realpath_error)
    end
    return canonical_binary_path, nil
end


function btrfs_apply_module.parse_mounts_table(proc_mounts_text)
    local mount_fstype_by_target = {}
    if type(proc_mounts_text) ~= "string" then
        return mount_fstype_by_target
    end
    for raw_line in string.gmatch(proc_mounts_text .. "\n", "(.-)\n") do
        local trimmed_line = trim_whitespace(raw_line)
        if trimmed_line ~= "" then
            local _source, mount_target, filesystem_type = string.match(trimmed_line, "^(%S+)%s+(%S+)%s+(%S+)")
            if mount_target ~= nil and filesystem_type ~= nil then
                mount_fstype_by_target[mount_target] = filesystem_type
            end
        end
    end
    return mount_fstype_by_target
end


function btrfs_apply_module.parse_subvolume_id(subvolume_show_stdout)
    if type(subvolume_show_stdout) ~= "string" then
        return nil
    end
    for raw_line in string.gmatch(subvolume_show_stdout .. "\n", "(.-)\n") do
        local subvolume_id = string.match(raw_line, "^%s*Subvolume ID:%s*(%d+)%s*$")
        if subvolume_id ~= nil then
            return subvolume_id
        end
    end
    return nil
end


function btrfs_apply_module.build_forwarded_apply_arguments(
    parsed_flags,
    passthrough_arguments,
    container_config_argument,
    state_path
)
    local forwarded_arguments = {
        "apply",
        container_config_argument,
        "--state",
        state_path,
    }

    if parsed_flags.mode ~= nil then
        table.insert(forwarded_arguments, "--mode")
        table.insert(forwarded_arguments, parsed_flags.mode)
    end
    if parsed_flags.skip == true then
        table.insert(forwarded_arguments, "--skip")
    end
    if parsed_flags.offline == true then
        table.insert(forwarded_arguments, "--offline")
    end
    if parsed_flags["no-packages"] == true then
        table.insert(forwarded_arguments, "--no-packages")
    end
    if parsed_flags["boot-only"] == true then
        table.insert(forwarded_arguments, "--boot-only")
    end
    if parsed_flags.color ~= nil then
        table.insert(forwarded_arguments, "--color")
        table.insert(forwarded_arguments, parsed_flags.color)
    end
    if parsed_flags["no-pager"] == true then
        table.insert(forwarded_arguments, "--no-pager")
    end

    if passthrough_arguments ~= nil then
        for argument_index = 1, #passthrough_arguments do
            table.insert(forwarded_arguments, passthrough_arguments[argument_index])
        end
    end
    return forwarded_arguments
end


local function format_command_failure(command_label, exec_result, spawn_error)
    if exec_result == nil then
        return "failed to run " .. command_label .. ": " .. tostring(spawn_error)
    end
    local error_detail = trim_whitespace(exec_result.stderr or "")
    if error_detail == "" then
        error_detail = trim_whitespace(exec_result.stdout or "")
    end
    if error_detail ~= "" then
        return command_label .. " failed with status " .. tostring(exec_result.code) .. ": " .. error_detail
    end
    return command_label .. " failed with status " .. tostring(exec_result.code)
end


function btrfs_apply_module.run(subcommand_arguments, options_table)
    local dependencies = resolve_dependencies(options_table)
    local parsed_arguments, parse_error = args_module.parse(subcommand_arguments, BTRFS_APPLY_FLAG_SCHEMA)
    if parsed_arguments == nil then
        dependencies.stderr_writer("error: " .. tostring(parse_error) .. "\n")
        return 1
    end
    if #parsed_arguments.positionals ~= 1 then
        dependencies.stderr_writer(
            "error: usage: archdevel btrfs-apply <config> [--snapshot-dir PATH] [--no-switch] [--console MODE] [--mode additive|strict] [--state PATH] [--skip] [--offline] [--no-packages] [--boot-only] [--color auto|always|never] [--no-pager] [-- <apply-args...>]\n"
        )
        return 1
    end

    local config_path = parsed_arguments.positionals[1]
    local parsed_flags = parsed_arguments.flags
    local raw_snapshot_directory = parsed_flags["snapshot-dir"]
        or parsed_flags["btrfs-snapshot-dir"]
        or DEFAULT_SNAPSHOT_DIRECTORY
    local snapshot_directory = strip_trailing_slashes(raw_snapshot_directory)
    local no_switch = parsed_flags["no-switch"] == true or parsed_flags["btrfs-no-switch"] == true
    local state_path = parsed_flags.state or DEFAULT_STATE_PATH
    local console_mode = parsed_flags.console or DEFAULT_CONSOLE_MODE

    if string.sub(state_path, 1, 1) ~= "/" then
        dependencies.stderr_writer(
            "error: --state must be an absolute path inside the snapshot (got '" .. state_path .. "')\n"
        )
        return 1
    end
    if trim_whitespace(console_mode) == "" then
        dependencies.stderr_writer("error: --console mode must not be empty\n")
        return 1
    end

    if not dependencies.is_root_fn() then
        dependencies.stderr_writer("error: archdevel btrfs-apply must be run as root\n")
        return 1
    end
    if dependencies.env_getter(IN_BTRFS_TRANSACTION_ENV_VAR) == "1" then
        dependencies.stderr_writer("error: refusing to nest archdevel btrfs-apply inside an active transaction\n")
        return 1
    end

    local proc_mounts_text, mounts_read_error = dependencies.read_fn(PROC_MOUNTS_PATH)
    if proc_mounts_text == nil then
        dependencies.stderr_writer(
            "error: failed to read " .. PROC_MOUNTS_PATH .. ": " .. tostring(mounts_read_error) .. "\n"
        )
        return 1
    end
    local mounts_by_target = btrfs_apply_module.parse_mounts_table(proc_mounts_text)
    if mounts_by_target["/"] ~= "btrfs" then
        dependencies.stderr_writer("error: archdevel btrfs-apply requires '/' to be mounted on a Btrfs filesystem\n")
        return 1
    end
    if mounts_by_target["/boot"] ~= nil or mounts_by_target["/efi"] ~= nil then
        dependencies.stderr_writer(
            "==> Warning: /boot (or /efi) is on a separate mountpoint and will NOT be snapshotted.\n"
                .. "    Kernel/initramfs updates inside the Btrfs snapshot won't be reflected on /boot automatically.\n"
        )
    end

    local required_binaries = { "btrfs", "systemd-nspawn" }
    for binary_index = 1, #required_binaries do
        local required_binary = required_binaries[binary_index]
        if starter_module.find_executable_in_path(required_binary, dependencies) == nil then
            dependencies.stderr_writer(
                "error: archdevel btrfs-apply requires '" .. required_binary .. "' to be installed and in PATH\n"
            )
            return 1
        end
    end

    local resolved_binary_path, binary_error = resolve_host_binary(dependencies)
    if resolved_binary_path == nil then
        dependencies.stderr_writer("error: " .. tostring(binary_error) .. "\n")
        return 1
    end

    local canonical_config_path, config_realpath_error = dependencies.realpath_fn(config_path)
    if canonical_config_path == nil then
        dependencies.stderr_writer(
            "error: failed to resolve config path '" .. config_path .. "': " .. tostring(config_realpath_error) .. "\n"
        )
        return 1
    end
    local config_metadata, config_stat_error = dependencies.stat_fn(canonical_config_path, true)
    if config_metadata == nil then
        dependencies.stderr_writer(
            "error: failed to stat config path '" .. canonical_config_path .. "': " .. tostring(config_stat_error) .. "\n"
        )
        return 1
    end

    local bind_source_directory
    local container_config_argument
    if config_metadata.kind == "dir" then
        bind_source_directory = canonical_config_path
        container_config_argument = CONTAINER_CONFIG_MOUNT
    else
        bind_source_directory = parent_directory(canonical_config_path)
        container_config_argument = CONTAINER_CONFIG_MOUNT .. "/" .. basename_of(canonical_config_path)
    end

    local env_lib_directory = dependencies.env_getter(ARCHDEVEL_LIB_ENV_VAR)
    local canonical_lib_directory = nil
    if env_lib_directory ~= nil and env_lib_directory ~= "" then
        local lib_metadata, lib_stat_error = dependencies.stat_fn(env_lib_directory, true)
        if lib_stat_error ~= nil then
            dependencies.stderr_writer(
                "error: failed to stat " .. ARCHDEVEL_LIB_ENV_VAR .. " directory '" .. env_lib_directory .. "': " .. tostring(lib_stat_error) .. "\n"
            )
            return 1
        end
        if lib_metadata == nil or lib_metadata.kind ~= "dir" then
            dependencies.stderr_writer(
                "error: " .. ARCHDEVEL_LIB_ENV_VAR .. " must be an existing directory: " .. env_lib_directory .. "\n"
            )
            return 1
        end
        local resolved_lib_path, lib_realpath_error = dependencies.realpath_fn(env_lib_directory)
        if resolved_lib_path == nil then
            dependencies.stderr_writer(
                "error: failed to resolve " .. ARCHDEVEL_LIB_ENV_VAR .. " directory '" .. env_lib_directory .. "': " .. tostring(lib_realpath_error) .. "\n"
            )
            return 1
        end
        canonical_lib_directory = resolved_lib_path
    end

    local current_pid = resolve_current_pid(dependencies)
    local transaction_error = nil
    local lock_result, lock_error = dependencies.with_lock_fn(TRANSACTION_LOCK_PATH, function()
        local mkdir_snapshot_result, mkdir_snapshot_error = dependencies.exec_fn(
            { "mkdir", "-p", snapshot_directory },
            { capture = true }
        )
        if mkdir_snapshot_result == nil or mkdir_snapshot_result.code ~= 0 then
            transaction_error = format_command_failure(
                "mkdir -p " .. snapshot_directory,
                mkdir_snapshot_result,
                mkdir_snapshot_error
            )
            return false
        end

        local timestamp_value = tostring(dependencies.time_fn())
        local snapshot_path = snapshot_directory .. "/tx-" .. timestamp_value .. "-" .. current_pid
        local staged_binary_path = snapshot_path .. CONTAINER_BINARY_PATH
        local config_mountpoint = snapshot_path .. CONTAINER_CONFIG_MOUNT
        local lib_mountpoint = snapshot_path .. CONTAINER_LIB_MOUNT
        local snapshot_created = false
        local lib_mountpoint_created = false
        local committed = false

        local transaction_succeeded, caught_error = xpcall(function()
            dependencies.stdout_writer("==> Creating writable Btrfs snapshot at " .. snapshot_path .. "\n")
            local snapshot_result, snapshot_spawn_error = dependencies.exec_fn(
                { "btrfs", "subvolume", "snapshot", "/", snapshot_path },
                { capture = true }
            )
            if snapshot_result == nil or snapshot_result.code ~= 0 then
                error(
                    format_command_failure(
                        "btrfs subvolume snapshot / " .. snapshot_path,
                        snapshot_result,
                        snapshot_spawn_error
                    ),
                    0
                )
            end
            snapshot_created = true

            local mountpoint_argv = { "mkdir", "-p", snapshot_path .. "/var/tmp", config_mountpoint }
            if canonical_lib_directory ~= nil then
                table.insert(mountpoint_argv, lib_mountpoint)
            end
            local mkdir_result, mkdir_spawn_error = dependencies.exec_fn(mountpoint_argv, { capture = true })
            if mkdir_result == nil or mkdir_result.code ~= 0 then
                error(
                    format_command_failure("mkdir -p mountpoints", mkdir_result, mkdir_spawn_error),
                    0
                )
            end
            if canonical_lib_directory ~= nil then
                lib_mountpoint_created = true
            end

            local binary_bytes, read_binary_error = dependencies.read_fn(resolved_binary_path)
            if binary_bytes == nil then
                error(
                    "failed to read archdevel binary '" .. resolved_binary_path .. "': " .. tostring(read_binary_error),
                    0
                )
            end
            local binary_written, write_binary_error = dependencies.write_atomic_fn(
                staged_binary_path,
                binary_bytes,
                { mode = STAGED_BINARY_MODE }
            )
            if not binary_written then
                error(
                    "failed to stage archdevel binary into snapshot: " .. tostring(write_binary_error),
                    0
                )
            end

            local nspawn_arguments = {
                "systemd-nspawn",
                "-D",
                snapshot_path,
                "--as-pid2",
                "--register=no",
                "--console=" .. console_mode,
                "--quiet",
                "--bind-ro=" .. bind_source_directory .. ":" .. CONTAINER_CONFIG_MOUNT,
            }
            if canonical_lib_directory ~= nil then
                table.insert(nspawn_arguments, "--bind-ro=" .. canonical_lib_directory .. ":" .. CONTAINER_LIB_MOUNT)
                table.insert(
                    nspawn_arguments,
                    "--setenv=" .. ARCHDEVEL_LIB_ENV_VAR .. "=" .. CONTAINER_LIB_MOUNT
                )
            end
            local cache_metadata = dependencies.stat_fn(PACMAN_CACHE_DIRECTORY, true)
            if cache_metadata ~= nil and cache_metadata.kind == "dir" then
                table.insert(nspawn_arguments, "--bind=" .. PACMAN_CACHE_DIRECTORY .. ":" .. PACMAN_CACHE_DIRECTORY)
            end
            table.insert(nspawn_arguments, "--setenv=" .. IN_BTRFS_TRANSACTION_ENV_VAR .. "=1")
            table.insert(nspawn_arguments, CONTAINER_BINARY_PATH)

            local forwarded_apply_arguments = btrfs_apply_module.build_forwarded_apply_arguments(
                parsed_flags,
                parsed_arguments.passthrough,
                container_config_argument,
                state_path
            )
            for argument_index = 1, #forwarded_apply_arguments do
                table.insert(nspawn_arguments, forwarded_apply_arguments[argument_index])
            end

            dependencies.stdout_writer(
                "==> Applying inside snapshot via systemd-nspawn (" .. snapshot_path .. ")\n"
            )
            local nspawn_result, nspawn_spawn_error = dependencies.exec_fn(nspawn_arguments, { capture = false })
            if nspawn_result == nil or nspawn_result.code ~= 0 then
                error(format_command_failure("systemd-nspawn", nspawn_result, nspawn_spawn_error), 0)
            end

            local show_result, show_spawn_error = dependencies.exec_fn(
                { "btrfs", "subvolume", "show", snapshot_path },
                { capture = true }
            )
            if show_result == nil or show_result.code ~= 0 then
                error(
                    format_command_failure(
                        "btrfs subvolume show " .. snapshot_path,
                        show_result,
                        show_spawn_error
                    ),
                    0
                )
            end
            local subvolume_id = btrfs_apply_module.parse_subvolume_id(show_result.stdout or "")
            if subvolume_id == nil then
                error(
                    "could not parse Subvolume ID from 'btrfs subvolume show " .. snapshot_path .. "'",
                    0
                )
            end

            committed = true
            if no_switch then
                dependencies.stdout_writer(
                    "==> Transactional apply succeeded in "
                        .. snapshot_path
                        .. " (subvolume ID "
                        .. subvolume_id
                        .. ").\n"
                        .. "    Default subvolume unchanged (--no-switch).\n"
                        .. "    To activate it manually: sudo btrfs subvolume set-default "
                        .. subvolume_id
                        .. " /\n"
                )
                return
            end

            local set_default_result, set_default_spawn_error = dependencies.exec_fn(
                { "btrfs", "subvolume", "set-default", subvolume_id, "/" },
                { capture = true }
            )
            if set_default_result == nil or set_default_result.code ~= 0 then
                error(
                    format_command_failure(
                        "btrfs subvolume set-default " .. subvolume_id .. " /",
                        set_default_result,
                        set_default_spawn_error
                    ),
                    0
                )
            end
            dependencies.stdout_writer(
                "==> Transactional apply succeeded! Default subvolume set to "
                    .. subvolume_id
                    .. " ("
                    .. snapshot_path
                    .. ").\n"
                    .. "    Reboot to activate the new snapshot.\n"
                    .. "    Note: if your bootloader pins rootflags=subvol=..., update that boot entry.\n"
            )
        end, debug and debug.traceback or tostring)

        pcall(dependencies.remove_fn, staged_binary_path)
        pcall(dependencies.remove_fn, config_mountpoint)
        if lib_mountpoint_created then
            pcall(dependencies.remove_fn, lib_mountpoint)
        end

        if snapshot_created and not committed then
            dependencies.stderr_writer("==> Discarding failed/incomplete Btrfs snapshot " .. snapshot_path .. "\n")
            dependencies.exec_fn({ "btrfs", "subvolume", "delete", snapshot_path }, { capture = true })
        end

        if not transaction_succeeded then
            transaction_error = tostring(caught_error)
            return false
        end
        return true
    end)

    if lock_result == nil then
        dependencies.stderr_writer("error: " .. tostring(lock_error) .. "\n")
        return 1
    end
    if lock_result == false then
        dependencies.stderr_writer("error: " .. tostring(transaction_error) .. "\n")
        return 1
    end
    return 0
end


return btrfs_apply_module
