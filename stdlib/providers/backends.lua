local backends_module = {}

local pacman_module = require("archdevel.providers.pacman")

local BACKENDS_STATE_KEY = "backends"
local BACKENDS_PROVIDER_NAME = "backends"
local BACKENDS_PROVIDER_TITLE = "Extra Backends"
local BACKENDS_REMOVE_PROVIDER_NAME = "backends_remove"
local BACKENDS_REMOVE_PROVIDER_TITLE = "Extra Backend Removals"
local SINGLE_PACKAGE_PLACEHOLDER = "{pkg}"
local BATCH_PACKAGES_PLACEHOLDER = "{pkgs}"

local BACKENDS_AFTER = { "global_files", "pacman", "users" }
local BACKENDS_BEFORE = { "user_files", "systemd_disable" }
local BACKENDS_REMOVE_AFTER = { "pacman", "backends", "systemd_disable", "files_remove" }
local BACKENDS_REMOVE_BEFORE = { "pacman_remove", "users_remove", "systemd_enable" }


local function resolve_dependencies(options_table)
    local provider_options = options_table or {}
    return {
        exec_fn = provider_options.exec_fn or core.exec,
        user_info_fn = provider_options.user_info_fn or core.user_info,
        is_root_fn = provider_options.is_root_fn or core.is_root,
        stderr_writer = provider_options.stderr_writer or function(message_text)
            io.stderr:write(message_text)
        end,
    }
end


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


local function sorted_keys(source_table)
    local ordered_keys = {}
    if type(source_table) ~= "table" then
        return ordered_keys
    end
    for entry_key, _ in pairs(source_table) do
        table.insert(ordered_keys, entry_key)
    end
    table.sort(ordered_keys, function(left_key, right_key)
        return tostring(left_key) < tostring(right_key)
    end)
    return ordered_keys
end


local function sorted_keys_from_set(lookup_set)
    local ordered_keys = {}
    if type(lookup_set) ~= "table" then
        return ordered_keys
    end
    for entry_key, is_present in pairs(lookup_set) do
        if is_present then
            table.insert(ordered_keys, entry_key)
        end
    end
    table.sort(ordered_keys)
    return ordered_keys
end


local function sorted_unique_list(source_array)
    local lookup_set = {}
    if type(source_array) == "table" then
        for item_index = 1, #source_array do
            local entry_text = source_array[item_index]
            if type(entry_text) == "string" and entry_text ~= "" then
                lookup_set[entry_text] = true
            end
        end
    end
    return sorted_keys_from_set(lookup_set)
end


local function string_arrays_equal(left_array, right_array)
    if #left_array ~= #right_array then
        return false
    end
    for item_index = 1, #left_array do
        if left_array[item_index] ~= right_array[item_index] then
            return false
        end
    end
    return true
end


local function managed_maps_equal(left_map, right_map)
    local left_keys = sorted_keys(left_map)
    local right_keys = sorted_keys(right_map)
    if not string_arrays_equal(left_keys, right_keys) then
        return false
    end
    for key_index = 1, #left_keys do
        local backend_name = left_keys[key_index]
        if not string_arrays_equal(left_map[backend_name] or {}, right_map[backend_name] or {}) then
            return false
        end
    end
    return true
end


local function replace_literal_substring(source_text, needle_text, replacement_text)
    local replaced_text = string.gsub(
        source_text,
        needle_text,
        function()
            return replacement_text
        end
    )
    return replaced_text
end


local function is_not_found_error_message(error_text)
    if type(error_text) ~= "string" then
        return false
    end
    return string.find(error_text, "No such file or directory", 1, true) ~= nil
        or string.find(error_text, "not found", 1, true) ~= nil
end


local function is_permission_error_message(error_text)
    if type(error_text) ~= "string" then
        return false
    end
    return string.find(error_text, "Permission denied", 1, true) ~= nil
        or string.find(error_text, "may not be used by non-root", 1, true) ~= nil
        or string.find(error_text, "without root privileges", 1, true) ~= nil
