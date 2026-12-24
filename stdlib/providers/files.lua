local files_module = {}

local diff_text_module = require("archdevel.diff_text")
local hooks_module = require("archdevel.providers.hooks")

local FILES_STATE_KEY = "files"
local GLOBAL_FILES_PROVIDER_NAME = "global_files"
local GLOBAL_FILES_PROVIDER_TITLE = "Global Files"
local USER_FILES_PROVIDER_NAME = "user_files"
local USER_FILES_PROVIDER_TITLE = "User Files"
local FILES_REMOVE_PROVIDER_NAME = "files_remove"
local FILES_REMOVE_PROVIDER_TITLE = "File Removals"
local DEFAULT_HOME_ROOT = "/home"
local BACKUP_FILE_SUFFIX = ".bak"
local DEV_NULL_LABEL = "/dev/null"
local VALID_CONFLICT_ACTIONS = {
    overwrite = true,
    backup = true,
    skip = true,
}

local GLOBAL_FILES_BEFORE = { "pacman", "users", "backends", "user_files" }
local USER_FILES_AFTER = { "users", "backends" }
local USER_FILES_BEFORE = { "systemd_disable" }
local FILES_REMOVE_AFTER = { "systemd_disable" }
local FILES_REMOVE_BEFORE = { "users_remove", "systemd_enable" }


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


local function append_string_array(target_array, source_array)
    if source_array == nil then
        return
    end
    for item_index = 1, #source_array do
        table.insert(target_array, source_array[item_index])
    end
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


local function sorted_map_keys(source_table)
    local ordered_keys = {}
    for entry_key, _ in pairs(source_table) do
        table.insert(ordered_keys, entry_key)
    end
    table.sort(ordered_keys, function(left_key, right_key)
        return tostring(left_key) < tostring(right_key)
    end)
    return ordered_keys
end


local function resolve_dependencies(options_table)
    local provider_options = options_table or {}
    return {
        stat_fn = provider_options.stat_fn or core.stat,
        read_fn = provider_options.read_fn or core.read,
        write_atomic_fn = provider_options.write_atomic_fn or core.write_atomic,
        symlink_atomic_fn = provider_options.symlink_atomic_fn or core.symlink_atomic,
        remove_fn = provider_options.remove_fn or core.remove,
        user_info_fn = provider_options.user_info_fn or core.user_info,
        exec_fn = provider_options.exec_fn or core.exec,
        conflict_resolver = provider_options.conflict_resolver or files_module.conflict_resolver,
        reader = provider_options.reader,
        writer = provider_options.writer,
    }
end


local function resolve_user_home(username, user_info_function)
    local user_record = user_info_function(username)
    if user_record ~= nil and type(user_record.home) == "string" and user_record.home ~= "" then
        return user_record.home
    end
    return DEFAULT_HOME_ROOT .. "/" .. username
end


local function resolve_user_target(home_directory, relative_target)
    local cleaned_home = home_directory:gsub("/+$", "")
    if cleaned_home == "" then
        cleaned_home = "/"
    end
    local cleaned_relative = relative_target:gsub("^%./", "")
    if cleaned_home == "/" then
        return "/" .. cleaned_relative
    end
    return cleaned_home .. "/" .. cleaned_relative
end


local function format_octal_mode(mode_number)
    return string.format("%04o", mode_number)
end


local function parse_octal_mode(mode_string)
    if mode_string == nil then
        return nil
    end
    return tonumber(mode_string, 8)
end


local function describe_symlink(link_target)
    return "[symlink -> " .. tostring(link_target) .. "]\n"
end


local function load_desired_bytes(file_spec, read_function)
    if file_spec.content ~= nil then
        return file_spec.content, nil
    end
    local file_bytes, read_error = read_function(file_spec.source)
    if file_bytes == nil then
        return nil, "failed to read source file '" .. tostring(file_spec.source) .. "': " .. tostring(read_error)
    end
    return file_bytes, nil
end


local function collect_global_entries(normalized_config)
    local collected_entries = {}
    local ordered_paths = sorted_map_keys(normalized_config.files or {})
    for path_index = 1, #ordered_paths do
        local target_path = ordered_paths[path_index]
        table.insert(collected_entries, {
            path = target_path,
            owner = nil,
            spec = normalized_config.files[target_path],
        })
    end
    return collected_entries
end


