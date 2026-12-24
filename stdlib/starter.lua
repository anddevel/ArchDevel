local starter_module = {}

local args_module = require("archdevel.args")

local INIT_FLAG_SCHEMA = {
    ["leaf-only"] = "bool",
    ["with-systemd"] = "bool",
    force = "bool",
}

local AUR_HELPER_CANDIDATES = {
    "paru",
    "yay",
    "pikaur",
    "trizen",
}

local DEFAULT_AUR_HELPER = "paru"

local DISPLAY_MANAGER_UNITS = {
    ["greetd.service"] = true,
    ["sddm.service"] = true,
    ["gdm.service"] = true,
    ["lightdm.service"] = true,
    ["ly.service"] = true,
    ["lxdm.service"] = true,
}

local MIN_HUMAN_UID = 1000
local MAX_HUMAN_UID_EXCLUSIVE = 65534
local PASSWD_FILE_PATH = "/etc/passwd"
local GROUP_FILE_PATH = "/etc/group"
local EXECUTABLE_MODE_MASK = 0x49
local GENERATED_FILE_MODE = "0644"


local function resolve_dependencies(options_table)
    local provider_options = options_table or {}
    return {
        exec_fn = provider_options.exec_fn or core.exec,
        read_fn = provider_options.read_fn or core.read,
        stat_fn = provider_options.stat_fn or core.stat,
        write_atomic_fn = provider_options.write_atomic_fn or core.write_atomic,
        env_getter = provider_options.env_getter or os.getenv,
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


local function collect_sorted_unique_lines(raw_text)
    local seen_entries = {}
    local unique_entries = {}
    if type(raw_text) ~= "string" then
        return unique_entries
    end
    for raw_line in string.gmatch(raw_text .. "\n", "(.-)\n") do
        local trimmed_line = trim_whitespace(raw_line)
        if trimmed_line ~= "" and not seen_entries[trimmed_line] then
            seen_entries[trimmed_line] = true
            table.insert(unique_entries, trimmed_line)
        end
    end
    table.sort(unique_entries)
    return unique_entries
end


local function split_colon_fields(raw_line)
    local field_values = {}
    local search_start = 1
    local line_length = #raw_line
    while true do
        local colon_position = string.find(raw_line, ":", search_start, true)
        if colon_position == nil then
            table.insert(field_values, string.sub(raw_line, search_start, line_length))
            break
        end
        table.insert(field_values, string.sub(raw_line, search_start, colon_position - 1))
        search_start = colon_position + 1
    end
    return field_values
end


local function is_executable_file(candidate_path, dependencies)
    local file_metadata = dependencies.stat_fn(candidate_path, true)
    if file_metadata == nil then
        return false
    end
    if file_metadata.kind ~= "file" then
        return false
    end
    local numeric_mode = file_metadata.mode or 0
    return (numeric_mode & EXECUTABLE_MODE_MASK) ~= 0
end


function starter_module.lua_string_literal(raw_text)
    local escaped_text = tostring(raw_text)
    escaped_text = string.gsub(escaped_text, "\\", "\\\\")
    escaped_text = string.gsub(escaped_text, '"', '\\"')
    escaped_text = string.gsub(escaped_text, "\n", "\\n")
    escaped_text = string.gsub(escaped_text, "\r", "\\r")
    escaped_text = string.gsub(escaped_text, "\t", "\\t")
    return '"' .. escaped_text .. '"'
end


function starter_module.find_executable_in_path(binary_name, options_table)
    if type(binary_name) ~= "string" or binary_name == "" then
        return nil
    end
    local dependencies = resolve_dependencies(options_table)
    if string.find(binary_name, "/", 1, true) ~= nil then
        if is_executable_file(binary_name, dependencies) then
            return binary_name
        end
        return nil
    end

    local path_environment = dependencies.env_getter("PATH") or ""
    if path_environment == "" then
        return nil
    end
    local directory_entries = split_colon_fields(path_environment)
    for directory_index = 1, #directory_entries do
        local search_directory = directory_entries[directory_index]
        if search_directory ~= "" then
            local normalized_directory = strip_trailing_slashes(search_directory)
            local candidate_path
            if normalized_directory == "/" then
                candidate_path = "/" .. binary_name
            else
                candidate_path = normalized_directory .. "/" .. binary_name
            end
            if is_executable_file(candidate_path, dependencies) then
                return candidate_path
            end
        end
    end
    return nil
end


function starter_module.detect_aur_helper(options_table)
    local dependencies = resolve_dependencies(options_table)
    for candidate_index = 1, #AUR_HELPER_CANDIDATES do
        local helper_name = AUR_HELPER_CANDIDATES[candidate_index]
        if starter_module.find_executable_in_path(helper_name, dependencies) ~= nil then
            return helper_name
        end
    end
    return DEFAULT_AUR_HELPER
end


function starter_module.query_pacman_packages(query_flag, options_table)
    local dependencies = resolve_dependencies(options_table)
    local exec_result, spawn_error = dependencies.exec_fn(
        { "pacman", query_flag },
        { capture = true, env = { LC_ALL = "C" } }
    )
    if exec_result == nil then
        return nil, "failed to run pacman " .. query_flag .. ": " .. tostring(spawn_error)
    end
    if exec_result.code ~= 0 then
        local combined_output = trim_whitespace((exec_result.stdout or "") .. "\n" .. (exec_result.stderr or ""))
        if combined_output == "" then
            return {}, nil
        end
        return nil,
            "pacman " .. query_flag .. " failed with status " .. tostring(exec_result.code) .. ": " .. combined_output
    end
    return collect_sorted_unique_lines(exec_result.stdout or ""), nil
end


function starter_module.parse_human_users(passwd_text, group_text)
    local group_name_by_gid = {}
    local supplementary_groups_by_user = {}

    if type(group_text) == "string" then
        for raw_line in string.gmatch(group_text .. "\n", "(.-)\n") do
            local trimmed_line = trim_whitespace(raw_line)
            if trimmed_line ~= "" then
                local group_fields = split_colon_fields(trimmed_line)
                local group_name = group_fields[1]
                local group_id_text = group_fields[3]
                local members_text = group_fields[4] or ""
                if group_name ~= nil and group_name ~= "" and group_id_text ~= nil and group_id_text ~= "" then
                    group_name_by_gid[group_id_text] = group_name
                    for member_token in string.gmatch(members_text, "[^,]+") do
                        local member_name = trim_whitespace(member_token)
                        if member_name ~= "" then
                            local user_group_list = supplementary_groups_by_user[member_name]
                            if user_group_list == nil then
                                user_group_list = {}
                                supplementary_groups_by_user[member_name] = user_group_list
                            end
                            table.insert(user_group_list, group_name)
                        end
                    end
                end
            end
        end
    end

    local human_users = {}
    if type(passwd_text) ~= "string" then
        return human_users
    end

    for raw_line in string.gmatch(passwd_text .. "\n", "(.-)\n") do
        local trimmed_line = trim_whitespace(raw_line)
        if trimmed_line ~= "" then
            local passwd_fields = split_colon_fields(trimmed_line)
            local username = passwd_fields[1] or ""
            local user_id_text = passwd_fields[3] or ""
            local primary_gid_text = passwd_fields[4] or ""
            local login_shell = passwd_fields[7] or ""
            local numeric_user_id = nil
            if string.match(user_id_text, "^%d+$") ~= nil then
                numeric_user_id = math.tointeger(tonumber(user_id_text))
            end

            local is_human_uid = numeric_user_id ~= nil
                and numeric_user_id >= MIN_HUMAN_UID
                and numeric_user_id < MAX_HUMAN_UID_EXCLUSIVE
            local is_blocked_shell = string.match(login_shell, "/nologin$") ~= nil
                or string.match(login_shell, "/false$") ~= nil

            if username ~= "" and is_human_uid and not is_blocked_shell then
                local primary_group_name = group_name_by_gid[primary_gid_text]
                local raw_user_groups = supplementary_groups_by_user[username] or {}
                local seen_groups = {}
                local sorted_groups = {}
                for group_index = 1, #raw_user_groups do
                    local candidate_group = raw_user_groups[group_index]
                    if candidate_group ~= ""
                        and candidate_group ~= primary_group_name
                        and not seen_groups[candidate_group]
                    then
                        seen_groups[candidate_group] = true
                        table.insert(sorted_groups, candidate_group)
                    end
                end
                table.sort(sorted_groups)

                table.insert(human_users, {
                    name = username,
                    shell = login_shell,
                    groups = sorted_groups,
                })
            end
        end
    end

    return human_users
end


function starter_module.query_enabled_systemd_units(options_table)
    local dependencies = resolve_dependencies(options_table)
    local exec_result = dependencies.exec_fn(
        { "systemctl", "list-unit-files", "--type=service", "--state=enabled", "--no-legend", "--no-pager" },
        { capture = true, env = { LC_ALL = "C" } }
    )
    if exec_result == nil or exec_result.code ~= 0 then
        dependencies.stderr_writer("warning: systemctl list-unit-files failed; omitting systemd units\n")
        return {}, {}
    end

    local enabled_set = {}
    local boot_only_set = {}
    for raw_line in string.gmatch((exec_result.stdout or "") .. "\n", "(.-)\n") do
        local unit_name = string.match(raw_line, "^%s*(%S+)")
        if unit_name ~= nil and unit_name ~= "" and string.find(unit_name, "@.", 1, true) == nil then
            if DISPLAY_MANAGER_UNITS[unit_name] then
                boot_only_set[unit_name] = true
            else
                enabled_set[unit_name] = true
            end
        end
    end

    local enabled_services = {}
    for unit_name, _ in pairs(enabled_set) do
        table.insert(enabled_services, unit_name)
    end
    table.sort(enabled_services)

    local boot_only_services = {}
    for unit_name, _ in pairs(boot_only_set) do
        table.insert(boot_only_services, unit_name)
    end
    table.sort(boot_only_services)

    return enabled_services, boot_only_services
end


function starter_module.render_packages_profile(native_packages, foreign_packages, human_users, aur_helper)
    local output_lines = { "return {" }
    local has_foreign_packages = #foreign_packages > 0
    local has_human_users = #human_users > 0

    if has_foreign_packages and has_human_users then
        table.insert(output_lines, "  backends = {")
        table.insert(output_lines, "    aur = {")
        table.insert(
            output_lines,
            "      install_cmd = { "
                .. starter_module.lua_string_literal(aur_helper)
                .. ', "-S", "--needed", "--noconfirm", "--", "{pkgs}" },'
        )
        table.insert(output_lines, "      as_user = true,")
        table.insert(output_lines, "      uses_pacman_db = true,")
        table.insert(output_lines, "    },")
        table.insert(output_lines, "  },")
        table.insert(output_lines, "")
    end

    table.insert(output_lines, "  packages = {")
    table.insert(output_lines, "    pacman = {")
    for package_index = 1, #native_packages do
        table.insert(output_lines, "      " .. starter_module.lua_string_literal(native_packages[package_index]) .. ",")
    end
    table.insert(output_lines, "    },")

    if has_foreign_packages then
        table.insert(output_lines, "")
        if has_human_users then
            table.insert(output_lines, "    extra = {")
            table.insert(output_lines, "      aur = {")
            for package_index = 1, #foreign_packages do
                table.insert(
                    output_lines,
                    "        " .. starter_module.lua_string_literal(foreign_packages[package_index]) .. ","
                )
            end
            table.insert(output_lines, "      },")
            table.insert(output_lines, "    },")
        else
            table.insert(
                output_lines,
                "    -- Foreign/AUR packages detected, but no human user (UID 1000-65533) was found."
            )
            table.insert(
                output_lines,
                "    -- An `as_user = true` AUR backend requires at least one user declared in init.lua."
            )
            table.insert(output_lines, "    -- extra = {")
            table.insert(output_lines, "    --   aur = {")
            for package_index = 1, #foreign_packages do
                table.insert(
                    output_lines,
                    "    --     " .. starter_module.lua_string_literal(foreign_packages[package_index]) .. ","
                )
            end
            table.insert(output_lines, "    --   },")
            table.insert(output_lines, "    -- },")
        end
    end

    table.insert(output_lines, "  },")
    table.insert(output_lines, "}")
    return table.concat(output_lines, "\n") .. "\n"
end


function starter_module.render_init_config(human_users, enabled_services, boot_only_services)
    local output_lines = {
        'local packages = require("profiles.packages")',
        "",
        "return archdevel.merge(packages, {",
        '  -- Start in "additive" mode. Override on the CLI with `--mode strict` once ready.',
        '  mode = "additive",',
        "",
    }

    if #human_users == 0 then
        table.insert(output_lines, "  users = {},")
        table.insert(output_lines, "")
    else
        table.insert(output_lines, "  users = {")
        for user_index = 1, #human_users do
            local user_entry = human_users[user_index]
            local formatted_groups = {}
            for group_index = 1, #user_entry.groups do
                table.insert(formatted_groups, starter_module.lua_string_literal(user_entry.groups[group_index]))
            end
            table.insert(output_lines, "    {")
            table.insert(output_lines, "      name = " .. starter_module.lua_string_literal(user_entry.name) .. ",")
            if #formatted_groups == 0 then
                table.insert(output_lines, "      groups = {},")
            else
                table.insert(output_lines, "      groups = { " .. table.concat(formatted_groups, ", ") .. " },")
            end
            table.insert(output_lines, "      shell = " .. starter_module.lua_string_literal(user_entry.shell) .. ",")
            table.insert(output_lines, "      create_home = true,")
            table.insert(output_lines, '      -- files = archdevel.dir_files("files/home", "."),')
            table.insert(output_lines, "    },")
        end
        table.insert(output_lines, "  },")
        table.insert(output_lines, "")
    end

    table.insert(output_lines, "  -- Add managed /etc files explicitly; init never copies live files automatically.")
    table.insert(output_lines, "  files = {},")
    table.insert(output_lines, "")
    table.insert(output_lines, "  systemd = {")

    if #enabled_services == 0 then
        table.insert(output_lines, "    enable = {},")
    else
        table.insert(output_lines, "    enable = {")
        for service_index = 1, #enabled_services do
            table.insert(
                output_lines,
                "      " .. starter_module.lua_string_literal(enabled_services[service_index]) .. ","
            )
        end
        table.insert(output_lines, "    },")
    end

    if #boot_only_services == 0 then
        table.insert(output_lines, "    enable_boot_only = {},")
    else
        table.insert(output_lines, "    enable_boot_only = {")
        for service_index = 1, #boot_only_services do
            table.insert(
                output_lines,
                "      " .. starter_module.lua_string_literal(boot_only_services[service_index]) .. ","
            )
        end
        table.insert(output_lines, "    },")
    end

    table.insert(output_lines, "  },")
    table.insert(output_lines, "")
    table.insert(output_lines, "  hooks = {")
    table.insert(output_lines, "    post_apply = {},")
    table.insert(output_lines, "  },")
    table.insert(output_lines, "})")
    return table.concat(output_lines, "\n") .. "\n"
end


function starter_module.run(subcommand_arguments, options_table)
    local dependencies = resolve_dependencies(options_table)
    local parsed_arguments, parse_error = args_module.parse(subcommand_arguments, INIT_FLAG_SCHEMA)
    if parsed_arguments == nil then
        dependencies.stderr_writer("error: " .. tostring(parse_error) .. "\n")
        return 1
    end
    if #parsed_arguments.positionals ~= 1 or #parsed_arguments.passthrough > 0 then
        dependencies.stderr_writer("error: usage: archdevel init <output-dir> [--leaf-only] [--with-systemd] [--force]\n")
        return 1
    end

    local raw_output_directory = parsed_arguments.positionals[1]
    if raw_output_directory == "" then
        dependencies.stderr_writer("error: output directory must not be empty\n")
        return 1
    end
    local output_directory = strip_trailing_slashes(raw_output_directory)
    local output_metadata, output_stat_error = dependencies.stat_fn(output_directory)
    if output_stat_error ~= nil then
        dependencies.stderr_writer("error: failed to stat '" .. output_directory .. "': " .. tostring(output_stat_error) .. "\n")
        return 1
    end
    if output_metadata ~= nil and output_metadata.kind ~= "dir" then
        dependencies.stderr_writer("error: output path exists and is not a directory: " .. output_directory .. "\n")
        return 1
    end

    local init_file_path
    local packages_file_path
    if output_directory == "/" then
        init_file_path = "/init.lua"
        packages_file_path = "/profiles/packages.lua"
    else
        init_file_path = output_directory .. "/init.lua"
        packages_file_path = output_directory .. "/profiles/packages.lua"
    end

    local allow_overwrite = parsed_arguments.flags.force == true
    if not allow_overwrite then
        local existing_init, init_stat_error = dependencies.stat_fn(init_file_path)
        if init_stat_error ~= nil then
            dependencies.stderr_writer("error: failed to stat '" .. init_file_path .. "': " .. tostring(init_stat_error) .. "\n")
            return 1
        end
        if existing_init ~= nil then
            dependencies.stderr_writer(
                "error: refusing to overwrite existing file " .. init_file_path .. " (re-run with --force)\n"
            )
            return 1
        end

        local existing_packages, packages_stat_error = dependencies.stat_fn(packages_file_path)
        if packages_stat_error ~= nil then
            dependencies.stderr_writer(
                "error: failed to stat '" .. packages_file_path .. "': " .. tostring(packages_stat_error) .. "\n"
            )
            return 1
        end
        if existing_packages ~= nil then
            dependencies.stderr_writer(
                "error: refusing to overwrite existing file " .. packages_file_path .. " (re-run with --force)\n"
            )
            return 1
        end
    end

    local leaf_only = parsed_arguments.flags["leaf-only"] == true
    local native_query_flag = leaf_only and "-Qqettn" or "-Qqen"
    local foreign_query_flag = leaf_only and "-Qqettm" or "-Qqem"

    local native_packages, native_error = starter_module.query_pacman_packages(native_query_flag, dependencies)
    if native_packages == nil then
        dependencies.stderr_writer("error: " .. tostring(native_error) .. "\n")
        return 1
    end

    local foreign_packages, foreign_error = starter_module.query_pacman_packages(foreign_query_flag, dependencies)
    if foreign_packages == nil then
        dependencies.stderr_writer("error: " .. tostring(foreign_error) .. "\n")
        return 1
    end

    local aur_helper = starter_module.detect_aur_helper(dependencies)

    local passwd_text, passwd_error = dependencies.read_fn(PASSWD_FILE_PATH)
    if passwd_text == nil then
        dependencies.stderr_writer("error: failed to read " .. PASSWD_FILE_PATH .. ": " .. tostring(passwd_error) .. "\n")
        return 1
    end

    local group_text, group_read_error = dependencies.read_fn(GROUP_FILE_PATH)
    if group_text == nil then
        dependencies.stderr_writer("error: failed to read " .. GROUP_FILE_PATH .. ": " .. tostring(group_read_error) .. "\n")
        return 1
    end

    local human_users = starter_module.parse_human_users(passwd_text, group_text)

    local enabled_services = {}
    local boot_only_services = {}
    if parsed_arguments.flags["with-systemd"] == true then
        enabled_services, boot_only_services = starter_module.query_enabled_systemd_units(dependencies)
    end

    local packages_content = starter_module.render_packages_profile(
        native_packages,
        foreign_packages,
        human_users,
        aur_helper
    )
    local init_content = starter_module.render_init_config(
        human_users,
        enabled_services,
        boot_only_services
    )

    local packages_written, packages_write_error = dependencies.write_atomic_fn(
        packages_file_path,
        packages_content,
        { mode = GENERATED_FILE_MODE }
    )
    if not packages_written then
        dependencies.stderr_writer(
            "error: failed to write " .. packages_file_path .. ": " .. tostring(packages_write_error) .. "\n"
        )
        return 1
    end

    local init_written, init_write_error = dependencies.write_atomic_fn(
        init_file_path,
        init_content,
        { mode = GENERATED_FILE_MODE }
    )
    if not init_written then
        dependencies.stderr_writer(
            "error: failed to write " .. init_file_path .. ": " .. tostring(init_write_error) .. "\n"
        )
        return 1
    end

    local total_service_count = #enabled_services + #boot_only_services
    dependencies.stdout_writer(
        "archdevel init complete\n"
            .. "  init file:        " .. init_file_path .. "\n"
            .. "  packages profile: " .. packages_file_path .. "\n"
            .. "  native packages:  " .. tostring(#native_packages) .. "\n"
            .. "  foreign packages: " .. tostring(#foreign_packages) .. "\n"
            .. "  users:            " .. tostring(#human_users) .. "\n"
            .. "  systemd units:    " .. tostring(total_service_count) .. "\n"
            .. "\nNext steps:\n"
            .. "  archdevel validate " .. output_directory .. "\n"
            .. "  archdevel diff " .. output_directory .. "\n"
    )
    return 0
end


return starter_module