end


local function normalize_package_set(raw_result, backend_name)
    local package_set = {}
    if raw_result == nil then
        return package_set, nil
    end
    if type(raw_result) ~= "table" then
        return nil,
            "backend '" .. backend_name .. "' list callback must return a table or nil, got " .. type(raw_result)
    end
    local entry_count = 0
    local is_array = true
    for entry_key, entry_value in pairs(raw_result) do
        entry_count = entry_count + 1
        if type(entry_key) ~= "number" or entry_key < 1 or math.floor(entry_key) ~= entry_key then
            is_array = false
        elseif type(entry_value) ~= "string" then
            is_array = false
        end
    end
    if is_array and entry_count == #raw_result then
        for item_index = 1, #raw_result do
            local package_name = string.match(raw_result[item_index], "^%s*(.-)%s*$")
            if package_name ~= nil and package_name ~= "" then
                package_set[package_name] = true
            end
        end
        return package_set, nil
    end
    for package_name, is_present in pairs(raw_result) do
        if type(package_name) == "string" and package_name ~= "" and is_present then
            package_set[package_name] = true
        end
    end
    return package_set, nil
end


local function build_callback_context(
    backend_name,
    backend_specification,
    normalized_config,
    run_context,
    dependencies,
    local_database
)
    local target_username = backends_module.resolve_as_user(backend_specification, normalized_config)
    local scoped_exec = function(command_arguments, exec_options)
        local merged_options = {}
        if type(exec_options) == "table" then
            for option_key, option_value in pairs(exec_options) do
                merged_options[option_key] = option_value
            end
        end
        if merged_options.as_user == nil and target_username ~= nil then
            merged_options.as_user = target_username
        end
        return dependencies.exec_fn(command_arguments, merged_options)
    end

    return {
        backend_name = backend_name,
        backend = backend_specification,
        config = normalized_config,
        config_dir = run_context.config_dir,
        mode = normalized_config and normalized_config.mode or "additive",
        flags = run_context.flags or {},
        as_user = target_username,
        exec = scoped_exec,
        local_db = local_database or {},
    }
end


local function run_backend_command_template(
    backend_name,
    command_template,
    package_names,
    target_username,
    dependencies
)
    local expanded_commands = backends_module.expand_command_template(command_template, package_names)
    for command_index = 1, #expanded_commands do
        local rendered_command = expanded_commands[command_index]
        local program_name = rendered_command[1]
        if program_name == nil or program_name == "" then
            return nil, "backend '" .. backend_name .. "' command template is empty"
        end
        local exec_options = { capture = false }
        if target_username ~= nil then
            exec_options.as_user = target_username
        end
        local exec_result, spawn_error = dependencies.exec_fn(rendered_command, exec_options)
        if exec_result == nil then
            return nil,
                "failed to run backend '" .. backend_name .. "' command `" .. program_name .. "`: " .. tostring(spawn_error)
        end
        if exec_result.code ~= 0 then
            return nil,
                "backend '"
                    .. backend_name
                    .. "' command `"
                    .. program_name
                    .. "` failed with status "
                    .. tostring(exec_result.code)
        end
    end
    return true, nil
end


