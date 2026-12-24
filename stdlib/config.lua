local config_module = {}

local VALID_MODES = {
    additive = true,
    strict = true,
}

local VALID_SYMLINK_POLICIES = {
    follow = true,
    preserve = true,
    skip = true,
}

local ALLOWED_DIR_FILES_OPTION_KEYS = {
    mode = true,
    on_change = true,
    validate_cmd = true,
    symlinks = true,
}

local ALLOWED_TOP_LEVEL_KEYS = {
    mode = true,
    users = true,
    packages = true,
    backends = true,
    files = true,
    systemd = true,
    hooks = true,
}

local ALLOWED_USER_KEYS = {
    name = true,
    groups = true,
    shell = true,
    create_home = true,
    files = true,
    systemd = true,
}

local ALLOWED_PACKAGE_KEYS = {
    pacman = true,
    extra = true,
}

local ALLOWED_BACKEND_KEYS = {
    list_cmd = true,
    install_cmd = true,
    remove_cmd = true,
    list = true,
    install = true,
    remove = true,
    as_user = true,
    uses_pacman_db = true,
}

local ALLOWED_FILE_KEYS = {
    source = true,
    content = true,
    symlink = true,
    mode = true,
    validate_cmd = true,
    on_change = true,
}

local ALLOWED_SYSTEMD_KEYS = {
    enable = true,
    enable_boot_only = true,
    disable = true,
    disable_boot_only = true,
    global_user_enable = true,
    global_user_disable = true,
}

local ALLOWED_HOOK_KEYS = {
    post_apply = true,
}

local SYSTEMD_FIELDS = {
    "enable",
    "enable_boot_only",
    "disable",
    "disable_boot_only",
    "global_user_enable",
    "global_user_disable",
}

local MAX_OCTAL_FILE_MODE = tonumber("7777", 8)
local SINGLE_PACKAGE_PLACEHOLDER = "{pkg}"
local BATCH_PACKAGES_PLACEHOLDER = "{pkgs}"
local ARCHDEVEL_MODULE_PREFIX = "archdevel."


local function deep_copy(original_value)
    if type(original_value) ~= "table" then
        return original_value
    end
    local cloned_table = {}
    for entry_key, entry_value in pairs(original_value) do
        cloned_table[entry_key] = deep_copy(entry_value)
    end
    return cloned_table
end


local function is_array(candidate_table)
    if type(candidate_table) ~= "table" then
        return false
    end
    local key_count = 0
    for entry_key, _ in pairs(candidate_table) do
        if type(entry_key) ~= "number" or entry_key < 1 or math.floor(entry_key) ~= entry_key then
            return false
        end
        key_count = key_count + 1
    end
    return key_count == #candidate_table
end


local function sorted_keys(source_table)
    local collected_keys = {}
    for entry_key, _ in pairs(source_table) do
        table.insert(collected_keys, entry_key)
    end
    table.sort(collected_keys, function(left_key, right_key)
        return tostring(left_key) < tostring(right_key)
    end)
    return collected_keys
end


local function format_map_path(parent_label, entry_key)
    local escaped_key = tostring(entry_key):gsub("\\", "\\\\"):gsub('"', '\\"')
    if parent_label == "" then
        return '"' .. escaped_key .. '"'
    end
    return parent_label .. '["' .. escaped_key .. '"]'
end


local function format_field_path(parent_label, field_name)
    if parent_label == "" then
        return tostring(field_name)
    end
    return parent_label .. "." .. tostring(field_name)
end


local function is_absolute_path(path_text)
    return string.sub(path_text, 1, 1) == "/"
end


local function strip_trailing_slashes(path_text)
    if path_text == "/" then
        return "/"
    end
    local stripped_text = path_text:gsub("/+$", "")
    if stripped_text == "" then
        return "/"
    end
    return stripped_text
end


local function parent_directory(path_text)
    local normalized_path = strip_trailing_slashes(path_text)
    if normalized_path == "/" then
        return "/"
    end
    local parent_path = string.match(normalized_path, "^(.*)/[^/]+$")
    if parent_path == nil then
        return "."
    elseif parent_path == "" then
        return "/"
    end
    return parent_path
end


local function join_path(base_directory, child_path)
    if is_absolute_path(child_path) then
        return child_path
    end
    if base_directory == "/" then
        return "/" .. child_path
    end
    local trimmed_base = strip_trailing_slashes(base_directory)
    return trimmed_base .. "/" .. child_path
end


local function add_validation_error(error_list, path_label, message)
    if path_label == nil or path_label == "" then
        table.insert(error_list, message)
    else
        table.insert(error_list, path_label .. ": " .. message)
    end
end


