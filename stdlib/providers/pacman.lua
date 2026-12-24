local pacman_module = {}

local PACMAN_STATE_KEY = "pacman"
local PACMAN_PROVIDER_NAME = "pacman"
local PACMAN_PROVIDER_TITLE = "Pacman Packages"
local PACMAN_REMOVE_PROVIDER_NAME = "pacman_remove"
local PACMAN_REMOVE_PROVIDER_TITLE = "Pacman Removals"
local PACMAN_BINARY_NAME = "pacman"
local VERCMP_BINARY_NAME = "vercmp"
local PACMAN_NONE_VALUE = "None"
local EXPLICIT_INSTALL_REASON_PREFIX = "Explicitly installed"
local DEFAULT_CACHE_DIRECTORY = "/var/cache/pacman/pkg"
local KERNEL_MODULES_DIRECTORY = "/usr/lib/modules"
local BASE_META_PACKAGE_NAME = "base"
local PACKAGE_ARCHIVE_MARKER = ".pkg.tar."
local UNCOMPRESSED_ARCHIVE_SUFFIX = ".pkg.tar"

local VALID_PACKAGE_ARCHIVE_EXTENSIONS = {
    zst = true,
    xz = true,
    gz = true,
    bz2 = true,
    lz4 = true,
    lzo = true,
    Z = true,
}

local PACMAN_AFTER = { "global_files" }
local PACMAN_BEFORE = { "users", "backends", "user_files", "systemd_disable" }
local PACMAN_REMOVE_AFTER = { "pacman", "systemd_disable", "files_remove", "backends_remove" }
local PACMAN_REMOVE_BEFORE = { "users_remove", "systemd_enable" }

local ACTIVE_FIELD_NONE = 0
local ACTIVE_FIELD_GROUPS = 1
local ACTIVE_FIELD_PROVIDES = 2
local ACTIVE_FIELD_DEPENDS = 3