local function collect_user_entries(normalized_config, user_info_function)
    local collected_entries = {}
    local declared_users = normalized_config.users or {}
    for user_index = 1, #declared_users do
        local user_entry = declared_users[user_index]
        local home_directory = resolve_user_home(user_entry.name, user_info_function)
        local ordered_targets = sorted_map_keys(user_entry.files or {})
        local resolved_for_user = {}
        for target_index = 1, #ordered_targets do
            local relative_target = ordered_targets[target_index]
            local resolved_path = resolve_user_target(home_directory, relative_target)
            table.insert(resolved_for_user, {
                path = resolved_path,
                owner = user_entry.name,
                spec = user_entry.files[relative_target],
            })
        end
        table.sort(resolved_for_user, function(left_entry, right_entry)
            return left_entry.path < right_entry.path
        end)
        for entry_index = 1, #resolved_for_user do
            table.insert(collected_entries, resolved_for_user[entry_index])
        end
    end
    return collected_entries
end


local function collect_all_declared_path_set(normalized_config, user_info_function)
    local declared_paths = {}
    local global_entries = collect_global_entries(normalized_config)
    for entry_index = 1, #global_entries do
        declared_paths[global_entries[entry_index].path] = true
    end
    local user_entries = collect_user_entries(normalized_config, user_info_function)
    for entry_index = 1, #user_entries do
        declared_paths[user_entries[entry_index].path] = true
    end
    return declared_paths
end


local function inspect_file_entry(file_entry, dependencies)
    local target_path = file_entry.path
    local file_spec = file_entry.spec
    local existing_metadata, stat_error = dependencies.stat_fn(target_path)
    if stat_error ~= nil then
        return nil, "failed to stat '" .. target_path .. "': " .. tostring(stat_error)
    end
    if existing_metadata ~= nil and existing_metadata.kind == "dir" then
        return nil, "target " .. target_path .. " is a directory; refusing to replace"
    end

    if file_spec.symlink ~= nil then
        if existing_metadata == nil then
            return {
                status = "create",
                action = "create",
                target = target_path,
                detail = "symlink -> " .. file_spec.symlink,
                diff = nil,
                existing_kind = nil,
                desired_kind = "symlink",
                desired_bytes = nil,
                existing_bytes = nil,
            }, nil
        elseif existing_metadata.kind == "symlink" and existing_metadata.target == file_spec.symlink then
            return {
                status = "unchanged",
                existing_kind = "symlink",
                desired_kind = "symlink",
            }, nil
        elseif existing_metadata.kind == "symlink" then
            local diff_output = diff_text_module.unified(
                describe_symlink(existing_metadata.target),
                describe_symlink(file_spec.symlink),
                {
                    old_label = target_path,
                    new_label = target_path,
                }
            )
            return {
                status = "conflict",
                action = "update",
                target = target_path,
                detail = "symlink -> " .. file_spec.symlink,
                diff = diff_output,
                existing_kind = "symlink",
                desired_kind = "symlink",
                desired_bytes = nil,
                existing_bytes = nil,
            }, nil
        else
            local existing_bytes, read_error = dependencies.read_fn(target_path)
            if existing_bytes == nil then
                return nil, "failed to read existing file '" .. target_path .. "': " .. tostring(read_error)
            end
            local diff_output = diff_text_module.unified(
                existing_bytes,
                describe_symlink(file_spec.symlink),
                {
                    old_label = target_path,
                    new_label = target_path,
                }
            )
            return {
                status = "conflict",
                action = "update",
                target = target_path,
                detail = "replace file with symlink -> " .. file_spec.symlink,
                diff = diff_output,
                existing_kind = existing_metadata.kind,
                desired_kind = "symlink",
                desired_bytes = nil,
                existing_bytes = existing_bytes,
            }, nil
        end
    end

    local desired_bytes, load_error = load_desired_bytes(file_spec, dependencies.read_fn)
    if desired_bytes == nil then
        return nil, load_error
    end
    local requested_mode = parse_octal_mode(file_spec.mode)

    if existing_metadata == nil then
        local detail_parts = {}
        if file_spec.mode ~= nil then
            table.insert(detail_parts, "mode " .. format_octal_mode(requested_mode))
        end
        if file_entry.owner ~= nil then
            table.insert(detail_parts, "owner " .. file_entry.owner)
        end
        local diff_output = diff_text_module.unified("", desired_bytes, {
            old_label = DEV_NULL_LABEL,
            new_label = target_path,
        })
        return {
            status = "create",
            action = "create",
            target = target_path,
            detail = table.concat(detail_parts, ", "),
            diff = diff_output,
            existing_kind = nil,
            desired_kind = "file",
            desired_bytes = desired_bytes,
            existing_bytes = nil,
        }, nil
    end

    if existing_metadata.kind == "symlink" then
        local detail_text = "replace symlink with file"
        if file_spec.mode ~= nil then
            detail_text = detail_text .. ", mode " .. format_octal_mode(requested_mode)
        end
        local diff_output = diff_text_module.unified(
            describe_symlink(existing_metadata.target),
            desired_bytes,
            {
                old_label = target_path,
                new_label = target_path,
            }
        )
        return {
            status = "conflict",
            action = "update",
            target = target_path,
            detail = detail_text,
            diff = diff_output,
            existing_kind = "symlink",
            desired_kind = "file",
            desired_bytes = desired_bytes,
            existing_bytes = nil,
        }, nil
    end

    local existing_bytes, read_error = dependencies.read_fn(target_path)
    if existing_bytes == nil then
        return nil, "failed to read existing file '" .. target_path .. "': " .. tostring(read_error)
    end

    if existing_bytes ~= desired_bytes then
        local detail_parts = {}
        if requested_mode ~= nil and existing_metadata.mode ~= requested_mode then
            table.insert(
                detail_parts,
                "mode " .. format_octal_mode(existing_metadata.mode) .. " -> " .. format_octal_mode(requested_mode)
            )
        end
        if file_entry.owner ~= nil then
            table.insert(detail_parts, "owner " .. file_entry.owner)
        end
        local diff_output = diff_text_module.unified(existing_bytes, desired_bytes, {
            old_label = target_path,
            new_label = target_path,
        })
        return {
            status = "conflict",
            action = "update",
            target = target_path,
            detail = table.concat(detail_parts, ", "),
            diff = diff_output,
            existing_kind = existing_metadata.kind,
            desired_kind = "file",
            desired_bytes = desired_bytes,
            existing_bytes = existing_bytes,
        }, nil
    end

    if requested_mode ~= nil and existing_metadata.mode ~= requested_mode then
        return {
            status = "mode_only",
            action = "update",
            target = target_path,
            detail = "mode " .. format_octal_mode(existing_metadata.mode) .. " -> " .. format_octal_mode(requested_mode),
            diff = nil,
            existing_kind = existing_metadata.kind,
            desired_kind = "file",
            desired_bytes = desired_bytes,
            existing_bytes = existing_bytes,
        }, nil
    end

    return {
        status = "unchanged",
        existing_kind = existing_metadata.kind,
        desired_kind = "file",
    }, nil