local function check_unknown_keys(candidate_table, allowed_keys, path_label, error_list, extension_map)
    local ordered_keys = sorted_keys(candidate_table)
    for key_index = 1, #ordered_keys do
        local entry_key = ordered_keys[key_index]
        local is_allowed = type(entry_key) == "string" and allowed_keys[entry_key] == true
        local is_extended = extension_map ~= nil and type(entry_key) == "string" and extension_map[entry_key] ~= nil
        if not is_allowed and not is_extended then
            local field_label = type(entry_key) == "string"
                and format_field_path(path_label, entry_key)
                or format_map_path(path_label, entry_key)
            add_validation_error(error_list, field_label, "unknown field")
        end
    end
end


local function validate_string_array(candidate_value, field_label, error_list)
    if candidate_value == nil then
        return {}
    end
    if type(candidate_value) ~= "table" or not is_array(candidate_value) then
        add_validation_error(error_list, field_label, "must be an array of strings")
        return {}
    end
    local validated_items = {}
    for item_index = 1, #candidate_value do
        local item_value = candidate_value[item_index]
        if type(item_value) ~= "string" then
            add_validation_error(
                error_list,
                field_label .. "[" .. tostring(item_index) .. "]",
                "must be a string, got " .. type(item_value)
            )
        else
            table.insert(validated_items, item_value)
        end
    end
    return validated_items
end


local function validate_optional_boolean(candidate_value, field_label, default_value, error_list)
    if candidate_value == nil then
        return default_value
    end
    if type(candidate_value) ~= "boolean" then
        add_validation_error(error_list, field_label, "must be a boolean, got " .. type(candidate_value))
        return default_value
    end
    return candidate_value
end


local function validate_username(username_value, field_label, error_list)
    if type(username_value) ~= "string" then
        add_validation_error(error_list, field_label, "must be a non-empty string")
        return nil
    end
    if username_value:match("^%s*$") then
        add_validation_error(error_list, field_label, "user name must not be empty")
        return nil
    end
    if string.sub(username_value, 1, 1) == "-"
        or username_value:find("%s")
        or username_value:find(":", 1, true)
        or username_value:find("/", 1, true)
    then
        add_validation_error(
            error_list,
            field_label,
            "invalid user name `" .. username_value .. "` (must not start with `-` or contain whitespace, `:`, or `/`)"
        )
        return nil
    end
    return username_value
end


local function validate_package_names(package_list, field_label, error_list)
    local validated_packages = validate_string_array(package_list, field_label, error_list)
    for item_index = 1, #validated_packages do
        local package_name = validated_packages[item_index]
        local item_label = field_label .. "[" .. tostring(item_index) .. "]"
        if package_name:match("^%s*$") then
            add_validation_error(error_list, item_label, "empty package name")
        elseif string.sub(package_name, 1, 1) == "-" or package_name:find("%s") then
            add_validation_error(
                error_list,
                item_label,
                "invalid package name `" .. package_name .. "` (must not start with `-` or contain whitespace)"
            )
        end
    end
    return validated_packages
end


local function validate_backend_command_template(command_template, field_label, error_list)
    local has_single_placeholder = false
    local has_batch_placeholder = false
    for argument_index = 1, #command_template do
        local argument_text = command_template[argument_index]
        if argument_text:find(SINGLE_PACKAGE_PLACEHOLDER, 1, true) then
            has_single_placeholder = true
        end
        if argument_text:find(BATCH_PACKAGES_PLACEHOLDER, 1, true) then
            if argument_text ~= BATCH_PACKAGES_PLACEHOLDER then
                add_validation_error(
                    error_list,
                    field_label .. "[" .. tostring(argument_index) .. "]",
                    "`{pkgs}` must appear as a standalone argument"
                )
            end
            has_batch_placeholder = true
        end
    end
    if has_single_placeholder and has_batch_placeholder then
        add_validation_error(error_list, field_label, "cannot mix `{pkg}` and `{pkgs}` placeholders")
    end
end


local function validate_octal_mode(mode_value, field_label, error_list)
    if mode_value == nil then
        return nil
    end
    if type(mode_value) == "number" then
        add_validation_error(
            error_list,
            field_label,
            'must be an octal string (e.g. "0644"), not a number'
        )
        return nil
    end
    if type(mode_value) ~= "string" then
        add_validation_error(
            error_list,
            field_label,
            'must be an octal string (e.g. "0644"), got ' .. type(mode_value)
        )
        return nil
    end
    if not mode_value:match("^[0-7]+$") then
        add_validation_error(
            error_list,
            field_label,
            "invalid octal mode `" .. mode_value .. "`"
        )
        return nil
    end
    local parsed_mode = tonumber(mode_value, 8)
    if parsed_mode == nil or parsed_mode > MAX_OCTAL_FILE_MODE then
        add_validation_error(
            error_list,
            field_label,
            "out-of-range octal mode `" .. mode_value .. "` (max 7777)"
        )
        return nil
    end
    return mode_value
end


