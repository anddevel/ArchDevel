local systemd_module = {}

local SYSTEMD_STATE_KEY = "systemd"
local SYSTEMD_DISABLE_PROVIDER_NAME = "systemd_disable"
local SYSTEMD_DISABLE_PROVIDER_TITLE = "Systemd Disable"
local SYSTEMD_ENABLE_PROVIDER_NAME = "systemd_enable"
local SYSTEMD_ENABLE_PROVIDER_TITLE = "Systemd Enable"

local SYSTEM_SERVICE_PREFIX = "system:"
local GLOBAL_USER_SERVICE_PREFIX = "global-user:"
local USER_SERVICE_PREFIX = "user:"
local OFFLINE_ROOT_FLAG = "--root=/"
local ROOT_DIRECTORY_PATH = "/"
local PID1_ROOT_DIRECTORY_PATH = "/proc/1/root"
local SYSTEMD_BOOTED_MARKER_PATH = "/run/systemd/system"
local IN_BTRFS_TRANSACTION_ENV_VAR = "ARCHDEVEL_IN_BTRFS_TRANSACTION"

local SYSTEMD_DISABLE_AFTER = { "user_files" }
local SYSTEMD_DISABLE_BEFORE = { "files_remove", "pacman_remove", "users_remove", "systemd_enable" }
local SYSTEMD_ENABLE_AFTER = { "users_remove" }
local SYSTEMD_ENABLE_BEFORE = { "hooks" }


local function copy_string_array(source_array)
    local copied_array = {}
    if source_array == nil then
        return copied_array
    end
    for item_index = 1, #source_array do
        table.insert(copied_array, source_array[item_index])
    end
    return copied_array
end


local function build_string_set(string_list)
    local lookup_set = {}
    if type(string_list) ~= "table" then
        return lookup_set
    end
    for item_index = 1, #string_list do
        local entry_text = string_list[item_index]
        if type(entry_text) == "string" and entry_text ~= "" then
            lookup_set[entry_text] = true
        end
    end
    return lookup_set
end


local function sorted_keys_from_set(lookup_set)
    local ordered_keys = {}
    for entry_key, is_present in pairs(lookup_set) do
        if is_present then
            table.insert(ordered_keys, entry_key)
        end
    end
    table.sort(ordered_keys)
    return ordered_keys
end


local function resolve_dependencies(options_table)
    local provider_options = options_table or {}
    return {
        stat_fn = provider_options.stat_fn or core.stat,
        exec_fn = provider_options.exec_fn or core.exec,
        user_info_fn = provider_options.user_info_fn or core.user_info,
        is_root_fn = provider_options.is_root_fn or core.is_root,
        env_getter = provider_options.env_getter or os.getenv,
        current_uid_fn = provider_options.current_uid_fn,
    }
end


local function make_service_key(scope_name, username, unit_name)
    if scope_name == "system" then
        return SYSTEM_SERVICE_PREFIX .. unit_name
    elseif scope_name == "global-user" then
        return GLOBAL_USER_SERVICE_PREFIX .. unit_name
    end
    return USER_SERVICE_PREFIX .. username .. ":" .. unit_name
end