local function probe_single_backend(
    backend_name,
    backend_specification,
    normalized_config,
    plan_context,
    dependencies,
    local_database
)
    local has_list_callback = backend_specification.list ~= nil
    local has_list_command = backend_specification.list_cmd ~= nil and #backend_specification.list_cmd > 0
    if not has_list_callback and not has_list_command then
        return nil, nil, nil
    end

    local target_username = backends_module.resolve_as_user(backend_specification, normalized_config)
    if target_username ~= nil then
        local user_record, lookup_error = dependencies.user_info_fn(target_username)
        if lookup_error ~= nil then
            return nil,
                nil,
                "failed to inspect user '" .. target_username .. "' for backend '" .. backend_name .. "': " .. tostring(lookup_error)
        end
        if user_record == nil then
            return {},
                "backend `"
                    .. backend_name
                    .. "` user `"
                    .. target_username
                    .. "` does not exist yet; treating installed set as empty",
                nil
        end
    end

    if has_list_callback then
        local callback_context = build_callback_context(
            backend_name,
            backend_specification,
            normalized_config,
            plan_context,
            dependencies,
            local_database
        )
        local call_succeeded, callback_result, callback_error = xpcall(function()
            return backend_specification.list(callback_context)
        end, debug and debug.traceback or tostring)
        if not call_succeeded then
            return nil, nil, "backend '" .. backend_name .. "' list callback failed: " .. tostring(callback_result)
        end
        if callback_result == nil and callback_error ~= nil then
            return nil, nil, "backend '" .. backend_name .. "' list callback failed: " .. tostring(callback_error)
        end
        local normalized_set, normalize_error = normalize_package_set(callback_result, backend_name)
        if normalized_set == nil then
            return nil, nil, normalize_error
        end
        return normalized_set, nil, nil
    end

    local program_name = backend_specification.list_cmd[1]
    local exec_options = { capture = true }
    if target_username ~= nil then
        exec_options.as_user = target_username
    end
    local exec_result, spawn_error = dependencies.exec_fn(backend_specification.list_cmd, exec_options)
    if exec_result == nil then
        local error_text = tostring(spawn_error)
        if is_not_found_error_message(error_text) then
            return {},
                "backend `"
                    .. backend_name
                    .. "` command `"
                    .. program_name
                    .. "` not found; treating as empty",
                nil
        end
        if target_username ~= nil and is_permission_error_message(error_text) and not dependencies.is_root_fn() then
            return {},
                "backend `"
                    .. backend_name
                    .. "` requires running as `"
                    .. target_username
                    .. "` (re-run diff with sudo for exact results)",
                nil
        end
        return nil,
            nil,
            "failed to invoke backend `" .. backend_name .. "` list_cmd `" .. program_name .. "`: " .. error_text
    end

    if exec_result.code ~= 0 then
        local trimmed_stderr = string.match(exec_result.stderr or "", "^%s*(.-)%s*$") or ""
        if target_username ~= nil and is_not_found_error_message(trimmed_stderr) then
            return {},
                "backend `"
                    .. backend_name
                    .. "` command `"
                    .. program_name
                    .. "` not found; treating as empty",
                nil
        end
        if target_username ~= nil and is_permission_error_message(trimmed_stderr) and not dependencies.is_root_fn() then
            return {},
                "backend `"
                    .. backend_name
                    .. "` requires running as `"
                    .. target_username
                    .. "` (re-run diff with sudo for exact results)",
                nil
        end
        return nil,
            nil,
            "backend `"
                .. backend_name
                .. "` list_cmd `"
                .. program_name
                .. "` failed with status "
                .. tostring(exec_result.code)
                .. (trimmed_stderr ~= "" and (": " .. trimmed_stderr) or "")
    end

    local installed_set = {}
    for output_line in string.gmatch((exec_result.stdout or "") .. "\n", "(.-)\n") do
        local package_name = string.match(output_line, "^%s*(.-)%s*$")
        if package_name ~= nil and package_name ~= "" then
            installed_set[package_name] = true
        end
    end
    return installed_set, nil, nil
end


function backends_module.resolve_as_user(backend_specification, normalized_config)
    if backend_specification == nil then
        return nil
    end
    if type(backend_specification.as_user) == "string" and backend_specification.as_user ~= "" then
        return backend_specification.as_user
    end
    if backend_specification.as_user == true then
        local declared_users = (normalized_config and normalized_config.users) or {}
        local first_user = declared_users[1]
        if first_user ~= nil and type(first_user.name) == "string" and first_user.name ~= "" then
            return first_user.name
        end
    end
    return nil