end


local function plan_file_entries(entries, state_slice, dependencies)
    local managed_set = build_string_set(state_slice and state_slice.managed)
    local plan_items = {}
    local planned_hooks = {}
    local needs_state_sync = false

    for entry_index = 1, #entries do
        local file_entry = entries[entry_index]
        local inspection, inspect_error = inspect_file_entry(file_entry, dependencies)
        if inspection == nil then
            return nil, inspect_error
        end
        if inspection.status == "unchanged" then
            if not managed_set[file_entry.path] then
                needs_state_sync = true
            end
        else
            local plan_item = {
                action = inspection.action,
                target = inspection.target,
                detail = inspection.detail,
            }
            if inspection.diff ~= nil and inspection.diff ~= "" then
                plan_item.diff = inspection.diff
            end
            table.insert(plan_items, plan_item)
            append_string_array(planned_hooks, file_entry.spec.on_change)
        end
    end

    return {
        items = plan_items,
        hooks = planned_hooks,
        has_changes = #plan_items > 0,
        state_sync = needs_state_sync,
    }, nil
end


local function apply_file_entries(entries, apply_context, dependencies)
    local managed_set = build_string_set(apply_context.state_slice and apply_context.state_slice.managed)
    local pending_on_change = {}
    local changed_count = 0

    for entry_index = 1, #entries do
        local file_entry = entries[entry_index]
        local target_path = file_entry.path
        local file_spec = file_entry.spec
        local inspection, inspect_error = inspect_file_entry(file_entry, dependencies)
        if inspection == nil then
            return nil, inspect_error
        end

        if inspection.status == "unchanged" then
            managed_set[target_path] = true
        else
            local should_write = true
            local backup_target_path = nil

            if inspection.status == "conflict" and not managed_set[target_path] then
                local resolver_context = {
                    flags = apply_context.flags or {},
                    options = apply_context.options or {},
                    reader = dependencies.reader,
                    writer = dependencies.writer,
                }
                local conflict_entry = {
                    path = target_path,
                    diff_text = inspection.diff or "",
                    existing_kind = inspection.existing_kind,
                    desired_kind = inspection.desired_kind,
                }
                local chosen_action, resolver_error = dependencies.conflict_resolver(conflict_entry, resolver_context)
                if chosen_action == nil then
                    return nil, tostring(resolver_error or ("conflict resolver failed for " .. target_path))
                end
                if not VALID_CONFLICT_ACTIONS[chosen_action] then
                    return nil,
                        "invalid conflict action '" .. tostring(chosen_action) .. "' for " .. target_path
                end
                if chosen_action == "skip" then
                    should_write = false
                elseif chosen_action == "backup" then
                    backup_target_path = target_path .. BACKUP_FILE_SUFFIX
                end
            end

            if should_write then
                if file_spec.symlink ~= nil then
                    local symlink_options = {}
                    if file_entry.owner ~= nil then
                        symlink_options.owner = file_entry.owner
                    end
                    if backup_target_path ~= nil then
                        symlink_options.backup_path = backup_target_path
                    end
                    local link_succeeded, link_error = dependencies.symlink_atomic_fn(
                        file_spec.symlink,
                        target_path,
                        symlink_options
                    )
                    if not link_succeeded then
                        return nil,
                            "failed to write symlink '" .. target_path .. "': " .. tostring(link_error)
                    end
                else
                    local write_options = {}
                    if file_spec.mode ~= nil then
                        write_options.mode = file_spec.mode
                    end
                    if file_entry.owner ~= nil then
                        write_options.owner = file_entry.owner
                    end
                    if file_spec.validate_cmd ~= nil and #file_spec.validate_cmd > 0 then
                        write_options.validate_cmd = file_spec.validate_cmd
                    end
                    if backup_target_path ~= nil then
                        write_options.backup_path = backup_target_path
                    end
                    local write_succeeded, write_error = dependencies.write_atomic_fn(
                        target_path,
                        inspection.desired_bytes,
                        write_options
                    )
                    if not write_succeeded then
                        return nil,
                            "failed to write file '" .. target_path .. "': " .. tostring(write_error)
                    end
                end

                managed_set[target_path] = true
                changed_count = changed_count + 1
                append_string_array(pending_on_change, file_spec.on_change)
            end
        end
    end

    local updated_state_slice = {
        managed = sorted_keys_from_set(managed_set),
    }
    local saved_ok, save_error = apply_context.save_state(updated_state_slice)
    if not saved_ok then
        return nil, "failed to checkpoint file state: " .. tostring(save_error)
    end

    if #pending_on_change > 0 then
        local hook_succeeded, hook_error = hooks_module.run_commands(pending_on_change, {
            exec_fn = dependencies.exec_fn,
            writer = dependencies.writer,
        })
        if not hook_succeeded then
            return nil, hook_error
        end
    end

    return updated_state_slice, nil, { mutated = changed_count > 0 }
