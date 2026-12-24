local init_module = {}

local VALIDATE_FLAG_SCHEMA = {
    mode = "string",
    json = "bool",
}


local function print_usage()
    io.write(
        "archdevel " .. core.version .. "\n"
        .. "\n"
        .. "Usage:\n"
        .. "  archdevel help\n"
        .. "  archdevel version\n"
        .. "  archdevel validate <config> [--mode additive|strict] [--json]\n"
        .. "  archdevel eval <script.lua> [args...]\n"
        .. "\n"
        .. "Environment:\n"
        .. "  ARCHDEVEL_LIB  Directory prepended to package.path to override embedded stdlib modules.\n"
    )
end


local function parent_directory(file_path)
    local stripped = string.match(file_path, "^(.*)/[^/]+$")
    if stripped == nil then
        return "."
    elseif stripped == "" then
        return "/"
    end
    return stripped
end


local function count_table_entries(source_table)
    local entry_count = 0
    for _, _ in pairs(source_table) do
        entry_count = entry_count + 1
    end
    return entry_count
end


local function count_systemd_units(systemd_spec)
    return #systemd_spec.enable
        + #systemd_spec.enable_boot_only
        + #systemd_spec.disable
        + #systemd_spec.disable_boot_only
        + #systemd_spec.global_user_enable
        + #systemd_spec.global_user_disable
end


local function run_validate(subcommand_arguments)
    local args_parser = require("archdevel.args")
    local parsed_arguments, parse_error = args_parser.parse(subcommand_arguments, VALIDATE_FLAG_SCHEMA)
    if parsed_arguments == nil then
        io.stderr:write("error: " .. tostring(parse_error) .. "\n")
        return 1
    end
    if #parsed_arguments.positionals ~= 1 or #parsed_arguments.passthrough > 0 then
        io.stderr:write("error: usage: archdevel validate <config> [--mode additive|strict] [--json]\n")
        return 1
    end

    local config_path = parsed_arguments.positionals[1]
    local config_module = require("archdevel.config")
    local normalized_config, validation_errors, load_metadata = config_module.load(config_path, {
        mode = parsed_arguments.flags.mode,
    })
    if normalized_config == nil then
        for error_index = 1, #validation_errors do
            io.stderr:write("error: " .. tostring(validation_errors[error_index]) .. "\n")
        end
        return 1
    end

    if parsed_arguments.flags.json then
        local json_text, serialize_error = core.to_json(normalized_config, true)
        if json_text == nil then
            io.stderr:write("error: failed to serialize config as JSON: " .. tostring(serialize_error) .. "\n")
            return 1
        end
        io.write(json_text)
        return 0
    end

    local extra_package_count = 0
    for _, package_list in pairs(normalized_config.packages.extra) do
        extra_package_count = extra_package_count + #package_list
    end

    local file_count = count_table_entries(normalized_config.files)
    local systemd_unit_count = count_systemd_units(normalized_config.systemd)
    for user_index = 1, #normalized_config.users do
        local user_entry = normalized_config.users[user_index]
        file_count = file_count + count_table_entries(user_entry.files)
        systemd_unit_count = systemd_unit_count + count_systemd_units(user_entry.systemd)
    end

    local hook_count = #normalized_config.hooks.post_apply
    io.write(
        "valid: " .. load_metadata.entrypoint
        .. " (mode=" .. normalized_config.mode
        .. ", users=" .. tostring(#normalized_config.users)
        .. ", pacman=" .. tostring(#normalized_config.packages.pacman)
        .. ", extra=" .. tostring(extra_package_count)
        .. ", files=" .. tostring(file_count)
        .. ", systemd=" .. tostring(systemd_unit_count)
        .. ", hooks=" .. tostring(hook_count)
        .. ")\n"
    )
    return 0
end


local function run_eval(script_arguments)
    local script_path = script_arguments[1]
    if script_path == nil or script_path == "" then
        io.stderr:write("error: eval requires a Lua script path (try 'archdevel help')\n")
        return 1
    end

    local metadata, stat_error = core.stat(script_path)
    if stat_error ~= nil then
        io.stderr:write("error: failed to stat '" .. script_path .. "': " .. stat_error .. "\n")
        return 1
    end
    if metadata == nil then
        io.stderr:write("error: script not found: " .. script_path .. "\n")
        return 1
    end

    local script_directory = parent_directory(script_path)
    package.path = script_directory .. "/?.lua;" .. script_directory .. "/?/init.lua;" .. package.path

    local loaded_chunk, load_error = loadfile(script_path)
    if loaded_chunk == nil then
        io.stderr:write("error: " .. tostring(load_error) .. "\n")
        return 1
    end

    local remaining_arguments = {}
    for index = 2, #script_arguments do
        remaining_arguments[index - 1] = script_arguments[index]
    end

    local call_succeeded, call_result = xpcall(function()
        return loaded_chunk(table.unpack(remaining_arguments))
    end, debug and debug.traceback or tostring)

    if not call_succeeded then
        io.stderr:write("error: " .. tostring(call_result) .. "\n")
        return 1
    end

    if type(call_result) == "number" then
        return math.tointeger(call_result) or 1
    elseif call_result == false then
        return 1
    end
    return 0
end


function init_module.main(raw_arguments)
    local command = raw_arguments[1]

    if command == nil or command == "help" or command == "--help" or command == "-h" then
        print_usage()
        return 0
    elseif command == "version" or command == "--version" or command == "-V" then
        io.write("archdevel " .. core.version .. "\n")
        return 0
    elseif command == "validate" then
        local subcommand_arguments = {}
        for index = 2, #raw_arguments do
            subcommand_arguments[index - 1] = raw_arguments[index]
        end
        return run_validate(subcommand_arguments)
    elseif command == "eval" then
        local script_arguments = {}
        for index = 2, #raw_arguments do
            script_arguments[index - 1] = raw_arguments[index]
        end
        return run_eval(script_arguments)
    end

    io.stderr:write("error: unknown command '" .. tostring(command) .. "' (try 'archdevel help')\n")
    return 1
end


return init_module
