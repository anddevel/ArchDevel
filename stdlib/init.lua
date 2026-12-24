local init_module = {}

local function print_usage()
    io.write(
        "archdevel " .. core.version .. "\n"
        .. "\n"
        .. "Usage:\n"
        .. "  archdevel help\n"
        .. "  archdevel version\n"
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
    local _args_parser = require("archdevel.args")
    local command = raw_arguments[1]

    if command == nil or command == "help" or command == "--help" or command == "-h" then
        print_usage()
        return 0
    elseif command == "version" or command == "--version" or command == "-V" then
        io.write("archdevel " .. core.version .. "\n")
        return 0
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