end


function files_module.default_conflict_resolver(conflict_entry, resolver_context)
    local context_table = resolver_context or {}
    local command_flags = context_table.flags or {}
    if command_flags.skip then
        return "backup", nil
    end

    local writer_function = context_table.writer or io.write
    local reader_function = context_table.reader or function()
        if io.flush ~= nil then
            io.flush()
        end
        return io.read("*l")
    end

    writer_function("conflict: " .. conflict_entry.path .. " differs from declared config\n")
    if conflict_entry.diff_text ~= nil and conflict_entry.diff_text ~= "" then
        writer_function(conflict_entry.diff_text)
    end

    while true do
        writer_function("  [o]verwrite / [b]ackup / [s]kip / [d]iff? ")
        local user_response = reader_function()
        if user_response == nil then
            return nil, "unexpected EOF while prompting for conflict on " .. conflict_entry.path
        end
        local normalized_response = user_response:match("^%s*(.-)%s*$"):lower()
        if normalized_response == "o" or normalized_response == "overwrite" then
            return "overwrite", nil
        elseif normalized_response == "b" or normalized_response == "backup" then
            return "backup", nil
        elseif normalized_response == "s" or normalized_response == "skip" then
            return "skip", nil
        elseif normalized_response == "d" or normalized_response == "diff" then
            if conflict_entry.diff_text ~= nil and conflict_entry.diff_text ~= "" then
                writer_function(conflict_entry.diff_text)
            end
        else
            writer_function("  please enter o, b, s, or d\n")
        end
    end
end


files_module.conflict_resolver = files_module.default_conflict_resolver


