local users_module = {}

local USERS_STATE_KEY = "users"
local USERS_PROVIDER_NAME = "users"
local USERS_PROVIDER_TITLE = "Users"
local USERS_REMOVE_PROVIDER_NAME = "users_remove"
local USERS_REMOVE_PROVIDER_TITLE = "User Removals"
local ROOT_USER_NAME = "root"
local SUDO_USER_ENV_VAR = "SUDO_USER"

local USERS_AFTER = { "global_files", "pacman" }
local USERS_BEFORE = { "backends", "user_files", "systemd_disable" }
local USERS_REMOVE_AFTER = { "files_remove" }
local USERS_REMOVE_BEFORE = { "systemd_enable" }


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
        user_info_fn = provider_options.user_info_fn or core.user_info,
        exec_fn = provider_options.exec_fn or core.exec,
        env_getter = provider_options.env_getter or os.getenv,
    }
end


local function collect_declared_user_set(normalized_config)
    local declared_set = {}
    local declared_users = normalized_config.users or {}
    for user_index = 1, #declared_users do
        declared_set[declared_users[user_index].name] = true
    end
    return declared_set
end


local function compute_missing_groups(declared_groups, existing_groups)
    local existing_set = build_string_set(existing_groups)
    local missing_groups = {}
    local seen_missing = {}
    for group_index = 1, #declared_groups do
        local group_name = declared_groups[group_index]
        if not existing_set[group_name] and not seen_missing[group_name] then
            seen_missing[group_name] = true
            table.insert(missing_groups, group_name)
        end
    end
    return missing_groups
end


local function format_user_create_detail(user_entry)
    local detail_parts = {}
    if user_entry.create_home then
        table.insert(detail_parts, "create_home")
    end
    if user_entry.shell ~= nil and user_entry.shell ~= "" then
        table.insert(detail_parts, "shell=" .. user_entry.shell)
    end
    if user_entry.groups ~= nil and #user_entry.groups > 0 then
        table.insert(detail_parts, "groups=" .. table.concat(user_entry.groups, ","))
    end
    return table.concat(detail_parts, ", ")
end


local function format_user_update_detail(missing_groups, new_shell)
    local detail_parts = {}
    if #missing_groups > 0 then
        table.insert(detail_parts, "+groups=" .. table.concat(missing_groups, ","))
    end
    if new_shell ~= nil then
        table.insert(detail_parts, "shell=" .. new_shell)
    end
    return table.concat(detail_parts, ", ")
end


function users_module.check_removal_safety(target_username, active_sudo_user)
    if target_username == ROOT_USER_NAME then
        return nil, "safety failsafe: refusing to remove `root` user"
    end
    if active_sudo_user ~= nil and active_sudo_user ~= "" and active_sudo_user == target_username then
        return nil,
            "safety failsafe: refusing to remove active sudo user `"
                .. target_username
                .. "` (SUDO_USER)"
    end
    return true, nil
end