local function resolve_dependencies(options_table)
    local provider_options = options_table or {}
    return {
        exec_fn = provider_options.exec_fn or core.exec,
        stat_fn = provider_options.stat_fn or core.stat,
        walk_fn = provider_options.walk_fn or core.walk,
        cache_dir = provider_options.cache_dir or DEFAULT_CACHE_DIRECTORY,
        modules_dir = provider_options.modules_dir or KERNEL_MODULES_DIRECTORY,
        kernel_images_fn = provider_options.kernel_images_fn,
        prompt_fn = provider_options.prompt_fn,
        reader = provider_options.reader or function()
            return io.read("*l")
        end,
        writer = provider_options.writer or io.write,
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


local function push_space_separated_tokens(target_list, raw_value)
    for token_text in string.gmatch(raw_value, "%S+") do
        if token_text ~= "" and token_text ~= PACMAN_NONE_VALUE then
            table.insert(target_list, token_text)
        end
    end
end


local function insert_sorted_set_entry(map_of_sets, map_key, member_name)
    local existing_set = map_of_sets[map_key]
    if existing_set == nil then
        existing_set = {}
        map_of_sets[map_key] = existing_set
    end
    existing_set[member_name] = true
end


local function sort_map_of_sets(map_of_sets)
    local sorted_map = {}
    for map_key, member_set in pairs(map_of_sets) do
        sorted_map[map_key] = sorted_keys_from_set(member_set)
    end
    return sorted_map
end


local function build_pacman_upgrade_arguments(operation_flag, packages_to_install)
    local command_arguments = { PACMAN_BINARY_NAME, operation_flag, "--needed", "--noconfirm" }
    if packages_to_install ~= nil and #packages_to_install > 0 then
        table.insert(command_arguments, "--")
        for package_index = 1, #packages_to_install do
            table.insert(command_arguments, packages_to_install[package_index])
        end
    end
    return command_arguments
end


local function run_pacman_command(command_arguments, context_message, failure_label, dependencies)
    local exec_result, spawn_error = dependencies.exec_fn(command_arguments, { capture = false })
    if exec_result == nil then
        return nil, context_message .. ": " .. tostring(spawn_error)
    end
    if exec_result.code ~= 0 then
        return nil, failure_label .. " failed with status " .. tostring(exec_result.code)
    end
    return true, nil
end


local function run_pacman_offline_upgrade(archive_paths, context_message, failure_label, dependencies)
    local command_arguments = { PACMAN_BINARY_NAME, "-U", "--needed", "--noconfirm", "--" }
    for archive_index = 1, #archive_paths do
        table.insert(command_arguments, archive_paths[archive_index])
    end
    return run_pacman_command(command_arguments, context_message, failure_label, dependencies)
end


local function prompt_upgrade_fallback(has_packages_to_install, failure_description, dependencies)
    if dependencies.prompt_fn ~= nil then
        local custom_action = dependencies.prompt_fn(has_packages_to_install, failure_description)
        if custom_action == "cache" or custom_action == "skip" or custom_action == "abort" then
            return custom_action, nil
        end
        return nil, "invalid upgrade fallback action: " .. tostring(custom_action)
    end

    while true do
        if has_packages_to_install then
            dependencies.writer("  [c]ache fallback (-U) / [s]kip packages & continue / [a]bort? ")
        else
            dependencies.writer("  [s]kip packages & continue / [a]bort? ")
        end
        if io.flush ~= nil then
            io.flush()
        end
        local response_line = dependencies.reader()
        if response_line == nil then
            return nil, "unexpected EOF while prompting for pacman -Syu fallback"
        end
        local normalized_response = string.lower(string.match(response_line, "^%s*(.-)%s*$") or "")
        if has_packages_to_install and (normalized_response == "c" or normalized_response == "cache") then
            return "cache", nil
        elseif normalized_response == "s" or normalized_response == "skip" then
            return "skip", nil
        elseif normalized_response == "a" or normalized_response == "abort" then
            return "abort", nil
        elseif has_packages_to_install then
            dependencies.writer("  please enter c, s, or a\n")
        else
            dependencies.writer("  please enter s or a\n")
        end
    end
end


local function compare_package_versions(first_version, second_version, dependencies)
    local exec_result = dependencies.exec_fn(
        { VERCMP_BINARY_NAME, first_version, second_version },
        { capture = true }
    )
    if exec_result ~= nil and exec_result.code == 0 then
        local trimmed_output = string.match(exec_result.stdout or "", "^%s*(.-)%s*$")
        local numeric_result = tonumber(trimmed_output)
        if numeric_result ~= nil then
            if numeric_result > 0 then
                return 1
            elseif numeric_result < 0 then
                return -1
            else
                return 0
            end
        end
    end
    if first_version > second_version then
        return 1
    elseif first_version < second_version then
        return -1
    end
    return 0
end


local function pick_provider_for_declared(token_text, local_database, local_index, declared_concrete)
    local candidate_providers = pacman_module.providers_for(local_index, token_text)
    if candidate_providers == nil or #candidate_providers == 0 then
        return nil
    end
    for provider_index = 1, #candidate_providers do
        local provider_name = candidate_providers[provider_index]
        if declared_concrete[provider_name] then
            return provider_name
        end
    end
    for provider_index = 1, #candidate_providers do
        local provider_name = candidate_providers[provider_index]
        local package_info = local_database[provider_name]
        if package_info ~= nil and package_info.explicit then
            return provider_name
        end
    end
    return candidate_providers[1]
end


local function list_kernel_image_paths(modules_directory, dependencies)
    if dependencies.kernel_images_fn ~= nil then
        return dependencies.kernel_images_fn(modules_directory)
    end
    local directory_metadata, stat_error = dependencies.stat_fn(modules_directory)
    if stat_error ~= nil then
        return nil, "failed to stat " .. modules_directory .. ": " .. tostring(stat_error)
    end
    if directory_metadata == nil or directory_metadata.kind ~= "dir" then
        return {}, nil
    end

    local exec_result, spawn_error = dependencies.exec_fn(
        {
            "sh",
            "-c",
            'for kernel_path in "$1"/*/vmlinuz; do [ -f "$kernel_path" ] && printf "%s\\n" "$kernel_path"; done; exit 0',
            "archdevel-kernels",
            modules_directory,
        },
        { capture = true }
    )
    if exec_result == nil then
        return nil, "failed to scan kernel images in " .. modules_directory .. ": " .. tostring(spawn_error)
    end
    local image_paths = {}
    for line_text in string.gmatch((exec_result.stdout or "") .. "\n", "(.-)\n") do
        local trimmed_path = string.match(line_text, "^%s*(.-)%s*$")
        if trimmed_path ~= nil and trimmed_path ~= "" then
            table.insert(image_paths, trimmed_path)
        end
    end
    table.sort(image_paths)
    return image_paths, nil
end


local function split_last_hyphen_token(text_value)
    local position = string.match(text_value, "^.*()-")
    if position == nil then
        return nil, nil
    end
    return string.sub(text_value, 1, position - 1), string.sub(text_value, position + 1)
end


function pacman_module.strip_version_constraint(token_text)
    if type(token_text) ~= "string" then
        return ""
    end
    local stripped_token = string.match(token_text, "^([^=<>]+)")
    if stripped_token == nil then
        return token_text
    end
    return stripped_token
end


function pacman_module.parse_pacman_info(raw_output)
    local parsed_packages = {}
    if type(raw_output) ~= "string" or raw_output == "" then
        return parsed_packages
    end

    local current_package = {
        name = "",
        explicit = false,
        groups = {},
        provides = {},
        depends = {},
    }
    local active_field = ACTIVE_FIELD_NONE

    local function flush_current_package()
        if current_package.name ~= "" then
            if parsed_packages[current_package.name] == nil then
                parsed_packages[current_package.name] = current_package
            end
            current_package = {
                name = "",
                explicit = false,
                groups = {},
                provides = {},
                depends = {},
            }
        end
    end

    for raw_line in string.gmatch(raw_output .. "\n", "(.-)\n") do
        local line_text = string.gsub(raw_line, "\r$", "")
        if string.match(line_text, "^%s*$") ~= nil then
            flush_current_package()
            active_field = ACTIVE_FIELD_NONE
        else
            local first_character = string.sub(line_text, 1, 1)
            if first_character == " " or first_character == "\t" then
                if active_field == ACTIVE_FIELD_GROUPS then
                    push_space_separated_tokens(current_package.groups, line_text)
                elseif active_field == ACTIVE_FIELD_PROVIDES then
                    push_space_separated_tokens(current_package.provides, line_text)
                elseif active_field == ACTIVE_FIELD_DEPENDS then
                    push_space_separated_tokens(current_package.depends, line_text)
                end
            else
                local colon_position = string.find(line_text, ":", 1, true)
                if colon_position == nil then
                    active_field = ACTIVE_FIELD_NONE
                else
                    local field_key = string.match(string.sub(line_text, 1, colon_position - 1), "^%s*(.-)%s*$")
                    local field_value = string.match(string.sub(line_text, colon_position + 1), "^%s*(.-)%s*$")
                    if field_key == "Name" then
                        if current_package.name ~= "" then
                            flush_current_package()
                        end
                        current_package.name = field_value
                        active_field = ACTIVE_FIELD_NONE
                    elseif field_key == "Groups" then
                        push_space_separated_tokens(current_package.groups, field_value)
                        active_field = ACTIVE_FIELD_GROUPS
                    elseif field_key == "Provides" then
                        push_space_separated_tokens(current_package.provides, field_value)
                        active_field = ACTIVE_FIELD_PROVIDES
                    elseif field_key == "Depends On" then
                        push_space_separated_tokens(current_package.depends, field_value)
                        active_field = ACTIVE_FIELD_DEPENDS
                    elseif field_key == "Install Reason" then
                        current_package.explicit =
                            string.sub(field_value, 1, #EXPLICIT_INSTALL_REASON_PREFIX)
                            == EXPLICIT_INSTALL_REASON_PREFIX
                        active_field = ACTIVE_FIELD_NONE
                    else
                        active_field = ACTIVE_FIELD_NONE
                    end
                end
            end
        end
    end

    flush_current_package()
    return parsed_packages
end


function pacman_module.build_db_index(local_database)
    local group_sets = {}
    local exact_provide_sets = {}
    local base_provide_sets = {}

    for package_name, package_info in pairs(local_database or {}) do
        local resolved_name = package_info.name or package_name
        local package_groups = package_info.groups or {}
        for group_index = 1, #package_groups do
            insert_sorted_set_entry(group_sets, package_groups[group_index], resolved_name)
        end
        local package_provides = package_info.provides or {}
        for provide_index = 1, #package_provides do
            local provide_token = package_provides[provide_index]
            insert_sorted_set_entry(exact_provide_sets, provide_token, resolved_name)
            local base_provide = pacman_module.strip_version_constraint(provide_token)
            insert_sorted_set_entry(base_provide_sets, base_provide, resolved_name)
        end
    end

    return {
        groups = sort_map_of_sets(group_sets),
        exact_provides = sort_map_of_sets(exact_provide_sets),
        base_provides = sort_map_of_sets(base_provide_sets),
    }
end


function pacman_module.providers_for(local_index, token_text)
    if string.find(token_text, "=", 1, true) ~= nil then
        local exact_matches = local_index.exact_provides[token_text]
        if exact_matches ~= nil and #exact_matches > 0 then
            return exact_matches
        end
    end
    return local_index.base_provides[pacman_module.strip_version_constraint(token_text)]
end


function pacman_module.seed_declared_concrete(normalized_config, local_database)
    local declared_concrete = {}
    local function add_if_local(entry_name)
        local base_name = pacman_module.strip_version_constraint(entry_name)
        if local_database[base_name] ~= nil then
            declared_concrete[base_name] = true
        end
    end

    local packages_section = (normalized_config and normalized_config.packages) or {}
    local pacman_packages = packages_section.pacman or {}
    for package_index = 1, #pacman_packages do
        add_if_local(pacman_packages[package_index])
    end

    local extra_packages = packages_section.extra or {}
    local declared_backends = (normalized_config and normalized_config.backends) or {}
    for backend_name, backend_package_list in pairs(extra_packages) do
        local backend_specification = declared_backends[backend_name]
        if backend_specification ~= nil and backend_specification.uses_pacman_db then
            for package_index = 1, #backend_package_list do
                add_if_local(backend_package_list[package_index])
            end
        end
    end

    return declared_concrete
end


function pacman_module.resolve_declared_entry(entry_name, local_database, local_index, declared_concrete)
    local base_name = pacman_module.strip_version_constraint(entry_name)
    if local_database[base_name] ~= nil then
        declared_concrete[base_name] = true
        return true
    end
    local group_members = local_index.groups[base_name]
    if group_members ~= nil and #group_members > 0 then
        for member_index = 1, #group_members do
            declared_concrete[group_members[member_index]] = true
        end
        return true
    end
    local picked_provider = pick_provider_for_declared(entry_name, local_database, local_index, declared_concrete)
    if picked_provider ~= nil then
        declared_concrete[picked_provider] = true
        return true
    end
    return false
end


function pacman_module.compute_required_installed(local_database, declared_concrete)
    local local_index = pacman_module.build_db_index(local_database)
    local required_installed = {}
    local pending_queue = {}
    local queue_head = 1

    local initial_names = sorted_keys_from_set(declared_concrete)
    for name_index = 1, #initial_names do
        local package_name = initial_names[name_index]
        required_installed[package_name] = true
        table.insert(pending_queue, package_name)
    end

    while queue_head <= #pending_queue do
        local current_package_name = pending_queue[queue_head]
        queue_head = queue_head + 1
        local package_info = local_database[current_package_name]
        if package_info ~= nil then
            local dependencies_list = package_info.depends or {}
            for dependency_index = 1, #dependencies_list do
                local raw_dependency = dependencies_list[dependency_index]
                local dependency_base = pacman_module.strip_version_constraint(raw_dependency)
                if local_database[dependency_base] ~= nil then
                    if not required_installed[dependency_base] then
                        required_installed[dependency_base] = true
                        table.insert(pending_queue, dependency_base)
                    end
                else
                    local candidate_providers = pacman_module.providers_for(local_index, raw_dependency)
                    if candidate_providers ~= nil and #candidate_providers > 0 then
                        local already_satisfied = false
                        for provider_index = 1, #candidate_providers do
                            if required_installed[candidate_providers[provider_index]] then
                                already_satisfied = true
                                break
                            end
                        end
                        if not already_satisfied then
                            local chosen_provider = nil
                            for provider_index = 1, #candidate_providers do
                                local candidate_name = candidate_providers[provider_index]
                                local candidate_info = local_database[candidate_name]
                                if candidate_info ~= nil and not candidate_info.explicit then
                                    chosen_provider = candidate_name
                                    break
                                end
                            end
                            if chosen_provider == nil then
                                chosen_provider = candidate_providers[1]
                            end
                            if not required_installed[chosen_provider] then
                                required_installed[chosen_provider] = true
                                table.insert(pending_queue, chosen_provider)
                            end
                        end
                    end
                end
            end
        end
    end

    return required_installed
end


function pacman_module.compute_live_required_installed(normalized_config, local_database)
    local local_index = pacman_module.build_db_index(local_database)
    local declared_concrete = pacman_module.seed_declared_concrete(normalized_config, local_database)
    local packages_section = (normalized_config and normalized_config.packages) or {}
    local pacman_packages = packages_section.pacman or {}
    for package_index = 1, #pacman_packages do
        pacman_module.resolve_declared_entry(
            pacman_packages[package_index],
            local_database,
            local_index,
            declared_concrete
        )
    end
    local extra_packages = packages_section.extra or {}
    local declared_backends = (normalized_config and normalized_config.backends) or {}
    for backend_name, backend_package_list in pairs(extra_packages) do
        local backend_specification = declared_backends[backend_name]
        if backend_specification ~= nil and backend_specification.uses_pacman_db then
            for package_index = 1, #backend_package_list do
                pacman_module.resolve_declared_entry(
                    backend_package_list[package_index],
                    local_database,
                    local_index,
                    declared_concrete
                )
            end
        end
    end
    return pacman_module.compute_required_installed(local_database, declared_concrete)
end


function pacman_module.probe_local_db(dependencies)
    local exec_result, spawn_error = dependencies.exec_fn(
        { PACMAN_BINARY_NAME, "-Qi" },
        { capture = true, env = { LC_ALL = "C" } }
    )
    if exec_result == nil then
        return nil, "failed to run `pacman -Qi`: " .. tostring(spawn_error)
    end
    if exec_result.code ~= 0 then
        local trimmed_stderr = string.match(exec_result.stderr or "", "^%s*(.-)%s*$") or ""
        return nil,
            "`pacman -Qi` failed with status " .. tostring(exec_result.code)
                .. (trimmed_stderr ~= "" and (": " .. trimmed_stderr) or "")
    end
    return pacman_module.parse_pacman_info(exec_result.stdout or ""), nil
end


function pacman_module.snapshot_installed_versions(dependencies)
    local exec_result = dependencies.exec_fn(
        { PACMAN_BINARY_NAME, "-Q" },
        { capture = true, env = { LC_ALL = "C" } }
    )
    if exec_result == nil or exec_result.code ~= 0 then
        return nil
    end
    return exec_result.stdout or ""
end


function pacman_module.parse_pkg_archive_name(archive_filename)
    if type(archive_filename) ~= "string" or archive_filename == "" then
        return nil
    end
    local archive_stem = nil
    if string.sub(archive_filename, -#UNCOMPRESSED_ARCHIVE_SUFFIX) == UNCOMPRESSED_ARCHIVE_SUFFIX then
        archive_stem = string.sub(archive_filename, 1, -#UNCOMPRESSED_ARCHIVE_SUFFIX - 1)
    else
        local marker_position = string.find(archive_filename, PACKAGE_ARCHIVE_MARKER, 1, true)
        if marker_position == nil then
            return nil
        end
        local compression_extension = string.sub(archive_filename, marker_position + #PACKAGE_ARCHIVE_MARKER)
        if not VALID_PACKAGE_ARCHIVE_EXTENSIONS[compression_extension] then
            return nil
        end
        archive_stem = string.sub(archive_filename, 1, marker_position - 1)
    end

    local stem_without_architecture, architecture = split_last_hyphen_token(archive_stem)
    if stem_without_architecture == nil or architecture == nil or architecture == "" then
        return nil
    end
    local stem_without_release, package_release = split_last_hyphen_token(stem_without_architecture)
    if stem_without_release == nil or package_release == nil or package_release == "" then
        return nil
    end
    local package_name, package_version = split_last_hyphen_token(stem_without_release)
    if package_name == nil or package_name == "" or package_version == nil or package_version == "" then
        return nil
    end
    return package_name, package_version .. "-" .. package_release
end


function pacman_module.resolve_cached_packages(cache_directory, requested_packages, dependencies)
    local active_dependencies = dependencies or resolve_dependencies(nil)
    local directory_metadata, stat_error = active_dependencies.stat_fn(cache_directory)
    if stat_error ~= nil then
        return nil, "failed to stat pacman cache directory " .. cache_directory .. ": " .. tostring(stat_error)
    end
    if directory_metadata == nil or directory_metadata.kind ~= "dir" then
        return nil, "pacman package cache directory does not exist: " .. cache_directory
    end

    local walked_entries, walk_error = active_dependencies.walk_fn(cache_directory)
    if walked_entries == nil then
        return nil, "failed to read pacman cache directory " .. cache_directory .. ": " .. tostring(walk_error)
    end

    local wanted_package_set = {}
    for package_index = 1, #requested_packages do
        wanted_package_set[requested_packages[package_index]] = true
    end

    local newest_archive_by_package = {}
    for entry_index = 1, #walked_entries do
        local walked_entry = walked_entries[entry_index]
        local relative_name = walked_entry.relative or ""
        local is_top_level = string.find(relative_name, "/", 1, true) == nil
        local is_archive_entry = walked_entry.kind == "file" or walked_entry.kind == "symlink"
        if is_top_level and is_archive_entry then
            local package_name, package_version = pacman_module.parse_pkg_archive_name(relative_name)
            if package_name ~= nil and wanted_package_set[package_name] then
                local existing_best = newest_archive_by_package[package_name]
                if existing_best == nil
                    or compare_package_versions(package_version, existing_best.version, active_dependencies) > 0
                then
                    newest_archive_by_package[package_name] = {
                        version = package_version,
                        path = walked_entry.path,
                    }
                end
            end
        end
    end

    local resolved_archive_paths = {}
    local missing_package_names = {}
    for package_index = 1, #requested_packages do
        local package_name = requested_packages[package_index]
        local best_entry = newest_archive_by_package[package_name]
        if best_entry ~= nil then
            table.insert(resolved_archive_paths, best_entry.path)
        else
            table.insert(missing_package_names, package_name)
        end
    end

    if #missing_package_names > 0 then
        return nil,
            "offline cache reinstall missing package(s) in "
                .. cache_directory
                .. ": "
                .. table.concat(missing_package_names, ", ")
    end

    return resolved_archive_paths, nil
end


function pacman_module.detect_installed_kernels(dependencies)
    local active_dependencies = dependencies or resolve_dependencies(nil)
    local kernel_image_paths, list_error = list_kernel_image_paths(active_dependencies.modules_dir, active_dependencies)
    if kernel_image_paths == nil then
        return nil, list_error
    end

    local installed_kernel_packages = {}
    for image_index = 1, #kernel_image_paths do
        local kernel_image_path = kernel_image_paths[image_index]
        local exec_result, spawn_error = active_dependencies.exec_fn(
            { PACMAN_BINARY_NAME, "-Qoq", "--", kernel_image_path },
            { capture = true }
        )
        if exec_result == nil then
            return nil,
                "failed to run `pacman -Qoq` on " .. kernel_image_path .. ": " .. tostring(spawn_error)
        end
        if exec_result.code == 0 then
            for output_line in string.gmatch((exec_result.stdout or "") .. "\n", "(.-)\n") do
                local package_name = string.match(output_line, "^%s*(.-)%s*$")
                if package_name ~= nil and package_name ~= "" then
                    installed_kernel_packages[package_name] = true
                end
            end
        else
            active_dependencies.stderr_writer(
                "warning: ignoring unowned kernel image "
                    .. kernel_image_path
                    .. " (not owned by a pacman package)\n"
            )
        end
    end

    return installed_kernel_packages, nil
end


function pacman_module.package_looks_like_kernel_in_sync_db(package_name, dependencies)
    local active_dependencies = dependencies or resolve_dependencies(nil)
    local exec_result = active_dependencies.exec_fn(
        { PACMAN_BINARY_NAME, "-Si", "--", package_name },
        { capture = true, env = { LC_ALL = "C" } }
    )
    if exec_result == nil or exec_result.code ~= 0 then
        return false
    end

    local parsed_sync_info = pacman_module.parse_pacman_info(exec_result.stdout or "")
    for _, package_info in pairs(parsed_sync_info) do
        local depends_on_initramfs = false
        local depends_on_kmod = false
        local dependencies_list = package_info.depends or {}
        for dependency_index = 1, #dependencies_list do
            local dependency_token = dependencies_list[dependency_index]
            if dependency_token == "initramfs"
                or string.sub(dependency_token, 1, 10) == "mkinitcpio"
                or string.sub(dependency_token, 1, 6) == "dracut"
            then
                depends_on_initramfs = true
            end
            if dependency_token == "kmod" or string.sub(dependency_token, 1, 5) == "kmod=" then
                depends_on_kmod = true
            end
        end
        if depends_on_initramfs and depends_on_kmod then
            return true
        end
    end

    return false
end


function pacman_module.check_strict_removal_safety(
    installed_kernel_packages,
    removal_package_list,
    replacement_kernel_planned
)
    local removal_package_set = {}
    for removal_index = 1, #removal_package_list do
        local package_name = removal_package_list[removal_index]
        removal_package_set[package_name] = true
        if package_name == BASE_META_PACKAGE_NAME then
            return nil,
                "safety failsafe: refusing to remove `base` package in strict mode (declare \"base\" in packages.pacman)"
        end
    end

    local kernel_names = sorted_keys_from_set(installed_kernel_packages)
    if #kernel_names > 0 then
        local remaining_kernel_count = 0
        for kernel_index = 1, #kernel_names do
            if not removal_package_set[kernel_names[kernel_index]] then
                remaining_kernel_count = remaining_kernel_count + 1
            end
        end
        if remaining_kernel_count == 0 and not replacement_kernel_planned then
            return nil,
                "safety failsafe: refusing to remove all installed kernel package(s) ("
                    .. table.concat(kernel_names, ", ")
                    .. ") without a replacement kernel declared in packages.pacman"
        end
    end

    return true, nil
end


function pacman_module.pacman_provider()
    return {
        name = PACMAN_PROVIDER_NAME,
        title = PACMAN_PROVIDER_TITLE,
        state_key = PACMAN_STATE_KEY,
        requires_root = true,
        after = copy_string_array(PACMAN_AFTER),
        before = copy_string_array(PACMAN_BEFORE),
        probe = function(_normalized_config, _state_slice, plan_context)
            if plan_context.flags and plan_context.flags.no_packages then
                return {
                    skipped = true,
                    local_db = {},
                }
            end
            local dependencies = resolve_dependencies(plan_context.options)
            local local_database, probe_error = pacman_module.probe_local_db(dependencies)
            if local_database == nil then
                return nil, probe_error
            end
            return {
                skipped = false,
                local_db = local_database,
            }
        end,
        plan = function(normalized_config, probed_state, state_slice, plan_context)
            if plan_context.flags and plan_context.flags.no_packages then
                return {
                    items = {},
                    has_changes = false,
                    state_sync = false,
                    metadata = { skipped = true },
                }
            end

            local is_offline = plan_context.flags ~= nil and plan_context.flags.offline == true
            local local_database = (probed_state and probed_state.local_db) or {}
            local local_index = pacman_module.build_db_index(local_database)
            local declared_concrete = pacman_module.seed_declared_concrete(normalized_config, local_database)

            local packages_section = (normalized_config and normalized_config.packages) or {}
            local declared_pacman_packages = packages_section.pacman or {}
            local seen_installs = {}
            local pacman_install = {}

            for package_index = 1, #declared_pacman_packages do
                local entry_name = declared_pacman_packages[package_index]
                local satisfied = pacman_module.resolve_declared_entry(
                    entry_name,
                    local_database,
                    local_index,
                    declared_concrete
                )
                if not satisfied and not seen_installs[entry_name] then
                    seen_installs[entry_name] = true
                    table.insert(pacman_install, entry_name)
                end
            end

            local extra_packages = packages_section.extra or {}
            local declared_backends = (normalized_config and normalized_config.backends) or {}
            for backend_name, backend_package_list in pairs(extra_packages) do
                local backend_specification = declared_backends[backend_name]
                if backend_specification ~= nil and backend_specification.uses_pacman_db then
                    for package_index = 1, #backend_package_list do
                        pacman_module.resolve_declared_entry(
                            backend_package_list[package_index],
                            local_database,
                            local_index,
                            declared_concrete
                        )
                    end
                end
            end

            local required_installed = {}
            if normalized_config.mode == "strict" then
                required_installed = pacman_module.compute_required_installed(local_database, declared_concrete)
            end

            local plan_items = {}
            if not is_offline then
                table.insert(plan_items, {
                    action = "upgrade",
                    target = "system",
                    detail = "pacman -Syuw -> -Su",
                })
            end
            for install_index = 1, #pacman_install do
                table.insert(plan_items, {
                    action = "install",
                    target = pacman_install[install_index],
                    detail = is_offline and "offline cache (-U)" or "pacman",
                })
            end

            local desired_managed = sorted_unique_list(declared_pacman_packages)
            local previous_managed = sorted_unique_list(state_slice and state_slice.managed)
            local needs_state_sync = #plan_items == 0 and not string_arrays_equal(desired_managed, previous_managed)

            return {
                items = plan_items,
                has_changes = #plan_items > 0,
                state_sync = needs_state_sync,
                metadata = {
                    skipped = false,
                    offline = is_offline,
                    pacman_install = pacman_install,
                    declared_concrete = declared_concrete,
                    required_installed = required_installed,
                    desired_managed = desired_managed,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            if apply_context.flags and apply_context.flags.no_packages then
                return apply_context.state_slice, nil, { mutated = false }
            end

            local dependencies = resolve_dependencies(apply_context.options)
            local plan_metadata = provider_plan.metadata or {}
            local pacman_install = plan_metadata.pacman_install or {}
            local desired_managed = plan_metadata.desired_managed
                or sorted_unique_list(
                    apply_context.config
                        and apply_context.config.packages
                        and apply_context.config.packages.pacman
                        or {}
                )

            if apply_context.flags and apply_context.flags.offline then
                if #pacman_install == 0 then
                    return { managed = desired_managed }, nil, { mutated = false }
                end
                dependencies.writer(
                    "==> Offline mode: resolving packages from " .. dependencies.cache_dir .. "...\n"
                )
                local archive_paths, resolve_error = pacman_module.resolve_cached_packages(
                    dependencies.cache_dir,
                    pacman_install,
                    dependencies
                )
                if archive_paths == nil then
                    return nil, resolve_error
                end
                local upgrade_ok, upgrade_error = run_pacman_offline_upgrade(
                    archive_paths,
                    "failed to run `pacman -U` for offline reinstall",
                    "offline `pacman -U`",
                    dependencies
                )
                if not upgrade_ok then
                    return nil, upgrade_error
                end
                return { managed = desired_managed }, nil, { mutated = true }
            end

            local before_snapshot = pacman_module.snapshot_installed_versions(dependencies)
            local upgrade_stages = {
                { flag = "-Syuw", message = "failed to run `pacman -Syuw` preflight upgrade download" },
                { flag = "-Su", message = "failed to run `pacman -Su`" },
            }

            for stage_index = 1, #upgrade_stages do
                local stage = upgrade_stages[stage_index]
                local command_arguments = build_pacman_upgrade_arguments(stage.flag, pacman_install)
                local exec_result, spawn_error = dependencies.exec_fn(command_arguments, { capture = false })
                local failure_description = nil
                if exec_result == nil then
                    failure_description = stage.message .. ": " .. tostring(spawn_error)
                elseif exec_result.code ~= 0 then
                    failure_description =
                        "`pacman " .. stage.flag .. "` failed with status " .. tostring(exec_result.code)
                end

                if failure_description ~= nil then
                    dependencies.stderr_writer("==> Warning: " .. failure_description .. "\n")
                    if apply_context.flags and apply_context.flags.skip then
                        return nil, failure_description .. " (aborting under --skip)"
                    end
                    local fallback_action, prompt_error = prompt_upgrade_fallback(
                        #pacman_install > 0,
                        failure_description,
                        dependencies
                    )
                    if fallback_action == nil then
                        return nil, prompt_error
                    end
                    if fallback_action == "cache" then
                        local archive_paths, resolve_error = pacman_module.resolve_cached_packages(
                            dependencies.cache_dir,
                            pacman_install,
                            dependencies
                        )
                        if archive_paths == nil then
                            return nil, resolve_error
                        end
                        local fallback_ok, fallback_error = run_pacman_offline_upgrade(
                            archive_paths,
                            "failed to run `pacman -U` cache fallback",
                            "pacman cache fallback (`pacman -U`)",
                            dependencies
                        )
                        if not fallback_ok then
                            return nil, fallback_error
                        end
                        return { managed = desired_managed }, nil, { mutated = true }
                    elseif fallback_action == "skip" then
                        dependencies.writer("==> Skipping pacman upgrade/installs and continuing apply.\n")
                        return apply_context.state_slice, nil, { mutated = false }
                    else
                        return nil, "aborted after pacman -Syu failure"
                    end
                end
            end

            local after_snapshot = pacman_module.snapshot_installed_versions(dependencies)
            local did_mutate = #pacman_install > 0
                or before_snapshot == nil
                or after_snapshot == nil
                or before_snapshot ~= after_snapshot
            return { managed = desired_managed }, nil, { mutated = did_mutate }
        end,
    }
end


function pacman_module.pacman_remove_provider()
    return {
        name = PACMAN_REMOVE_PROVIDER_NAME,
        title = PACMAN_REMOVE_PROVIDER_TITLE,
        state_key = PACMAN_STATE_KEY,
        requires_root = true,
        after = copy_string_array(PACMAN_REMOVE_AFTER),
        before = copy_string_array(PACMAN_REMOVE_BEFORE),
        probe = function(normalized_config, _state_slice, plan_context)
            if normalized_config.mode ~= "strict" or (plan_context.flags and plan_context.flags.no_packages) then
                return {
                    skipped = true,
                    local_db = {},
                }
            end
            local pacman_probed = plan_context.probed_by_name and plan_context.probed_by_name.pacman
            if pacman_probed ~= nil and not pacman_probed.skipped and pacman_probed.local_db ~= nil then
                return {
                    skipped = false,
                    local_db = pacman_probed.local_db,
                }
            end
            local dependencies = resolve_dependencies(plan_context.options)
            local local_database, probe_error = pacman_module.probe_local_db(dependencies)
            if local_database == nil then
                return nil, probe_error
            end
            return {
                skipped = false,
                local_db = local_database,
            }
        end,
        plan = function(normalized_config, probed_state, _state_slice, plan_context)
            if normalized_config.mode ~= "strict" or (plan_context.flags and plan_context.flags.no_packages) then
                return {
                    items = {},
                    warnings = {},
                    has_changes = false,
                }
            end

            local dependencies = resolve_dependencies(plan_context.options)
            local local_database = (probed_state and probed_state.local_db) or {}
            local local_index = pacman_module.build_db_index(local_database)

            local pacman_plan = plan_context.plans_by_name and plan_context.plans_by_name.pacman
            local pacman_metadata = (pacman_plan and pacman_plan.metadata) or {}
            local pacman_install = pacman_metadata.pacman_install or {}

            local declared_concrete = pacman_metadata.declared_concrete
            if declared_concrete == nil then
                declared_concrete = pacman_module.seed_declared_concrete(normalized_config, local_database)
                local packages_section = (normalized_config and normalized_config.packages) or {}
                local pacman_packages = packages_section.pacman or {}
                for package_index = 1, #pacman_packages do
                    pacman_module.resolve_declared_entry(
                        pacman_packages[package_index],
                        local_database,
                        local_index,
                        declared_concrete
                    )
                end
                local extra_packages = packages_section.extra or {}
                local declared_backends = (normalized_config and normalized_config.backends) or {}
                for backend_name, backend_package_list in pairs(extra_packages) do
                    local backend_specification = declared_backends[backend_name]
                    if backend_specification ~= nil and backend_specification.uses_pacman_db then
                        for package_index = 1, #backend_package_list do
                            pacman_module.resolve_declared_entry(
                                backend_package_list[package_index],
                                local_database,
                                local_index,
                                declared_concrete
                            )
                        end
                    end
                end
            end

            local required_installed = pacman_metadata.required_installed
            if required_installed == nil or next(required_installed) == nil then
                required_installed = pacman_module.compute_required_installed(local_database, declared_concrete)
            end

            local backends_remove_plan = plan_context.plans_by_name and plan_context.plans_by_name.backends_remove
            local extra_removed_pacman_db_set = (
                backends_remove_plan
                and backends_remove_plan.metadata
                and backends_remove_plan.metadata.removed_pacman_db_set
            ) or {}

            local mark_explicit = {}
            local declared_names = sorted_keys_from_set(declared_concrete)
            for name_index = 1, #declared_names do
                local declared_package = declared_names[name_index]
                local package_info = local_database[declared_package]
                if package_info ~= nil and not package_info.explicit then
                    table.insert(mark_explicit, declared_package)
                end
            end

            local mark_asdeps_set = {}
            local pacman_remove_set = {}
            for package_name, package_info in pairs(local_database) do
                if package_info.explicit and not declared_concrete[package_name] then
                    if required_installed[package_name] then
                        mark_asdeps_set[package_name] = true
                    elseif not extra_removed_pacman_db_set[package_name] then
                        pacman_remove_set[package_name] = true
                    end
                end
            end

            local all_removed_set = {}
            for package_name, is_removed in pairs(pacman_remove_set) do
                if is_removed then
                    all_removed_set[package_name] = true
                end
            end
            for package_name, is_removed in pairs(extra_removed_pacman_db_set) do
                if is_removed then
                    all_removed_set[package_name] = true
                end
            end

            while true do
                local newly_added_orphans = {}
                for package_name, package_info in pairs(local_database) do
                    if not required_installed[package_name] and not all_removed_set[package_name] then
                        local dependencies_list = package_info.depends or {}
                        local dependency_broken = false
                        for dependency_index = 1, #dependencies_list do
                            local raw_dependency = dependencies_list[dependency_index]
                            local dependency_base = pacman_module.strip_version_constraint(raw_dependency)
                            local found_any_satisfier = false
                            local any_remaining_satisfier = false

                            if local_database[dependency_base] ~= nil then
                                found_any_satisfier = true
                                if not all_removed_set[dependency_base] then
                                    any_remaining_satisfier = true
                                end
                            end

                            local candidate_providers = pacman_module.providers_for(local_index, raw_dependency)
                            if candidate_providers ~= nil then
                                for provider_index = 1, #candidate_providers do
                                    local provider_name = candidate_providers[provider_index]
                                    found_any_satisfier = true
                                    if not all_removed_set[provider_name] then
                                        any_remaining_satisfier = true
                                    end
                                end
                            end

                            if found_any_satisfier and not any_remaining_satisfier then
                                dependency_broken = true
                                break
                            end
                        end

                        if dependency_broken then
                            table.insert(newly_added_orphans, package_name)
                        end
                    end
                end

                if #newly_added_orphans == 0 then
                    break
                end
                for orphan_index = 1, #newly_added_orphans do
                    local orphan_name = newly_added_orphans[orphan_index]
                    pacman_remove_set[orphan_name] = true
                    all_removed_set[orphan_name] = true
                end
            end

            local mark_asdeps = sorted_keys_from_set(mark_asdeps_set)
            local pacman_remove = sorted_keys_from_set(pacman_remove_set)
            local plan_warnings = {}

            if #pacman_remove > 0 then
                local installed_kernels, kernel_error = pacman_module.detect_installed_kernels(dependencies)
                if installed_kernels == nil then
                    return nil, kernel_error
                end
                local replacement_kernel_planned = false
                for install_index = 1, #pacman_install do
                    if pacman_module.package_looks_like_kernel_in_sync_db(
                        pacman_install[install_index],
                        dependencies
                    ) then
                        replacement_kernel_planned = true
                        break
                    end
                end
                local safe_ok, safety_error = pacman_module.check_strict_removal_safety(
                    installed_kernels,
                    pacman_remove,
                    replacement_kernel_planned
                )
                if not safe_ok then
                    if plan_context.command == "apply" then
                        return nil, safety_error
                    end
                    table.insert(plan_warnings, safety_error)
                end
            end

            local plan_items = {}
            for item_index = 1, #mark_explicit do
                table.insert(plan_items, {
                    action = "update",
                    target = mark_explicit[item_index],
                    detail = "mark explicit (--asexplicit)",
                })
            end
            for item_index = 1, #mark_asdeps do
                table.insert(plan_items, {
                    action = "update",
                    target = mark_asdeps[item_index],
                    detail = "mark as dependency (--asdeps)",
                })
            end
            for item_index = 1, #pacman_remove do
                table.insert(plan_items, {
                    action = "remove",
                    target = pacman_remove[item_index],
                    detail = "strict removal",
                })
            end

            return {
                items = plan_items,
                warnings = plan_warnings,
                has_changes = #plan_items > 0,
                metadata = {
                    mark_explicit = mark_explicit,
                    mark_asdeps = mark_asdeps,
                    pacman_remove = pacman_remove,
                },
            }
        end,
        apply = function(provider_plan, apply_context)
            if apply_context.flags and apply_context.flags.no_packages then
                return true, nil, { mutated = false }
            end

            local dependencies = resolve_dependencies(apply_context.options)
            local plan_metadata = provider_plan.metadata or {}
            local mark_explicit = copy_string_array(plan_metadata.mark_explicit)
            local mark_asdeps_set = {}
            local initial_mark_asdeps = plan_metadata.mark_asdeps or {}
            for item_index = 1, #initial_mark_asdeps do
                mark_asdeps_set[initial_mark_asdeps[item_index]] = true
            end
            local pacman_remove = copy_string_array(plan_metadata.pacman_remove)

            local live_local_db = pacman_module.probe_local_db(dependencies)
            if live_local_db ~= nil then
                local live_required = pacman_module.compute_live_required_installed(
                    apply_context.config or {},
                    live_local_db
                )
                local filtered_explicit = {}
                for item_index = 1, #mark_explicit do
                    local package_name = mark_explicit[item_index]
                    if live_local_db[package_name] ~= nil then
                        table.insert(filtered_explicit, package_name)
                    end
                end
                mark_explicit = filtered_explicit

                for package_name, _ in pairs(mark_asdeps_set) do
                    if live_local_db[package_name] == nil then
                        mark_asdeps_set[package_name] = nil
                    end
                end

                local filtered_remove = {}
                for item_index = 1, #pacman_remove do
                    local package_name = pacman_remove[item_index]
                    local live_info = live_local_db[package_name]
                    if live_info ~= nil then
                        if live_required[package_name] then
                            if live_info.explicit then
                                mark_asdeps_set[package_name] = true
                            end
                        else
                            table.insert(filtered_remove, package_name)
                        end
                    end
                end
                pacman_remove = filtered_remove
            end

            local mark_asdeps = sorted_keys_from_set(mark_asdeps_set)
            local mutated_anything = false

            if #mark_explicit > 0 then
                local arguments = { PACMAN_BINARY_NAME, "-D", "--asexplicit", "--noconfirm", "--" }
                for item_index = 1, #mark_explicit do
                    table.insert(arguments, mark_explicit[item_index])
                end
                local explicit_ok, explicit_error = run_pacman_command(
                    arguments,
                    "failed to run `pacman -D --asexplicit`",
                    "pacman mark-explicit",
                    dependencies
                )
                if not explicit_ok then
                    return nil, explicit_error
                end
                mutated_anything = true
            end

            if #mark_asdeps > 0 then
                local arguments = { PACMAN_BINARY_NAME, "-D", "--asdeps", "--noconfirm", "--" }
                for item_index = 1, #mark_asdeps do
                    table.insert(arguments, mark_asdeps[item_index])
                end
                local asdeps_ok, asdeps_error = run_pacman_command(
                    arguments,
                    "failed to run `pacman -D --asdeps`",
                    "pacman mark-asdeps",
                    dependencies
                )
                if not asdeps_ok then
                    return nil, asdeps_error
                end
                mutated_anything = true
            end

            if #pacman_remove > 0 then
                local live_kernels, kernel_error = pacman_module.detect_installed_kernels(dependencies)
                if live_kernels == nil then
                    return nil, kernel_error
                end
                local safe_ok, safety_error = pacman_module.check_strict_removal_safety(
                    live_kernels,
                    pacman_remove,
                    false
                )
                if not safe_ok then
                    return nil, safety_error
                end
                local arguments = { PACMAN_BINARY_NAME, "-Rns", "--noconfirm", "--" }
                for item_index = 1, #pacman_remove do
                    table.insert(arguments, pacman_remove[item_index])
                end
                local remove_ok, remove_error = run_pacman_command(
                    arguments,
                    "failed to run `pacman -Rns`",
                    "pacman remove",
                    dependencies
                )
                if not remove_ok then
                    return nil, remove_error
                end
                mutated_anything = true
            end

            return true, nil, { mutated = mutated_anything }
        end,
    }
end


function pacman_module.providers()
    return {
        pacman = pacman_module.pacman_provider(),
        pacman_remove = pacman_module.pacman_remove_provider(),
    }
end


return pacman_module