local function validate_file_entry(file_spec, entry_label, config_directory, error_list)
    if type(file_spec) ~= "table" or (is_array(file_spec) and #file_spec > 0) then
        add_validation_error(error_list, entry_label, "must be a table")
        return nil
    end
    check_unknown_keys(file_spec, ALLOWED_FILE_KEYS, entry_label, error_list, nil)

    local source_kind_count = 0
    if file_spec.source ~= nil then
        source_kind_count = source_kind_count + 1
    end
    if file_spec.content ~= nil then
        source_kind_count = source_kind_count + 1
    end
    if file_spec.symlink ~= nil then
        source_kind_count = source_kind_count + 1
    end
    if source_kind_count ~= 1 then
        add_validation_error(
            error_list,
            entry_label,
            "must specify exactly one of `source`, `content`, or `symlink`"
        )
    end

    local resolved_source_path = nil
    if file_spec.source ~= nil then
        local source_label = format_field_path(entry_label, "source")
        if type(file_spec.source) ~= "string" or file_spec.source == "" then
            add_validation_error(error_list, source_label, "must be a non-empty string")
        else
            local candidate_source_path = join_path(config_directory, file_spec.source)
            local canonical_source_path, realpath_error = core.realpath(candidate_source_path)
            if canonical_source_path == nil then
                add_validation_error(
                    error_list,
                    source_label,
                    "source not found: " .. candidate_source_path .. " (" .. tostring(realpath_error) .. ")"
                )
            else
                local source_metadata, stat_error = core.stat(canonical_source_path)
                if stat_error ~= nil then
                    add_validation_error(
                        error_list,
                        source_label,
                        "failed to stat source " .. canonical_source_path .. ": " .. tostring(stat_error)
                    )
                elseif source_metadata == nil or source_metadata.kind ~= "file" then
                    add_validation_error(
                        error_list,
                        source_label,
                        "source is not a regular file: " .. canonical_source_path
                    )
                else
                    resolved_source_path = canonical_source_path
                end
            end
        end
    end

    local validated_content = nil
    if file_spec.content ~= nil then
        if type(file_spec.content) ~= "string" then
            add_validation_error(error_list, format_field_path(entry_label, "content"), "must be a string")
        else
            validated_content = file_spec.content
        end
    end

    local validated_symlink = nil
    if file_spec.symlink ~= nil then
        if type(file_spec.symlink) ~= "string" or file_spec.symlink == "" then
            add_validation_error(error_list, format_field_path(entry_label, "symlink"), "must be a non-empty string")
        else
            validated_symlink = file_spec.symlink
        end
    end

    local validated_mode = validate_octal_mode(
        file_spec.mode,
        format_field_path(entry_label, "mode"),
        error_list
    )
    local validated_command = validate_string_array(
        file_spec.validate_cmd,
        format_field_path(entry_label, "validate_cmd"),
        error_list
    )
    local validated_on_change = validate_string_array(
        file_spec.on_change,
        format_field_path(entry_label, "on_change"),
        error_list
    )

    if file_spec.symlink ~= nil and #validated_command > 0 then
        add_validation_error(
            error_list,
            format_field_path(entry_label, "validate_cmd"),
            "cannot set `validate_cmd` on a symlink entry"
        )
    end

    return {
        source = resolved_source_path,
        content = validated_content,
        symlink = validated_symlink,
        mode = validated_mode,
        validate_cmd = validated_command,
        on_change = validated_on_change,
    }
end


local function validate_systemd_spec(raw_systemd, section_label, allow_global_user_fields, error_list)
    local normalized_systemd = {
        enable = {},
        enable_boot_only = {},
        disable = {},
        disable_boot_only = {},
        global_user_enable = {},
        global_user_disable = {},
    }
    if raw_systemd == nil then
        return normalized_systemd
    end
    if type(raw_systemd) ~= "table" or (is_array(raw_systemd) and #raw_systemd > 0) then
        add_validation_error(error_list, section_label, "must be a table")
        return normalized_systemd
    end
    check_unknown_keys(raw_systemd, ALLOWED_SYSTEMD_KEYS, section_label, error_list, nil)

    for field_index = 1, #SYSTEMD_FIELDS do
        local field_name = SYSTEMD_FIELDS[field_index]
        normalized_systemd[field_name] = validate_string_array(
            raw_systemd[field_name],
            format_field_path(section_label, field_name),
            error_list
        )
    end

    if not allow_global_user_fields then
        if #normalized_systemd.global_user_enable > 0 then
            add_validation_error(
                error_list,
                format_field_path(section_label, "global_user_enable"),
                "cannot be set on a user entry (declare under top-level `systemd`)"
            )
        end
        if #normalized_systemd.global_user_disable > 0 then
            add_validation_error(
                error_list,
                format_field_path(section_label, "global_user_disable"),
                "cannot be set on a user entry (declare under top-level `systemd`)"
            )
        end
    end

    local enabled_units = {}
    for _, list_name in ipairs({ "enable", "enable_boot_only" }) do
        local unit_list = normalized_systemd[list_name]
        for unit_index = 1, #unit_list do
            enabled_units[unit_list[unit_index]] = true
        end
    end
    for _, list_name in ipairs({ "disable", "disable_boot_only" }) do
        local unit_list = normalized_systemd[list_name]
        for unit_index = 1, #unit_list do
            local unit_name = unit_list[unit_index]
            if enabled_units[unit_name] then
                add_validation_error(
                    error_list,
                    section_label,
                    "contradictory declaration: `" .. unit_name .. "` is in both enable and disable lists"
                )
            end
        end
    end

    local global_enabled_units = {}
    for unit_index = 1, #normalized_systemd.global_user_enable do
        global_enabled_units[normalized_systemd.global_user_enable[unit_index]] = true
    end
    for unit_index = 1, #normalized_systemd.global_user_disable do
        local unit_name = normalized_systemd.global_user_disable[unit_index]
        if global_enabled_units[unit_name] then
            add_validation_error(
                error_list,
                section_label,
                "contradictory declaration: `" .. unit_name .. "` is in both global_user_enable and global_user_disable"
            )
        end
    end

    return normalized_systemd
end


local function copy_dir_file_options(dir_options, include_validate_cmd)
    local entry_table = {}
    if dir_options == nil then
        return entry_table
    end
    if dir_options.mode ~= nil then
        entry_table.mode = dir_options.mode
    end
    if dir_options.on_change ~= nil then
        entry_table.on_change = deep_copy(dir_options.on_change)
    end
    if include_validate_cmd and dir_options.validate_cmd ~= nil then
        entry_table.validate_cmd = deep_copy(dir_options.validate_cmd)
    end
    return entry_table
end


function config_module.make_dir_files(config_directory)
    return function(source_directory, destination_prefix, dir_options)
        if type(source_directory) ~= "string" or source_directory == "" then
            error("archdevel.dir_files expects a non-empty source directory string")
        end
        if type(destination_prefix) ~= "string" then
            error("archdevel.dir_files expects a destination prefix string")
        end
        if dir_options ~= nil then
            if type(dir_options) ~= "table" then
                error("archdevel.dir_files options must be a table, got " .. type(dir_options))
            end
            for option_key, _ in pairs(dir_options) do
                if type(option_key) ~= "string" or not ALLOWED_DIR_FILES_OPTION_KEYS[option_key] then
                    error("archdevel.dir_files received unknown option: " .. tostring(option_key))
                end
            end
        end

        local symlink_policy = (dir_options and dir_options.symlinks) or "follow"
        if not VALID_SYMLINK_POLICIES[symlink_policy] then
            error("archdevel.dir_files invalid symlinks policy: " .. tostring(symlink_policy))
        end

        local candidate_source_directory = join_path(config_directory, source_directory)
        local canonical_source_directory, realpath_error = core.realpath(candidate_source_directory)
        if canonical_source_directory == nil then
            error(
                "archdevel.dir_files: source directory not found: "
                    .. candidate_source_directory
                    .. " (" .. tostring(realpath_error) .. ")"
            )
        end
        local source_metadata, stat_error = core.stat(canonical_source_directory)
        if stat_error ~= nil then
            error(
                "archdevel.dir_files: failed to stat source directory "
                    .. canonical_source_directory
                    .. ": " .. tostring(stat_error)
            )
        end
        if source_metadata == nil or source_metadata.kind ~= "dir" then
            error("archdevel.dir_files: source path is not a directory: " .. canonical_source_directory)
        end

        local walked_entries, walk_error = core.walk(canonical_source_directory)
        if walked_entries == nil then
            error("archdevel.dir_files: failed to walk directory: " .. tostring(walk_error))
        end

        local trimmed_prefix = destination_prefix:gsub("/+$", "")
        local generated_files = {}

        for entry_index = 1, #walked_entries do
            local walked_entry = walked_entries[entry_index]
            local map_key
            if trimmed_prefix == "" or trimmed_prefix == "." then
                map_key = walked_entry.relative
            else
                map_key = trimmed_prefix .. "/" .. walked_entry.relative
            end

            if walked_entry.kind == "file" then
                local file_entry = copy_dir_file_options(dir_options, true)
                file_entry.source = walked_entry.path
                generated_files[map_key] = file_entry
            elseif walked_entry.kind == "symlink" then
                if symlink_policy == "follow" then
                    local resolved_target = core.realpath(walked_entry.path)
                    if resolved_target ~= nil then
                        local target_metadata = core.stat(resolved_target)
                        if target_metadata ~= nil and target_metadata.kind == "file" then
                            local file_entry = copy_dir_file_options(dir_options, true)
                            file_entry.source = resolved_target
                            generated_files[map_key] = file_entry
                        end
                    end
                elseif symlink_policy == "preserve" then
                    local link_metadata = core.stat(walked_entry.path)
                    if link_metadata ~= nil and link_metadata.target ~= nil then
                        local file_entry = copy_dir_file_options(dir_options, false)
                        file_entry.symlink = link_metadata.target
                        generated_files[map_key] = file_entry
                    end
                end
            end
        end

        return generated_files
    end
end


function config_module.dir_files(source_directory, destination_prefix, dir_options)
    local active_config_directory = "."
    if _G.archdevel ~= nil and type(_G.archdevel.config_dir) == "string" then
        active_config_directory = _G.archdevel.config_dir
    end
    return config_module.make_dir_files(active_config_directory)(source_directory, destination_prefix, dir_options)
end


function config_module.validate(raw_config, validation_options)
    local options_table = validation_options or {}
    local config_directory = options_table.config_dir or "."
    local extension_hooks = options_table.extensions or {}
    local top_level_extensions = extension_hooks.top_level
    local backend_extension = extension_hooks.backend
    local error_list = {}

    if type(raw_config) ~= "table" or (is_array(raw_config) and #raw_config > 0) then
        add_validation_error(error_list, "", "config must return a table")
        return nil, error_list
    end

    check_unknown_keys(raw_config, ALLOWED_TOP_LEVEL_KEYS, "", error_list, top_level_extensions)

    local effective_mode = "additive"
    if raw_config.mode ~= nil then
        if type(raw_config.mode) ~= "string" or not VALID_MODES[raw_config.mode] then
            add_validation_error(error_list, "mode", 'must be "additive" or "strict"')
        else
            effective_mode = raw_config.mode
        end
    end
    if options_table.mode ~= nil then
        if type(options_table.mode) ~= "string" or not VALID_MODES[options_table.mode] then
            add_validation_error(error_list, "--mode", 'must be "additive" or "strict"')
        else
            effective_mode = options_table.mode
        end
    end

    local normalized_users = {}
    local seen_usernames = {}
    local declared_user_count = 0
    if raw_config.users ~= nil then
        if type(raw_config.users) ~= "table" or not is_array(raw_config.users) then
            add_validation_error(error_list, "users", "must be an array of user tables")
        else
            declared_user_count = #raw_config.users
            for user_index = 1, #raw_config.users do
                local user_entry = raw_config.users[user_index]
                local user_label = "users[" .. tostring(user_index) .. "]"
                if type(user_entry) ~= "table" or (is_array(user_entry) and #user_entry > 0) then
                    add_validation_error(error_list, user_label, "must be a table")
                else
                    check_unknown_keys(user_entry, ALLOWED_USER_KEYS, user_label, error_list, nil)
                    local validated_name = validate_username(
                        user_entry.name,
                        format_field_path(user_label, "name"),
                        error_list
                    )
                    if validated_name ~= nil then
                        if seen_usernames[validated_name] then
                            add_validation_error(
                                error_list,
                                format_field_path(user_label, "name"),
                                "duplicate user declaration: `" .. validated_name .. "`"
                            )
                        else
                            seen_usernames[validated_name] = true
                        end
                    end

                    local validated_groups = validate_string_array(
                        user_entry.groups,
                        format_field_path(user_label, "groups"),
                        error_list
                    )
                    local validated_shell = nil
                    if user_entry.shell ~= nil then
                        if type(user_entry.shell) ~= "string" then
                            add_validation_error(
                                error_list,
                                format_field_path(user_label, "shell"),
                                "must be a string, got " .. type(user_entry.shell)
                            )
                        else
                            validated_shell = user_entry.shell
                        end
                    end
                    local validated_create_home = validate_optional_boolean(
                        user_entry.create_home,
                        format_field_path(user_label, "create_home"),
                        false,
                        error_list
                    )

                    local normalized_user_files = {}
                    if user_entry.files ~= nil then
                        local user_files_label = format_field_path(user_label, "files")
                        if type(user_entry.files) ~= "table" or (is_array(user_entry.files) and #user_entry.files > 0) then
                            add_validation_error(error_list, user_files_label, "must be a table")
                        else
                            local ordered_file_keys = sorted_keys(user_entry.files)
                            for file_index = 1, #ordered_file_keys do
                                local target_path = ordered_file_keys[file_index]
                                local entry_label = format_map_path(user_files_label, target_path)
                                if type(target_path) ~= "string" or target_path == "" then
                                    add_validation_error(error_list, entry_label, "file target path must be a non-empty string")
                                elseif is_absolute_path(target_path) then
                                    add_validation_error(error_list, entry_label, "user file target must be relative to $HOME")
                                else
                                    local validated_file = validate_file_entry(
                                        user_entry.files[target_path],
                                        entry_label,
                                        config_directory,
                                        error_list
                                    )
                                    if validated_file ~= nil then
                                        normalized_user_files[target_path] = validated_file
                                    end
                                end
                            end
                        end
                    end

                    local normalized_user_systemd = validate_systemd_spec(
                        user_entry.systemd,
                        format_field_path(user_label, "systemd"),
                        false,
                        error_list
                    )

                    table.insert(normalized_users, {
                        name = validated_name or "",
                        groups = validated_groups,
                        shell = validated_shell,
                        create_home = validated_create_home,
                        files = normalized_user_files,
                        systemd = normalized_user_systemd,
                    })
                end
            end
        end
    end

    local normalized_backends = {}
    local declared_backend_names = {}
    if raw_config.backends ~= nil then
        if type(raw_config.backends) ~= "table" or (is_array(raw_config.backends) and #raw_config.backends > 0) then
            add_validation_error(error_list, "backends", "must be a table")
        else
            local ordered_backend_names = sorted_keys(raw_config.backends)
            for backend_index = 1, #ordered_backend_names do
                local backend_name = ordered_backend_names[backend_index]
                local backend_label = format_map_path("backends", backend_name)
                if type(backend_name) ~= "string" or backend_name == "" then
                    add_validation_error(error_list, backend_label, "backend name must be a non-empty string")
                else
                    declared_backend_names[backend_name] = true
                    local backend_spec = raw_config.backends[backend_name]
                    if backend_extension ~= nil then
                        local handled_spec = backend_extension(backend_name, backend_spec, function(sub_path, message)
                            add_validation_error(error_list, sub_path or backend_label, message)
                        end)
                        if handled_spec ~= nil then
                            normalized_backends[backend_name] = handled_spec
                        end
                    elseif type(backend_spec) ~= "table" or (is_array(backend_spec) and #backend_spec > 0) then
                        add_validation_error(error_list, backend_label, "must be a table")
                    else
                        check_unknown_keys(backend_spec, ALLOWED_BACKEND_KEYS, backend_label, error_list, nil)

                        local list_cmd_label = format_field_path(backend_label, "list_cmd")
                        local list_fn_label = format_field_path(backend_label, "list")
                        local validated_list_cmd = validate_string_array(
                            backend_spec.list_cmd,
                            list_cmd_label,
                            error_list
                        )
                        local validated_list_fn = nil
                        if backend_spec.list ~= nil then
                            if type(backend_spec.list) ~= "function" then
                                add_validation_error(
                                    error_list,
                                    list_fn_label,
                                    "must be a function, got " .. type(backend_spec.list)
                                )
                            else
                                validated_list_fn = backend_spec.list
                            end
                        end
                        if backend_spec.list_cmd ~= nil and backend_spec.list ~= nil then
                            add_validation_error(
                                error_list,
                                backend_label,
                                "cannot specify both `list_cmd` and `list`"
                            )
                        end

                        local install_cmd_label = format_field_path(backend_label, "install_cmd")
                        local install_fn_label = format_field_path(backend_label, "install")
                        local validated_install_cmd = validate_string_array(
                            backend_spec.install_cmd,
                            install_cmd_label,
                            error_list
                        )
                        if backend_spec.install_cmd ~= nil then
                            if #validated_install_cmd == 0 then
                                add_validation_error(error_list, install_cmd_label, "must be a non-empty array of strings")
                            else
                                validate_backend_command_template(validated_install_cmd, install_cmd_label, error_list)
                            end
                        end
                        local validated_install_fn = nil
                        if backend_spec.install ~= nil then
                            if type(backend_spec.install) ~= "function" then
                                add_validation_error(
                                    error_list,
                                    install_fn_label,
                                    "must be a function, got " .. type(backend_spec.install)
                                )
                            else
                                validated_install_fn = backend_spec.install
                            end
                        end
                        if backend_spec.install_cmd ~= nil and backend_spec.install ~= nil then
                            add_validation_error(
                                error_list,
                                backend_label,
                                "cannot specify both `install_cmd` and `install`"
                            )
                        elseif backend_spec.install_cmd == nil and backend_spec.install == nil then
                            add_validation_error(
                                error_list,
                                install_cmd_label,
                                "must be a non-empty array of strings (or define `install` function)"
                            )
                        end

                        local remove_cmd_label = format_field_path(backend_label, "remove_cmd")
                        local remove_fn_label = format_field_path(backend_label, "remove")
                        local validated_remove_cmd = validate_string_array(
                            backend_spec.remove_cmd,
                            remove_cmd_label,
                            error_list
                        )
                        if #validated_remove_cmd > 0 then
                            validate_backend_command_template(validated_remove_cmd, remove_cmd_label, error_list)
                        end
                        local validated_remove_fn = nil
                        if backend_spec.remove ~= nil then
                            if type(backend_spec.remove) ~= "function" then
                                add_validation_error(
                                    error_list,
                                    remove_fn_label,
                                    "must be a function, got " .. type(backend_spec.remove)
                                )
                            else
                                validated_remove_fn = backend_spec.remove
                            end
                        end
                        if backend_spec.remove_cmd ~= nil and backend_spec.remove ~= nil then
                            add_validation_error(
                                error_list,
                                backend_label,
                                "cannot specify both `remove_cmd` and `remove`"
                            )
                        end

                        local as_user_label = format_field_path(backend_label, "as_user")
                        local validated_as_user = false
                        if backend_spec.as_user == nil then
                            validated_as_user = false
                        elseif type(backend_spec.as_user) == "boolean" then
                            validated_as_user = backend_spec.as_user
                            if validated_as_user and declared_user_count == 0 then
                                add_validation_error(
                                    error_list,
                                    as_user_label,
                                    "requires at least one user declared in `users`"
                                )
                            end
                        elseif type(backend_spec.as_user) == "string" then
                            local valid_username = validate_username(backend_spec.as_user, as_user_label, error_list)
                            if valid_username ~= nil then
                                validated_as_user = valid_username
                            end
                        else
                            add_validation_error(
                                error_list,
                                as_user_label,
                                "must be a boolean or username string, got " .. type(backend_spec.as_user)
                            )
                        end

                        local uses_pacman_db = validate_optional_boolean(
                            backend_spec.uses_pacman_db,
                            format_field_path(backend_label, "uses_pacman_db"),
                            false,
                            error_list
                        )

                        normalized_backends[backend_name] = {
                            list_cmd = validated_list_cmd,
                            install_cmd = validated_install_cmd,
                            remove_cmd = validated_remove_cmd,
                            list = validated_list_fn,
                            install = validated_install_fn,
                            remove = validated_remove_fn,
                            as_user = validated_as_user,
                            uses_pacman_db = uses_pacman_db,
                        }
                    end
                end
            end
        end
    end

    local normalized_packages = {
        pacman = {},
        extra = {},
    }
    if raw_config.packages ~= nil then
        if type(raw_config.packages) ~= "table" or (is_array(raw_config.packages) and #raw_config.packages > 0) then
            add_validation_error(error_list, "packages", "must be a table")
        else
            check_unknown_keys(raw_config.packages, ALLOWED_PACKAGE_KEYS, "packages", error_list, nil)
            normalized_packages.pacman = validate_package_names(
                raw_config.packages.pacman,
                "packages.pacman",
                error_list
            )
            if raw_config.packages.extra ~= nil then
                if type(raw_config.packages.extra) ~= "table"
                    or (is_array(raw_config.packages.extra) and #raw_config.packages.extra > 0)
                then
                    add_validation_error(error_list, "packages.extra", "must be a table")
                else
                    local ordered_extra_backends = sorted_keys(raw_config.packages.extra)
                    for extra_index = 1, #ordered_extra_backends do
                        local backend_name = ordered_extra_backends[extra_index]
                        local extra_label = format_map_path("packages.extra", backend_name)
                        if type(backend_name) ~= "string" or backend_name == "" then
                            add_validation_error(error_list, extra_label, "backend name must be a non-empty string")
                        else
                            normalized_packages.extra[backend_name] = validate_package_names(
                                raw_config.packages.extra[backend_name],
                                extra_label,
                                error_list
                            )
                            if not declared_backend_names[backend_name] then
                                add_validation_error(
                                    error_list,
                                    extra_label,
                                    "references unknown backend `" .. backend_name .. "` (define it under `backends`)"
                                )
                            end
                        end
                    end
                end
            end
        end
    end

    local normalized_files = {}
    if raw_config.files ~= nil then
        if type(raw_config.files) ~= "table" or (is_array(raw_config.files) and #raw_config.files > 0) then
            add_validation_error(error_list, "files", "must be a table")
        else
            local ordered_file_paths = sorted_keys(raw_config.files)
            for file_index = 1, #ordered_file_paths do
                local target_path = ordered_file_paths[file_index]
                local entry_label = format_map_path("files", target_path)
                if type(target_path) ~= "string" or target_path == "" then
                    add_validation_error(error_list, entry_label, "file target path must be a non-empty string")
                elseif not is_absolute_path(target_path) then
                    add_validation_error(error_list, entry_label, "global file target must be an absolute path")
                else
                    local validated_file = validate_file_entry(
                        raw_config.files[target_path],
                        entry_label,
                        config_directory,
                        error_list
                    )
                    if validated_file ~= nil then
                        normalized_files[target_path] = validated_file
                    end
                end
            end
        end
    end

    local normalized_systemd = validate_systemd_spec(raw_config.systemd, "systemd", true, error_list)

    local normalized_hooks = {
        post_apply = {},
    }
    if raw_config.hooks ~= nil then
        if type(raw_config.hooks) ~= "table" or (is_array(raw_config.hooks) and #raw_config.hooks > 0) then
            add_validation_error(error_list, "hooks", "must be a table")
        else
            check_unknown_keys(raw_config.hooks, ALLOWED_HOOK_KEYS, "hooks", error_list, nil)
            normalized_hooks.post_apply = validate_string_array(
                raw_config.hooks.post_apply,
                "hooks.post_apply",
                error_list
            )
        end
    end

    local normalized_config = {
        mode = effective_mode,
        users = normalized_users,
        packages = normalized_packages,
        backends = normalized_backends,
        files = normalized_files,
        systemd = normalized_systemd,
        hooks = normalized_hooks,
    }

    if top_level_extensions ~= nil then
        local ordered_extension_keys = sorted_keys(top_level_extensions)
        for extension_index = 1, #ordered_extension_keys do
            local extension_key = ordered_extension_keys[extension_index]
            local extension_value = raw_config[extension_key]
            if extension_value ~= nil then
                local validator_function = top_level_extensions[extension_key]
                local normalized_extension = validator_function(extension_value, function(sub_path, message)
                    add_validation_error(error_list, sub_path or extension_key, message)
                end, normalized_config)
                if normalized_extension ~= nil then
                    normalized_config[extension_key] = normalized_extension
                end
            end
        end
    end

    if #error_list > 0 then
        return nil, error_list
    end
    return normalized_config, nil
end


function config_module.load(config_path, load_options)
    if type(config_path) ~= "string" or config_path == "" then
        return nil, { "config path must be a non-empty string" }
    end

    local input_metadata, input_stat_error = core.stat(config_path)
    if input_stat_error ~= nil then
        return nil, { "failed to stat config path `" .. config_path .. "`: " .. tostring(input_stat_error) }
    end
    if input_metadata == nil then
        return nil, { "config path not found: " .. config_path }
    end

    local entrypoint_candidate = config_path
    if input_metadata.kind == "dir" then
        entrypoint_candidate = join_path(config_path, "init.lua")
    end

    local canonical_entrypoint, realpath_error = core.realpath(entrypoint_candidate)
    if canonical_entrypoint == nil then
        return nil, { "config entrypoint not found: " .. entrypoint_candidate .. " (" .. tostring(realpath_error) .. ")" }
    end
    local entrypoint_metadata, entrypoint_stat_error = core.stat(canonical_entrypoint)
    if entrypoint_stat_error ~= nil then
        return nil, { "failed to stat config entrypoint `" .. canonical_entrypoint .. "`: " .. tostring(entrypoint_stat_error) }
    end
    if entrypoint_metadata == nil or entrypoint_metadata.kind ~= "file" then
        return nil, { "config entrypoint is not a regular file: " .. canonical_entrypoint }
    end

    local config_directory = parent_directory(canonical_entrypoint)
    local merge_library = require("archdevel.merge")
    local serialize_library = require("archdevel.serialize")

    local previous_package_path = package.path
    local previous_archdevel_global = _G.archdevel
    local loaded_modules_snapshot = {}
    for module_name, _ in pairs(package.loaded) do
        loaded_modules_snapshot[module_name] = true
    end

    local archdevel_facade = {
        merge = merge_library.merge,
        to_ini = serialize_library.to_ini,
        to_toml = serialize_library.to_toml,
        to_json = serialize_library.to_json,
        config_dir = config_directory,
        dir_files = config_module.make_dir_files(config_directory),
    }

    _G.archdevel = archdevel_facade
    package.path = config_directory .. "/?.lua;" .. config_directory .. "/?/init.lua;" .. previous_package_path

    local loaded_chunk, load_error = loadfile(canonical_entrypoint)
    local call_succeeded = false
    local evaluated_result = nil

    if loaded_chunk ~= nil then
        call_succeeded, evaluated_result = xpcall(loaded_chunk, debug and debug.traceback or tostring)
    end

    package.path = previous_package_path
    _G.archdevel = previous_archdevel_global
    local modules_to_evict = {}
    for module_name, _ in pairs(package.loaded) do
        local is_archdevel_module = type(module_name) == "string"
            and string.sub(module_name, 1, #ARCHDEVEL_MODULE_PREFIX) == ARCHDEVEL_MODULE_PREFIX
        if not loaded_modules_snapshot[module_name] and not is_archdevel_module then
            table.insert(modules_to_evict, module_name)
        end
    end
    for module_index = 1, #modules_to_evict do
        package.loaded[modules_to_evict[module_index]] = nil
    end

    if loaded_chunk == nil then
        return nil, { tostring(load_error) }
    end
    if not call_succeeded then
        return nil, { tostring(evaluated_result) }
    end

    local options_table = load_options or {}
    local normalized_config, validation_errors = config_module.validate(evaluated_result, {
        config_dir = config_directory,
        mode = options_table.mode,
        extensions = options_table.extensions,
    })
    if normalized_config == nil then
        return nil, validation_errors
    end

    return normalized_config, nil, {
        entrypoint = canonical_entrypoint,
        config_dir = config_directory,
    }
end


return config_module