function users_module.users_provider()
    return {
        name = USERS_PROVIDER_NAME,
        title = USERS_PROVIDER_TITLE,
        state_key = USERS_STATE_KEY,
        requires_root = true,
        after = copy_string_array(USERS_AFTER),
        before = copy_string_array(USERS_BEFORE),
        probe = function(normalized_config, _state_slice, plan_context)
            local dependencies = resolve_dependencies(plan_context.options)
            local existing_by_name = {}
            local declared_users = normalized_config.users or {}
            for user_index = 1, #declared_users do
                local username = declared_users[user_index].name
                local user_record, lookup_error = dependencies.user_info_fn(username)
                if lookup_error ~= nil then
                    return nil, "failed to inspect user '" .. username .. "': " .. tostring(lookup_error)
                end
                if user_record ~= nil then
                    existing_by_name[username] = user_record
                end
            end
            return {
                existing_by_name = existing_by_name,
            }
        end,
        plan = function(normalized_config, probed_state, state_slice, _plan_context)
            local managed_set = build_string_set(state_slice and state_slice.managed)
            local existing_by_name = (probed_state and probed_state.existing_by_name) or {}
            local declared_users = normalized_config.users or {}
            local plan_items = {}
            local planned_changes = {}
            local needs_state_sync = false

            for user_index = 1, #declared_users do
                local user_entry = declared_users[user_index]
                local existing_user = existing_by_name[user_entry.name]
                if existing_user == nil then
                    table.insert(plan_items, {
                        action = "create",
                        target = user_entry.name,
                        detail = format_user_create_detail(user_entry),
                    })
                    table.insert(planned_changes, {
                        kind = "create",
                        name = user_entry.name,
                        create_home = user_entry.create_home == true,
                        shell = user_entry.shell,
                        groups = copy_string_array(user_entry.groups),
                    })
                else
                    local missing_groups = compute_missing_groups(user_entry.groups or {}, existing_user.groups or {})
                    local new_shell = nil
                    if user_entry.shell ~= nil and user_entry.shell ~= existing_user.shell then
                        new_shell = user_entry.shell
                    end
                    if #missing_groups > 0 or new_shell ~= nil then
                        table.insert(plan_items, {
                            action = "update",
                            target = user_entry.name,
                            detail = format_user_update_detail(missing_groups, new_shell),
                        })
                        table.insert(planned_changes, {
                            kind = "update",
                            name = user_entry.name,
                            add_groups = missing_groups,
                            shell = new_shell,
                        })
                    elseif not managed_set[user_entry.name] then
                        needs_state_sync = true
                    end
                end
            end

            return {
                items = plan_items,
                has_changes = #plan_items > 0,
                state_sync = needs_state_sync,
                metadata = {
                    changes = planned_changes,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            local dependencies = resolve_dependencies(apply_context.options)
            local plan_metadata = provider_plan.metadata or {}
            local planned_changes = plan_metadata.changes or {}
            local changed_count = 0

            for change_index = 1, #planned_changes do
                local user_change = planned_changes[change_index]
                if user_change.kind == "create" then
                    local useradd_argv = { "useradd" }
                    if user_change.create_home then
                        table.insert(useradd_argv, "-m")
                    end
                    if user_change.shell ~= nil and user_change.shell ~= "" then
                        table.insert(useradd_argv, "-s")
                        table.insert(useradd_argv, user_change.shell)
                    end
                    if user_change.groups ~= nil and #user_change.groups > 0 then
                        table.insert(useradd_argv, "-G")
                        table.insert(useradd_argv, table.concat(user_change.groups, ","))
                    end
                    table.insert(useradd_argv, user_change.name)
                    local exec_result, spawn_error = dependencies.exec_fn(useradd_argv, { capture = false })
                    if exec_result == nil then
                        return nil, "failed to run useradd for `" .. user_change.name .. "`: " .. tostring(spawn_error)
                    end
                    if exec_result.code ~= 0 then
                        return nil,
                            "useradd failed for `" .. user_change.name .. "` with status " .. tostring(exec_result.code)
                    end
                    changed_count = changed_count + 1
                elseif user_change.kind == "update" then
                    local usermod_argv = { "usermod" }
                    if user_change.add_groups ~= nil and #user_change.add_groups > 0 then
                        table.insert(usermod_argv, "-aG")
                        table.insert(usermod_argv, table.concat(user_change.add_groups, ","))
                    end
                    if user_change.shell ~= nil and user_change.shell ~= "" then
                        table.insert(usermod_argv, "-s")
                        table.insert(usermod_argv, user_change.shell)
                    end
                    table.insert(usermod_argv, user_change.name)
                    local exec_result, spawn_error = dependencies.exec_fn(usermod_argv, { capture = false })
                    if exec_result == nil then
                        return nil, "failed to run usermod for `" .. user_change.name .. "`: " .. tostring(spawn_error)
                    end
                    if exec_result.code ~= 0 then
                        return nil,
                            "usermod failed for `" .. user_change.name .. "` with status " .. tostring(exec_result.code)
                    end
                    changed_count = changed_count + 1
                end
            end

            local managed_set = build_string_set(apply_context.state_slice and apply_context.state_slice.managed)
            local declared_users = (apply_context.config and apply_context.config.users) or {}
            for user_index = 1, #declared_users do
                managed_set[declared_users[user_index].name] = true
            end

            return {
                managed = sorted_keys_from_set(managed_set),
            }, nil, { mutated = changed_count > 0 }
        end,
    }
end


function users_module.users_remove_provider()
    return {
        name = USERS_REMOVE_PROVIDER_NAME,
        title = USERS_REMOVE_PROVIDER_TITLE,
        state_key = USERS_STATE_KEY,
        requires_root = true,
        after = copy_string_array(USERS_REMOVE_AFTER),
        before = copy_string_array(USERS_REMOVE_BEFORE),
        probe = function(normalized_config, state_slice, plan_context)
            if normalized_config.mode ~= "strict" then
                return { existing_dropped = {} }
            end
            local dependencies = resolve_dependencies(plan_context.options)
            local declared_set = collect_declared_user_set(normalized_config)
            local managed_usernames = sorted_keys_from_set(build_string_set(state_slice and state_slice.managed))
            local existing_dropped = {}

            for user_index = 1, #managed_usernames do
                local username = managed_usernames[user_index]
                if not declared_set[username] then
                    local user_record, lookup_error = dependencies.user_info_fn(username)
                    if lookup_error ~= nil then
                        return nil, "failed to inspect user '" .. username .. "': " .. tostring(lookup_error)
                    end
                    existing_dropped[username] = user_record ~= nil
                end
            end

            return {
                existing_dropped = existing_dropped,
            }
        end,
        plan = function(normalized_config, probed_state, state_slice, plan_context)
            if normalized_config.mode ~= "strict" then
                return {
                    items = {},
                    has_changes = false,
                }
            end
            local dependencies = resolve_dependencies(plan_context.options)
            local active_sudo_user = dependencies.env_getter(SUDO_USER_ENV_VAR)
            local declared_set = collect_declared_user_set(normalized_config)
            local managed_usernames = sorted_keys_from_set(build_string_set(state_slice and state_slice.managed))
            local existing_dropped = (probed_state and probed_state.existing_dropped) or {}
            local plan_items = {}
            local remove_users = {}
            local prune_users = {}

            for user_index = 1, #managed_usernames do
                local username = managed_usernames[user_index]
                if not declared_set[username] then
                    if existing_dropped[username] then
                        local safe_ok, safety_error = users_module.check_removal_safety(username, active_sudo_user)
                        if not safe_ok then
                            return nil, safety_error
                        end
                        table.insert(plan_items, {
                            action = "remove",
                            target = username,
                            detail = "strict removal",
                        })
                        table.insert(remove_users, username)
                    else
                        table.insert(prune_users, username)
                    end
                end
            end

            return {
                items = plan_items,
                has_changes = #plan_items > 0,
                state_sync = #prune_users > 0,
                metadata = {
                    remove_users = remove_users,
                    prune_users = prune_users,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            local dependencies = resolve_dependencies(apply_context.options)
            local active_sudo_user = dependencies.env_getter(SUDO_USER_ENV_VAR)
            local plan_metadata = provider_plan.metadata or {}
            local remove_users = plan_metadata.remove_users or {}
            local removed_count = 0

            for user_index = 1, #remove_users do
                local username = remove_users[user_index]
                local safe_ok, safety_error = users_module.check_removal_safety(username, active_sudo_user)
                if not safe_ok then
                    return nil, safety_error
                end
                local exec_result, spawn_error = dependencies.exec_fn({ "userdel", username }, { capture = false })
                if exec_result == nil then
                    return nil, "failed to run userdel for `" .. username .. "`: " .. tostring(spawn_error)
                end
                if exec_result.code ~= 0 then
                    return nil, "userdel failed for `" .. username .. "` with status " .. tostring(exec_result.code)
                end
                removed_count = removed_count + 1
            end

            local declared_set = collect_declared_user_set(apply_context.config or {})
            return {
                managed = sorted_keys_from_set(declared_set),
            }, nil, { mutated = removed_count > 0 }
        end,
    }
end


function users_module.providers()
    return {
        users = users_module.users_provider(),
        users_remove = users_module.users_remove_provider(),
    }
end


return users_module