local function parse_service_key(service_key)
    if string.sub(service_key, 1, #SYSTEM_SERVICE_PREFIX) == SYSTEM_SERVICE_PREFIX then
        return {
            scope = "system",
            username = nil,
            unit = string.sub(service_key, #SYSTEM_SERVICE_PREFIX + 1),
            now = true,
        }
    elseif string.sub(service_key, 1, #GLOBAL_USER_SERVICE_PREFIX) == GLOBAL_USER_SERVICE_PREFIX then
        return {
            scope = "global-user",
            username = nil,
            unit = string.sub(service_key, #GLOBAL_USER_SERVICE_PREFIX + 1),
            now = false,
        }
    elseif string.sub(service_key, 1, #USER_SERVICE_PREFIX) == USER_SERVICE_PREFIX then
        local remainder = string.sub(service_key, #USER_SERVICE_PREFIX + 1)
        local separator_index = string.find(remainder, ":", 1, true)
        if separator_index ~= nil then
            return {
                scope = "user",
                username = string.sub(remainder, 1, separator_index - 1),
                unit = string.sub(remainder, separator_index + 1),
                now = true,
            }
        end
    end
    return nil
end


local function format_service_target(scope_name, username, unit_name)
    if scope_name == "system" then
        return unit_name
    elseif scope_name == "global-user" then
        return "global-user:" .. unit_name
    end
    return "user:" .. username .. ":" .. unit_name
end


local function resolve_current_uid(dependencies, uid_cache)
    if uid_cache.loaded then
        return uid_cache.value
    end
    uid_cache.loaded = true
    if dependencies.current_uid_fn ~= nil then
        uid_cache.value = dependencies.current_uid_fn()
        return uid_cache.value
    end
    local id_result = dependencies.exec_fn({ "id", "-u" }, { capture = true })
    if id_result ~= nil and id_result.code == 0 and type(id_result.stdout) == "string" then
        uid_cache.value = tonumber(id_result.stdout:match("%d+"))
    end
    return uid_cache.value
end


local function probe_unit_enabled(candidate, use_offline_root, dependencies, uid_cache)
    if candidate.scope == "system" then
        local systemctl_argv = { "systemctl" }
        if use_offline_root then
            table.insert(systemctl_argv, OFFLINE_ROOT_FLAG)
        end
        table.insert(systemctl_argv, "is-enabled")
        table.insert(systemctl_argv, candidate.unit)
        local exec_result = dependencies.exec_fn(systemctl_argv, { capture = true })
        return exec_result ~= nil and exec_result.code == 0, nil
    elseif candidate.scope == "global-user" then
        local systemctl_argv = { "systemctl", "--global" }
        if use_offline_root then
            table.insert(systemctl_argv, OFFLINE_ROOT_FLAG)
        end
        table.insert(systemctl_argv, "is-enabled")
        table.insert(systemctl_argv, candidate.unit)
        local exec_result = dependencies.exec_fn(systemctl_argv, { capture = true })
        return exec_result ~= nil and exec_result.code == 0, nil
    end

    local user_record = dependencies.user_info_fn(candidate.username)
    if user_record == nil then
        return false, nil
    end

    local has_root = dependencies.is_root_fn() == true
    if not has_root then
        local current_uid = resolve_current_uid(dependencies, uid_cache)
        if current_uid == nil or current_uid ~= user_record.uid then
            return false,
                "cannot probe user systemd units for `"
                    .. candidate.username
                    .. "` without root privileges (re-run diff with sudo for exact results)"
        end
    end

    local exec_result = dependencies.exec_fn(
        { "systemctl", "--user", OFFLINE_ROOT_FLAG, "is-enabled", candidate.unit },
        { as_user = candidate.username, capture = true }
    )
    return exec_result ~= nil and exec_result.code == 0, nil
end


local function append_unique_candidate(candidate_list, seen_keys, scope_name, username, unit_name, apply_now)
    local service_key = make_service_key(scope_name, username, unit_name)
    if seen_keys[service_key] then
        return
    end
    seen_keys[service_key] = true
    table.insert(candidate_list, {
        key = service_key,
        scope = scope_name,
        username = username,
        unit = unit_name,
        now = apply_now == true,
    })
end


local function collect_enable_candidates(normalized_config)
    local candidate_list = {}
    local seen_keys = {}
    local system_spec = normalized_config.systemd or {}

    local function add_list(unit_list, scope_name, username, apply_now)
        if unit_list == nil then
            return
        end
        for unit_index = 1, #unit_list do
            append_unique_candidate(candidate_list, seen_keys, scope_name, username, unit_list[unit_index], apply_now)
        end
    end

    add_list(system_spec.enable, "system", nil, true)
    add_list(system_spec.enable_boot_only, "system", nil, false)
    add_list(system_spec.global_user_enable, "global-user", nil, false)

    local declared_users = normalized_config.users or {}
    for user_index = 1, #declared_users do
        local user_entry = declared_users[user_index]
        local user_systemd = user_entry.systemd or {}
        add_list(user_systemd.enable, "user", user_entry.name, true)
        add_list(user_systemd.enable_boot_only, "user", user_entry.name, false)
    end

    return candidate_list, seen_keys
end


local function collect_disable_candidates(normalized_config, state_slice)
    local candidate_list = {}
    local seen_disable_keys = {}
    local system_spec = normalized_config.systemd or {}

    local function add_list(unit_list, scope_name, username, apply_now)
        if unit_list == nil then
            return
        end
        for unit_index = 1, #unit_list do
            append_unique_candidate(candidate_list, seen_disable_keys, scope_name, username, unit_list[unit_index], apply_now)
        end
    end

    add_list(system_spec.disable, "system", nil, true)
    add_list(system_spec.disable_boot_only, "system", nil, false)
    add_list(system_spec.global_user_disable, "global-user", nil, false)

    local declared_users = normalized_config.users or {}
    for user_index = 1, #declared_users do
        local user_entry = declared_users[user_index]
        local user_systemd = user_entry.systemd or {}
        add_list(user_systemd.disable, "user", user_entry.name, true)
        add_list(user_systemd.disable_boot_only, "user", user_entry.name, false)
    end

    if normalized_config.mode == "strict" then
        local _, enable_keys = collect_enable_candidates(normalized_config)
        local managed_keys = sorted_keys_from_set(build_string_set(state_slice and state_slice.managed))
        for key_index = 1, #managed_keys do
            local managed_key = managed_keys[key_index]
            if not enable_keys[managed_key] and not seen_disable_keys[managed_key] then
                local parsed_key = parse_service_key(managed_key)
                if parsed_key ~= nil then
                    append_unique_candidate(
                        candidate_list,
                        seen_disable_keys,
                        parsed_key.scope,
                        parsed_key.username,
                        parsed_key.unit,
                        parsed_key.now
                    )
                end
            end
        end
    end

    return candidate_list
end


local function format_change_detail(scope_name, apply_now, environment)
    local detail_parts = {}
    if scope_name == "global-user" then
        table.insert(detail_parts, "global-user")
    elseif scope_name == "user" then
        table.insert(detail_parts, "user")
    end
    if apply_now and environment.force_boot_only then
        table.insert(detail_parts, "boot-only (" .. environment.reason .. ")")
    elseif not apply_now and scope_name ~= "global-user" then
        table.insert(detail_parts, "boot-only")
    end
    return table.concat(detail_parts, ", ")
end


local function build_boot_only_warning(environment)
    return "systemd boot-only mode active (" .. environment.reason .. "); skipping --now"
end


local function add_unique_warning(warning_list, seen_warnings, message)
    if message == nil or seen_warnings[message] then
        return
    end
    seen_warnings[message] = true
    table.insert(warning_list, message)
end


function systemd_module.detect_environment(command_flags, options_table)
    local dependencies = resolve_dependencies(options_table)
    local flag_boot_only = command_flags ~= nil and command_flags.boot_only == true
    local in_btrfs_tx = dependencies.env_getter(IN_BTRFS_TRANSACTION_ENV_VAR) == "1"

    local root_stat = dependencies.stat_fn(ROOT_DIRECTORY_PATH, true)
    local pid1_stat = dependencies.stat_fn(PID1_ROOT_DIRECTORY_PATH, true)
    local in_chroot = false
    if root_stat ~= nil
        and pid1_stat ~= nil
        and root_stat.dev ~= nil
        and root_stat.ino ~= nil
        and pid1_stat.dev ~= nil
        and pid1_stat.ino ~= nil
    then
        in_chroot = root_stat.dev ~= pid1_stat.dev or root_stat.ino ~= pid1_stat.ino
    end

    local marker_stat = dependencies.stat_fn(SYSTEMD_BOOTED_MARKER_PATH, true)
    local no_systemd = marker_stat == nil or marker_stat.kind ~= "dir"

    local reasons = {}
    if flag_boot_only then
        table.insert(reasons, "--boot-only")
    end
    if in_chroot then
        table.insert(reasons, "chroot")
    end
    if no_systemd then
        table.insert(reasons, "no-systemd")
    end
    if in_btrfs_tx then
        table.insert(reasons, "btrfs-tx")
    end

    local use_offline_root = in_chroot or no_systemd or in_btrfs_tx
    local force_boot_only = flag_boot_only or use_offline_root

    return {
        flag_boot_only = flag_boot_only,
        in_chroot = in_chroot,
        no_systemd = no_systemd,
        in_btrfs_tx = in_btrfs_tx,
        use_offline_root = use_offline_root,
        force_boot_only = force_boot_only,
        reason = table.concat(reasons, ", "),
    }
end


function systemd_module.build_systemctl_command(service_change, environment)
    local systemctl_action = service_change.enable and "enable" or "disable"
    local should_apply_now = service_change.now and not environment.force_boot_only

    if service_change.scope == "system" then
        if environment.use_offline_root then
            return { "systemctl", OFFLINE_ROOT_FLAG, systemctl_action, service_change.unit }, nil
        elseif should_apply_now then
            return { "systemctl", systemctl_action, "--now", service_change.unit }, nil
        end
        return { "systemctl", systemctl_action, service_change.unit }, nil
    elseif service_change.scope == "global-user" then
        if environment.use_offline_root then
            return { "systemctl", "--global", OFFLINE_ROOT_FLAG, systemctl_action, service_change.unit }, nil
        end
        return { "systemctl", "--global", systemctl_action, service_change.unit }, nil
    end

    if should_apply_now then
        return {
            "systemctl",
            "--machine=" .. service_change.username .. "@.host",
            "--user",
            systemctl_action,
            "--now",
            service_change.unit,
        }, nil
    end
    return {
        "systemctl",
        "--user",
        OFFLINE_ROOT_FLAG,
        systemctl_action,
        service_change.unit,
    }, { as_user = service_change.username }
end


local function apply_service_change(service_change, environment, dependencies)
    local systemctl_argv, extra_exec_options = systemd_module.build_systemctl_command(service_change, environment)
    local exec_options = { capture = false }
    if extra_exec_options ~= nil and extra_exec_options.as_user ~= nil then
        exec_options.as_user = extra_exec_options.as_user
    end

    local exec_result, spawn_error = dependencies.exec_fn(systemctl_argv, exec_options)
    if exec_result == nil then
        return nil,
            "failed to run " .. table.concat(systemctl_argv, " ") .. ": " .. tostring(spawn_error)
    end
    if exec_result.code ~= 0 then
        local error_message = table.concat(systemctl_argv, " ") .. " failed with status " .. tostring(exec_result.code)
        if service_change.scope == "user" and service_change.now and not environment.force_boot_only then
            error_message = error_message
                .. " (hint: if no login session is active, use `enable_boot_only` or top-level `global_user_enable`)"
        end
        return nil, error_message
    end
    return true, nil
end


function systemd_module.systemd_disable_provider()
    return {
        name = SYSTEMD_DISABLE_PROVIDER_NAME,
        title = SYSTEMD_DISABLE_PROVIDER_TITLE,
        state_key = SYSTEMD_STATE_KEY,
        requires_root = true,
        after = copy_string_array(SYSTEMD_DISABLE_AFTER),
        before = copy_string_array(SYSTEMD_DISABLE_BEFORE),
        probe = function(normalized_config, state_slice, plan_context)
            local dependencies = resolve_dependencies(plan_context.options)
            local environment = systemd_module.detect_environment(plan_context.flags, plan_context.options)
            local candidates = collect_disable_candidates(normalized_config, state_slice)
            local enabled_by_key = {}
            local warnings = {}
            local seen_warnings = {}
            local uid_cache = { loaded = false, value = nil }

            for candidate_index = 1, #candidates do
                local candidate = candidates[candidate_index]
                local is_enabled, probe_warning = probe_unit_enabled(
                    candidate,
                    environment.use_offline_root,
                    dependencies,
                    uid_cache
                )
                enabled_by_key[candidate.key] = is_enabled
                add_unique_warning(warnings, seen_warnings, probe_warning)
            end

            return {
                environment = environment,
                candidates = candidates,
                enabled_by_key = enabled_by_key,
                warnings = warnings,
            }
        end,
        plan = function(_normalized_config, probed_state, _state_slice, _plan_context)
            local environment = probed_state.environment
            local candidates = probed_state.candidates or {}
            local enabled_by_key = probed_state.enabled_by_key or {}
            local warnings = copy_string_array(probed_state.warnings)
            local seen_warnings = build_string_set(warnings)
            local plan_items = {}
            local service_changes = {}
            local boot_only_warned = false

            for candidate_index = 1, #candidates do
                local candidate = candidates[candidate_index]
                if enabled_by_key[candidate.key] then
                    if candidate.now and environment.force_boot_only and not boot_only_warned then
                        add_unique_warning(warnings, seen_warnings, build_boot_only_warning(environment))
                        boot_only_warned = true
                    end
                    table.insert(plan_items, {
                        action = "disable",
                        target = format_service_target(candidate.scope, candidate.username, candidate.unit),
                        detail = format_change_detail(candidate.scope, candidate.now, environment),
                    })
                    table.insert(service_changes, {
                        key = candidate.key,
                        scope = candidate.scope,
                        username = candidate.username,
                        unit = candidate.unit,
                        enable = false,
                        now = candidate.now,
                    })
                end
            end

            return {
                items = plan_items,
                warnings = warnings,
                has_changes = #plan_items > 0,
                metadata = {
                    changes = service_changes,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            local dependencies = resolve_dependencies(apply_context.options)
            local environment = systemd_module.detect_environment(apply_context.flags, apply_context.options)
            local plan_metadata = provider_plan.metadata or {}
            local service_changes = plan_metadata.changes or {}
            local managed_set = build_string_set(apply_context.state_slice and apply_context.state_slice.managed)

            for change_index = 1, #service_changes do
                local service_change = service_changes[change_index]
                local applied_ok, apply_error = apply_service_change(service_change, environment, dependencies)
                if not applied_ok then
                    return nil, apply_error
                end
                if apply_context.mode == "strict" then
                    managed_set[service_change.key] = nil
                end
            end

            return {
                managed = sorted_keys_from_set(managed_set),
            }, nil, { mutated = #service_changes > 0 }
        end,
    }
end


function systemd_module.systemd_enable_provider()
    return {
        name = SYSTEMD_ENABLE_PROVIDER_NAME,
        title = SYSTEMD_ENABLE_PROVIDER_TITLE,
        state_key = SYSTEMD_STATE_KEY,
        requires_root = true,
        after = copy_string_array(SYSTEMD_ENABLE_AFTER),
        before = copy_string_array(SYSTEMD_ENABLE_BEFORE),
        probe = function(normalized_config, _state_slice, plan_context)
            local dependencies = resolve_dependencies(plan_context.options)
            local environment = systemd_module.detect_environment(plan_context.flags, plan_context.options)
            local candidates, declared_keys = collect_enable_candidates(normalized_config)
            local enabled_by_key = {}
            local warnings = {}
            local seen_warnings = {}
            local uid_cache = { loaded = false, value = nil }

            for candidate_index = 1, #candidates do
                local candidate = candidates[candidate_index]
                local is_enabled, probe_warning = probe_unit_enabled(
                    candidate,
                    environment.use_offline_root,
                    dependencies,
                    uid_cache
                )
                enabled_by_key[candidate.key] = is_enabled
                add_unique_warning(warnings, seen_warnings, probe_warning)
            end

            return {
                environment = environment,
                candidates = candidates,
                declared_keys = declared_keys,
                enabled_by_key = enabled_by_key,
                warnings = warnings,
            }
        end,
        plan = function(_normalized_config, probed_state, state_slice, _plan_context)
            local environment = probed_state.environment
            local candidates = probed_state.candidates or {}
            local enabled_by_key = probed_state.enabled_by_key or {}
            local managed_set = build_string_set(state_slice and state_slice.managed)
            local warnings = copy_string_array(probed_state.warnings)
            local seen_warnings = build_string_set(warnings)
            local plan_items = {}
            local service_changes = {}
            local needs_state_sync = false
            local boot_only_warned = false

            for candidate_index = 1, #candidates do
                local candidate = candidates[candidate_index]
                if enabled_by_key[candidate.key] then
                    if not managed_set[candidate.key] then
                        needs_state_sync = true
                    end
                else
                    if candidate.now and environment.force_boot_only and not boot_only_warned then
                        add_unique_warning(warnings, seen_warnings, build_boot_only_warning(environment))
                        boot_only_warned = true
                    end
                    table.insert(plan_items, {
                        action = "enable",
                        target = format_service_target(candidate.scope, candidate.username, candidate.unit),
                        detail = format_change_detail(candidate.scope, candidate.now, environment),
                    })
                    table.insert(service_changes, {
                        key = candidate.key,
                        scope = candidate.scope,
                        username = candidate.username,
                        unit = candidate.unit,
                        enable = true,
                        now = candidate.now,
                    })
                end
            end

            return {
                items = plan_items,
                warnings = warnings,
                has_changes = #plan_items > 0,
                state_sync = needs_state_sync,
                metadata = {
                    changes = service_changes,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            local dependencies = resolve_dependencies(apply_context.options)
            local environment = systemd_module.detect_environment(apply_context.flags, apply_context.options)
            local plan_metadata = provider_plan.metadata or {}
            local service_changes = plan_metadata.changes or {}

            for change_index = 1, #service_changes do
                local service_change = service_changes[change_index]
                local applied_ok, apply_error = apply_service_change(service_change, environment, dependencies)
                if not applied_ok then
                    return nil, apply_error
                end
            end

            local _, declared_enable_keys = collect_enable_candidates(apply_context.config or {})
            local next_managed_set = nil
            if apply_context.mode == "strict" then
                next_managed_set = declared_enable_keys
            else
                next_managed_set = build_string_set(apply_context.state_slice and apply_context.state_slice.managed)
                for declared_key, is_declared in pairs(declared_enable_keys) do
                    if is_declared then
                        next_managed_set[declared_key] = true
                    end
                end
            end

            return {
                managed = sorted_keys_from_set(next_managed_set),
            }, nil, { mutated = #service_changes > 0 }
        end,
    }
end


function systemd_module.providers()
    return {
        systemd_disable = systemd_module.systemd_disable_provider(),
        systemd_enable = systemd_module.systemd_enable_provider(),
    }
end


return systemd_module