end


function backends_module.expand_command_template(command_template, package_names)
    if command_template == nil or #command_template == 0 or package_names == nil or #package_names == 0 then
        return {}
    end

    local uses_batch_placeholder = false
    for argument_index = 1, #command_template do
        if command_template[argument_index] == BATCH_PACKAGES_PLACEHOLDER then
            uses_batch_placeholder = true
            break
        end
    end

    if uses_batch_placeholder then
        local expanded_command = {}
        for argument_index = 1, #command_template do
            local argument_part = command_template[argument_index]
            if argument_part == BATCH_PACKAGES_PLACEHOLDER then
                for package_index = 1, #package_names do
                    table.insert(expanded_command, package_names[package_index])
                end
            else
                table.insert(expanded_command, argument_part)
            end
        end
        return { expanded_command }
    end

    local expanded_commands = {}
    for package_index = 1, #package_names do
        local package_name = package_names[package_index]
        local rendered_command = {}
        for argument_index = 1, #command_template do
            local rendered_argument = replace_literal_substring(
                command_template[argument_index],
                SINGLE_PACKAGE_PLACEHOLDER,
                package_name
            )
            table.insert(rendered_command, rendered_argument)
        end
        table.insert(expanded_commands, rendered_command)
    end
    return expanded_commands
end