function files_module.global_files_provider()
    return {
        name = GLOBAL_FILES_PROVIDER_NAME,
        title = GLOBAL_FILES_PROVIDER_TITLE,
        state_key = FILES_STATE_KEY,
        requires_root = true,
        before = copy_string_array(GLOBAL_FILES_BEFORE),
        plan = function(normalized_config, _probed_state, state_slice, plan_context)
            local dependencies = resolve_dependencies(plan_context.options)
            local entries = collect_global_entries(normalized_config)
            return plan_file_entries(entries, state_slice, dependencies)
        end,
        apply = function(_provider_plan, apply_context)
            local dependencies = resolve_dependencies(apply_context.options)
            local entries = collect_global_entries(apply_context.config)
            return apply_file_entries(entries, apply_context, dependencies)
        end,
    }
end


function files_module.user_files_provider()
    return {
        name = USER_FILES_PROVIDER_NAME,
        title = USER_FILES_PROVIDER_TITLE,
        state_key = FILES_STATE_KEY,
        requires_root = true,
        after = copy_string_array(USER_FILES_AFTER),
        before = copy_string_array(USER_FILES_BEFORE),
        plan = function(normalized_config, _probed_state, state_slice, plan_context)
            local dependencies = resolve_dependencies(plan_context.options)
            local entries = collect_user_entries(normalized_config, dependencies.user_info_fn)
            return plan_file_entries(entries, state_slice, dependencies)
        end,
        apply = function(_provider_plan, apply_context)
            local dependencies = resolve_dependencies(apply_context.options)
            local entries = collect_user_entries(apply_context.config, dependencies.user_info_fn)
            return apply_file_entries(entries, apply_context, dependencies)
        end,
    }
end


function files_module.files_remove_provider()
    return {
        name = FILES_REMOVE_PROVIDER_NAME,
        title = FILES_REMOVE_PROVIDER_TITLE,
        state_key = FILES_STATE_KEY,
        requires_root = true,
        after = copy_string_array(FILES_REMOVE_AFTER),
        before = copy_string_array(FILES_REMOVE_BEFORE),
        plan = function(normalized_config, _probed_state, state_slice, plan_context)
            if normalized_config.mode ~= "strict" then
                return {
                    items = {},
                    has_changes = false,
                }
            end
            local dependencies = resolve_dependencies(plan_context.options)
            local declared_paths = collect_all_declared_path_set(normalized_config, dependencies.user_info_fn)
            local managed_paths = sorted_keys_from_set(build_string_set(state_slice and state_slice.managed))
            local plan_items = {}
            local remove_paths = {}
            local prune_paths = {}

            for path_index = 1, #managed_paths do
                local managed_path = managed_paths[path_index]
                if not declared_paths[managed_path] then
                    local existing_metadata, stat_error = dependencies.stat_fn(managed_path)
                    if stat_error ~= nil then
                        return nil, "failed to stat managed file '" .. managed_path .. "': " .. tostring(stat_error)
                    end
                    if existing_metadata ~= nil then
                        table.insert(plan_items, {
                            action = "delete",
                            target = managed_path,
                            detail = "strict removal",
                        })
                        table.insert(remove_paths, managed_path)
                    else
                        table.insert(prune_paths, managed_path)
                    end
                end
            end

            return {
                items = plan_items,
                has_changes = #plan_items > 0,
                state_sync = #prune_paths > 0,
                metadata = {
                    remove_paths = remove_paths,
                    prune_paths = prune_paths,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            local dependencies = resolve_dependencies(apply_context.options)
            local managed_set = build_string_set(apply_context.state_slice and apply_context.state_slice.managed)
            local plan_metadata = provider_plan.metadata or {}
            local remove_paths = plan_metadata.remove_paths or {}
            local prune_paths = plan_metadata.prune_paths or {}
            local removed_count = 0

            for path_index = 1, #remove_paths do
                local target_path = remove_paths[path_index]
                local removed_ok, remove_error = dependencies.remove_fn(target_path)
                if not removed_ok then
                    return nil, "failed to remove managed file '" .. target_path .. "': " .. tostring(remove_error)
                end
                managed_set[target_path] = nil
                removed_count = removed_count + 1
            end

            for path_index = 1, #prune_paths do
                managed_set[prune_paths[path_index]] = nil
            end

            return {
                managed = sorted_keys_from_set(managed_set),
            }, nil, { mutated = removed_count > 0 }
        end,
    }
end


function files_module.providers()
    return {
        global_files = files_module.global_files_provider(),
        user_files = files_module.user_files_provider(),
        files_remove = files_module.files_remove_provider(),
    }
end


return files_module