function backends_module.backends_provider()
    return {
        name = BACKENDS_PROVIDER_NAME,
        title = BACKENDS_PROVIDER_TITLE,
        state_key = BACKENDS_STATE_KEY,
        requires_root = true,
        after = copy_string_array(BACKENDS_AFTER),
        before = copy_string_array(BACKENDS_BEFORE),
        probe = function(normalized_config, _state_slice, plan_context)
            if plan_context.flags and plan_context.flags.no_packages then
                return {
                    skipped = true,
                    installed_by_backend = {},
                    warnings = {},
                }
            end

            local dependencies = resolve_dependencies(plan_context.options)
            local declared_backends = (normalized_config and normalized_config.backends) or {}
            local ordered_backend_names = sorted_keys(declared_backends)
            local pacman_probed = plan_context.probed_by_name and plan_context.probed_by_name.pacman
            local local_database = (pacman_probed and not pacman_probed.skipped and pacman_probed.local_db) or {}

            local installed_by_backend = {}
            local warnings = {}
            for backend_index = 1, #ordered_backend_names do
                local backend_name = ordered_backend_names[backend_index]
                local backend_specification = declared_backends[backend_name]
                local installed_set, warning_message, probe_error = probe_single_backend(
                    backend_name,
                    backend_specification,
                    normalized_config,
                    plan_context,
                    dependencies,
                    local_database
                )
                if probe_error ~= nil then
                    return nil, probe_error
                end
                if warning_message ~= nil then
                    table.insert(warnings, warning_message)
                end
                if installed_set ~= nil then
                    installed_by_backend[backend_name] = installed_set
                end
            end

            return {
                skipped = false,
                installed_by_backend = installed_by_backend,
                warnings = warnings,
            }
        end,
        plan = function(normalized_config, probed_state, state_slice, plan_context)
            if plan_context.flags and plan_context.flags.no_packages then
                return {
                    items = {},
                    warnings = {},
                    has_changes = false,
                    state_sync = false,
                    metadata = { skipped = true },
                }
            end

            local installed_by_backend = (probed_state and probed_state.installed_by_backend) or {}
            local plan_warnings = copy_string_array(probed_state and probed_state.warnings)
            local declared_backends = (normalized_config and normalized_config.backends) or {}
            local extra_packages = (normalized_config and normalized_config.packages and normalized_config.packages.extra)
                or {}
            local ordered_extra_names = sorted_keys(extra_packages)

            local pacman_probed = plan_context.probed_by_name and plan_context.probed_by_name.pacman
            local local_database = (pacman_probed and not pacman_probed.skipped and pacman_probed.local_db) or {}
            local local_index = pacman_module.build_db_index(local_database)
            local pacman_plan = plan_context.plans_by_name and plan_context.plans_by_name.pacman
            local declared_concrete = {}
            if pacman_plan and pacman_plan.metadata and pacman_plan.metadata.declared_concrete then
                for package_name, is_present in pairs(pacman_plan.metadata.declared_concrete) do
                    if is_present then
                        declared_concrete[package_name] = true
                    end
                end
            end

            local plan_items = {}
            local install_by_backend = {}
            local desired_managed = {}

            for backend_index = 1, #ordered_extra_names do
                local backend_name = ordered_extra_names[backend_index]
                local backend_specification = declared_backends[backend_name]
                local desired_list = extra_packages[backend_name] or {}
                desired_managed[backend_name] = sorted_unique_list(desired_list)

                if backend_specification ~= nil then
                    local has_list_source = backend_specification.list ~= nil
                        or (backend_specification.list_cmd ~= nil and #backend_specification.list_cmd > 0)
                    local uses_pacman_db_directly = backend_specification.uses_pacman_db and not has_list_source
                    local installed_set = installed_by_backend[backend_name]
                    local target_username = backends_module.resolve_as_user(backend_specification, normalized_config)
                    local seen_installs = {}
                    local packages_to_install = {}

                    for package_index = 1, #desired_list do
                        local entry_name = desired_list[package_index]
                        local already_installed = false
                        if uses_pacman_db_directly then
                            already_installed = pacman_module.resolve_declared_entry(
                                entry_name,
                                local_database,
                                local_index,
                                declared_concrete
                            )
                        elseif installed_set ~= nil then
                            already_installed = installed_set[entry_name] == true
                        end
                        if not already_installed and not seen_installs[entry_name] then
                            seen_installs[entry_name] = true
                            table.insert(packages_to_install, entry_name)
                            table.insert(plan_items, {
                                action = "install",
                                target = backend_name .. ":" .. entry_name,
                                detail = target_username ~= nil and ("as " .. target_username) or backend_name,
                            })
                        end
                    end

                    if #packages_to_install > 0 then
                        install_by_backend[backend_name] = packages_to_install
                    end
                end
            end

            local previous_managed = {}
            if state_slice ~= nil and type(state_slice.managed) == "table" then
                for backend_name, package_list in pairs(state_slice.managed) do
                    previous_managed[backend_name] = sorted_unique_list(package_list)
                end
            end
            local needs_state_sync = #plan_items == 0 and not managed_maps_equal(desired_managed, previous_managed)

            return {
                items = plan_items,
                warnings = plan_warnings,
                has_changes = #plan_items > 0,
                state_sync = needs_state_sync,
                metadata = {
                    skipped = false,
                    install_by_backend = install_by_backend,
                    desired_managed = desired_managed,
                    local_db = local_database,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            if apply_context.flags and apply_context.flags.no_packages then
                return apply_context.state_slice, nil, { mutated = false }
            end

            local dependencies = resolve_dependencies(apply_context.options)
            local normalized_config = apply_context.config or {}
            local declared_backends = normalized_config.backends or {}
            local plan_metadata = provider_plan.metadata or {}
            local install_by_backend = plan_metadata.install_by_backend or {}
            local local_database = plan_metadata.local_db or {}
            local ordered_backend_names = sorted_keys(install_by_backend)
            local mutated_anything = false

            for backend_index = 1, #ordered_backend_names do
                local backend_name = ordered_backend_names[backend_index]
                local package_names = install_by_backend[backend_name]
                local backend_specification = declared_backends[backend_name]
                if backend_specification == nil then
                    return nil, "missing backend definition `" .. backend_name .. "`"
                end
                if #package_names > 0 then
                    local target_username = backends_module.resolve_as_user(backend_specification, normalized_config)
                    if backend_specification.install ~= nil then
                        local callback_context = build_callback_context(
                            backend_name,
                            backend_specification,
                            normalized_config,
                            apply_context,
                            dependencies,
                            local_database
                        )
                        local call_succeeded, callback_result, callback_error = xpcall(function()
                            return backend_specification.install(copy_string_array(package_names), callback_context)
                        end, debug and debug.traceback or tostring)
                        if not call_succeeded then
                            return nil,
                                "backend '" .. backend_name .. "' install callback failed: " .. tostring(callback_result)
                        end
                        if callback_result == nil and callback_error ~= nil then
                            return nil,
                                "backend '" .. backend_name .. "' install callback failed: " .. tostring(callback_error)
                        end
                        if callback_result == false then
                            return nil, "backend '" .. backend_name .. "' install callback returned false"
                        end
                    else
                        local command_ok, command_error = run_backend_command_template(
                            backend_name,
                            backend_specification.install_cmd,
                            package_names,
                            target_username,
                            dependencies
                        )
                        if not command_ok then
                            return nil, command_error
                        end
                    end
                    mutated_anything = true
                end
            end

            local desired_managed = plan_metadata.desired_managed or {}
            return {
                managed = desired_managed,
            }, nil, { mutated = mutated_anything }
        end,
    }
end


function backends_module.backends_remove_provider()
    return {
        name = BACKENDS_REMOVE_PROVIDER_NAME,
        title = BACKENDS_REMOVE_PROVIDER_TITLE,
        state_key = BACKENDS_STATE_KEY,
        requires_root = true,
        after = copy_string_array(BACKENDS_REMOVE_AFTER),
        before = copy_string_array(BACKENDS_REMOVE_BEFORE),
        probe = function(normalized_config, _state_slice, plan_context)
            if normalized_config.mode ~= "strict" or (plan_context.flags and plan_context.flags.no_packages) then
                return {
                    skipped = true,
                    installed_by_backend = {},
                }
            end
            local backends_probed = plan_context.probed_by_name and plan_context.probed_by_name.backends
            if backends_probed ~= nil and not backends_probed.skipped then
                return {
                    skipped = false,
                    installed_by_backend = backends_probed.installed_by_backend or {},
                }
            end
            return {
                skipped = false,
                installed_by_backend = {},
            }
        end,
        plan = function(normalized_config, probed_state, _state_slice, plan_context)
            if normalized_config.mode ~= "strict" or (plan_context.flags and plan_context.flags.no_packages) then
                return {
                    items = {},
                    warnings = {},
                    has_changes = false,
                    metadata = {
                        remove_by_backend = {},
                        removed_pacman_db_set = {},
                    },
                }
            end

            local declared_backends = (normalized_config and normalized_config.backends) or {}
            local extra_packages = (normalized_config and normalized_config.packages and normalized_config.packages.extra)
                or {}
            local installed_by_backend = (probed_state and probed_state.installed_by_backend) or {}

            local pacman_plan = plan_context.plans_by_name and plan_context.plans_by_name.pacman
            local required_installed = (pacman_plan and pacman_plan.metadata and pacman_plan.metadata.required_installed)
                or {}
            if next(required_installed) == nil then
                local pacman_probed = plan_context.probed_by_name and plan_context.probed_by_name.pacman
                if pacman_probed ~= nil and not pacman_probed.skipped and pacman_probed.local_db ~= nil then
                    required_installed = pacman_module.compute_live_required_installed(
                        normalized_config,
                        pacman_probed.local_db
                    )
                end
            end

            local ordered_backend_names = sorted_keys(declared_backends)
            local remove_by_backend = {}
            local removed_pacman_db_set = {}
            local plan_items = {}

            for backend_index = 1, #ordered_backend_names do
                local backend_name = ordered_backend_names[backend_index]
                local backend_specification = declared_backends[backend_name]
                local has_remove_handler = backend_specification.remove ~= nil
                    or (backend_specification.remove_cmd ~= nil and #backend_specification.remove_cmd > 0)
                local installed_set = installed_by_backend[backend_name]

                if has_remove_handler and installed_set ~= nil then
                    local desired_set = {}
                    local desired_list = extra_packages[backend_name] or {}
                    for package_index = 1, #desired_list do
                        desired_set[desired_list[package_index]] = true
                    end

                    local packages_to_remove = {}
                    local installed_names = sorted_keys_from_set(installed_set)
                    for name_index = 1, #installed_names do
                        local installed_package_name = installed_names[name_index]
                        local is_desired = desired_set[installed_package_name] == true
                        local is_protected_by_pacman = backend_specification.uses_pacman_db
                            and required_installed[installed_package_name] == true
                        if not is_desired and not is_protected_by_pacman then
                            table.insert(packages_to_remove, installed_package_name)
                            if backend_specification.uses_pacman_db then
                                removed_pacman_db_set[installed_package_name] = true
                            end
                            table.insert(plan_items, {
                                action = "remove",
                                target = backend_name .. ":" .. installed_package_name,
                                detail = "strict removal",
                            })
                        end
                    end

                    if #packages_to_remove > 0 then
                        remove_by_backend[backend_name] = packages_to_remove
                    end
                end
            end

            return {
                items = plan_items,
                warnings = {},
                has_changes = #plan_items > 0,
                metadata = {
                    remove_by_backend = remove_by_backend,
                    removed_pacman_db_set = removed_pacman_db_set,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            if apply_context.flags and apply_context.flags.no_packages then
                return true, nil, { mutated = false }
            end

            local dependencies = resolve_dependencies(apply_context.options)
            local normalized_config = apply_context.config or {}
            local declared_backends = normalized_config.backends or {}
            local plan_metadata = provider_plan.metadata or {}
            local remove_by_backend = plan_metadata.remove_by_backend or {}
            local ordered_backend_names = sorted_keys(remove_by_backend)
            local mutated_anything = false

            for backend_index = 1, #ordered_backend_names do
                local backend_name = ordered_backend_names[backend_index]
                local package_names = remove_by_backend[backend_name]
                local backend_specification = declared_backends[backend_name]
                if backend_specification == nil then
                    return nil, "missing backend definition `" .. backend_name .. "`"
                end
                if #package_names > 0 then
                    local target_username = backends_module.resolve_as_user(backend_specification, normalized_config)
                    if backend_specification.remove ~= nil then
                        local callback_context = build_callback_context(
                            backend_name,
                            backend_specification,
                            normalized_config,
                            apply_context,
                            dependencies,
                            {}
                        )
                        local call_succeeded, callback_result, callback_error = xpcall(function()
                            return backend_specification.remove(copy_string_array(package_names), callback_context)
                        end, debug and debug.traceback or tostring)
                        if not call_succeeded then
                            return nil,
                                "backend '" .. backend_name .. "' remove callback failed: " .. tostring(callback_result)
                        end
                        if callback_result == nil and callback_error ~= nil then
                            return nil,
                                "backend '" .. backend_name .. "' remove callback failed: " .. tostring(callback_error)
                        end
                        if callback_result == false then
                            return nil, "backend '" .. backend_name .. "' remove callback returned false"
                        end
                    else
                        local command_ok, command_error = run_backend_command_template(
                            backend_name,
                            backend_specification.remove_cmd,
                            package_names,
                            target_username,
                            dependencies
                        )
                        if not command_ok then
                            return nil, command_error
                        end
                    end
                    mutated_anything = true
                end
            end

            return true, nil, { mutated = mutated_anything }
        end,
    }
end


function backends_module.providers()
    return {
        backends = backends_module.backends_provider(),
        backends_remove = backends_module.backends_remove_provider(),
    }
end


return backends_module
