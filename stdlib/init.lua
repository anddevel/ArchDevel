local init_module = {}

local VALIDATE_FLAG_SCHEMA = {
    mode = "string",
    json = "bool",
}

local DIFF_FLAG_SCHEMA = {
    mode = "string",
    state = "string",
    offline = "bool",
    ["no-packages"] = "bool",
    color = "string",
    ["no-pager"] = "bool",
    json = "bool",
    ["exit-code"] = "bool",
}

local APPLY_FLAG_SCHEMA = {
    mode = "string",
    state = "string",
    skip = "bool",
    offline = "bool",
    ["no-packages"] = "bool",
    ["boot-only"] = "bool",
    color = "string",
    ["no-pager"] = "bool",
}


local function print_usage()
    io.write(
        "archdevel " .. core.version .. "\n"
        .. "\n"
        .. "Usage:\n"
        .. "  archdevel help\n"
        .. "  archdevel version\n"
        .. "  archdevel validate <config> [--mode additive|strict] [--json]\n"
        .. "  archdevel diff <config> [--mode additive|strict] [--state PATH] [--offline] [--no-packages] [--color auto|always|never] [--no-pager] [--json] [--exit-code]\n"
        .. "  archdevel apply <config> [--mode additive|strict] [--state PATH] [--skip] [--offline] [--no-packages] [--boot-only] [--color auto|always|never] [--no-pager]\n"
        .. "  archdevel init <output-dir> [--leaf-only] [--with-systemd] [--force]\n"
        .. "  archdevel btrfs-apply <config> [--snapshot-dir PATH] [--no-switch] [--console MODE] [--mode additive|strict] [--state PATH] [--skip] [--offline] [--no-packages] [--boot-only] [--color auto|always|never] [--no-pager] [-- <apply-args...>]\n"
        .. "  archdevel eval <script.lua> [args...]\n"
        .. "\n"
        .. "Environment:\n"
        .. "  ARCHDEVEL_LIB    Directory prepended to package.path to override embedded stdlib modules.\n"
        .. "  ARCHDEVEL_PAGER  Pager command override for diff and apply plans.\n"
        .. "  PAGER            Fallback pager command (defaults to 'less -R -F').\n"
        .. "  NO_COLOR         Disable ANSI colors when --color=auto.\n"
    )
end


local function sanitize_for_json(candidate_value)
    local value_type = type(candidate_value)
    if value_type == "function" then
        return "<function>"
    elseif value_type ~= "table" then
        return candidate_value
    end
    local sanitized_table = {}
    for entry_key, entry_value in pairs(candidate_value) do
        sanitized_table[entry_key] = sanitize_for_json(entry_value)
    end
    return sanitized_table
end


local function extract_tail_arguments(raw_arguments, start_index)
    local tail_arguments = {}
    for index = start_index, #raw_arguments do
        tail_arguments[index - start_index + 1] = raw_arguments[index]
    end
    return tail_arguments
end


local function build_execution_plan(config_path, mode_override, state_path, command_flags, command_name)
    local config_module = require("archdevel.config")
    local state_module = require("archdevel.state")
    local pipeline_module = require("archdevel.pipeline")

    local normalized_config, validation_errors, load_metadata = config_module.load(config_path, {
        mode = mode_override,
        extensions = pipeline_module.config_extensions(),
    })
    if normalized_config == nil then
        for error_index = 1, #validation_errors do
            io.stderr:write("error: " .. tostring(validation_errors[error_index]) .. "\n")
        end
        return nil
    end

    local state_table, state_error = state_module.load(state_path)
    if state_table == nil then
        io.stderr:write("error: " .. tostring(state_error) .. "\n")
        return nil
    end

    local ordered_providers, resolve_error = pipeline_module.resolve(
        pipeline_module.default_providers(),
        normalized_config.providers
    )
    if ordered_providers == nil then
        io.stderr:write("error: " .. tostring(resolve_error) .. "\n")
        return nil
    end

    local execution_plan, plan_error = pipeline_module.plan(
        ordered_providers,
        normalized_config,
        state_table,
        {
            command = command_name,
            config_dir = load_metadata.config_dir,
            flags = command_flags,
        }
    )
    if execution_plan == nil then
        io.stderr:write("error: " .. tostring(plan_error) .. "\n")
        return nil
    end

    return {
        config = normalized_config,
        metadata = load_metadata,
        state_table = state_table,
        state_path = state_module.resolve_path(state_path),
        ordered_providers = ordered_providers,
        execution_plan = execution_plan,
    }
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
    local pipeline_module = require("archdevel.pipeline")
    local normalized_config, validation_errors, load_metadata = config_module.load(config_path, {
        mode = parsed_arguments.flags.mode,
        extensions = pipeline_module.config_extensions(),
    })
    if normalized_config == nil then
        for error_index = 1, #validation_errors do
            io.stderr:write("error: " .. tostring(validation_errors[error_index]) .. "\n")
        end
        return 1
    end

    if parsed_arguments.flags.json then
        local json_text, serialize_error = core.to_json(sanitize_for_json(normalized_config), true)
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


local function run_diff(subcommand_arguments)
    local args_parser = require("archdevel.args")
    local render_module = require("archdevel.render")
    local parsed_arguments, parse_error = args_parser.parse(subcommand_arguments, DIFF_FLAG_SCHEMA)
    if parsed_arguments == nil then
        io.stderr:write("error: " .. tostring(parse_error) .. "\n")
        return 1
    end
    if #parsed_arguments.positionals ~= 1 or #parsed_arguments.passthrough > 0 then
        io.stderr:write("error: usage: archdevel diff <config> [--mode additive|strict] [--state PATH] [--offline] [--no-packages] [--color auto|always|never] [--no-pager] [--json] [--exit-code]\n")
        return 1
    end

    local use_color, color_error = render_module.should_color(parsed_arguments.flags.color)
    if color_error ~= nil then
        io.stderr:write("error: " .. tostring(color_error) .. "\n")
        return 1
    end

    local plan_bundle = build_execution_plan(
        parsed_arguments.positionals[1],
        parsed_arguments.flags.mode,
        parsed_arguments.flags.state,
        {
            offline = parsed_arguments.flags.offline == true,
            no_packages = parsed_arguments.flags["no-packages"] == true,
            color = parsed_arguments.flags.color,
            no_pager = parsed_arguments.flags["no-pager"],
        },
        "diff"
    )
    if plan_bundle == nil then
        return 1
    end

    if parsed_arguments.flags.json then
        local json_text, serialize_error = core.to_json(plan_bundle.execution_plan, true)
        if json_text == nil then
            io.stderr:write("error: failed to serialize diff plan as JSON: " .. tostring(serialize_error) .. "\n")
            return 1
        end
        io.write(json_text)
    else
        local rendered_plan = render_module.format_plan(plan_bundle.execution_plan, {
            color = use_color,
        })
        render_module.display(rendered_plan, {
            no_pager = parsed_arguments.flags["no-pager"],
        })
    end

    if parsed_arguments.flags["exit-code"] and plan_bundle.execution_plan.has_changes then
        return 2
    end
    return 0
end


local function run_apply(subcommand_arguments)
    local args_parser = require("archdevel.args")
    local render_module = require("archdevel.render")
    local state_module = require("archdevel.state")
    local pipeline_module = require("archdevel.pipeline")
    local parsed_arguments, parse_error = args_parser.parse(subcommand_arguments, APPLY_FLAG_SCHEMA)
    if parsed_arguments == nil then
        io.stderr:write("error: " .. tostring(parse_error) .. "\n")
        return 1
    end
    if #parsed_arguments.positionals ~= 1 or #parsed_arguments.passthrough > 0 then
        io.stderr:write("error: usage: archdevel apply <config> [--mode additive|strict] [--state PATH] [--skip] [--offline] [--no-packages] [--boot-only] [--color auto|always|never] [--no-pager]\n")
        return 1
    end

    local use_color, color_error = render_module.should_color(parsed_arguments.flags.color)
    if color_error ~= nil then
        io.stderr:write("error: " .. tostring(color_error) .. "\n")
        return 1
    end

    local command_flags = {
        skip = parsed_arguments.flags.skip == true,
        offline = parsed_arguments.flags.offline == true,
        no_packages = parsed_arguments.flags["no-packages"] == true,
        boot_only = parsed_arguments.flags["boot-only"] == true,
    }

    local plan_bundle = build_execution_plan(
        parsed_arguments.positionals[1],
        parsed_arguments.flags.mode,
        parsed_arguments.flags.state,
        command_flags,
        "apply"
    )
    if plan_bundle == nil then
        return 1
    end

    local has_live_changes = plan_bundle.execution_plan.has_changes == true
    local has_state_sync = plan_bundle.execution_plan.has_state_sync == true
    if not has_live_changes and not has_state_sync then
        io.write("No changes to apply.\n")
        return 0
    end

    if has_live_changes then
        if plan_bundle.execution_plan.requires_root and not core.is_root() then
            io.stderr:write("error: applying this plan requires root privileges\n")
            return 1
        end

        local rendered_plan = render_module.format_plan(plan_bundle.execution_plan, {
            color = use_color,
        })
        render_module.display(rendered_plan, {
            no_pager = parsed_arguments.flags["no-pager"],
        })

        if not command_flags.skip then
            io.write("Apply these changes? [y/N] ")
            if io.flush ~= nil then
                io.flush()
            end
            local confirmation_line = io.read("*l")
            local normalized_answer = confirmation_line and confirmation_line:match("^%s*(.-)%s*$"):lower() or ""
            if normalized_answer ~= "y" and normalized_answer ~= "yes" then
                io.write("Aborted.\n")
                return 0
            end
        end
    end

    local applied_results = nil
    local apply_error = nil
    local lock_result, lock_error = state_module.with_lock(plan_bundle.state_path, function()
        applied_results, apply_error = pipeline_module.apply(
            plan_bundle.ordered_providers,
            plan_bundle.execution_plan,
            plan_bundle.state_table,
            plan_bundle.state_path,
            {
                config_dir = plan_bundle.metadata.config_dir,
                config = plan_bundle.config,
                flags = command_flags,
            }
        )
        return true
    end)

    if lock_result == nil then
        io.stderr:write("error: " .. tostring(lock_error) .. "\n")
        return 1
    end
    if applied_results == nil then
        io.stderr:write("error: " .. tostring(apply_error) .. "\n")
        return 1
    end

    if not has_live_changes and has_state_sync then
        io.write("No live changes; synced state for " .. tostring(#applied_results) .. " provider(s).\n")
        return 0
    end

    local live_applied_count = 0
    for result_index = 1, #applied_results do
        if not applied_results[result_index].state_only then
            live_applied_count = live_applied_count + 1
        end
    end
    io.write("Applied " .. tostring(live_applied_count) .. " provider(s).\n")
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
        return run_validate(extract_tail_arguments(raw_arguments, 2))
    elseif command == "diff" then
        return run_diff(extract_tail_arguments(raw_arguments, 2))
    elseif command == "apply" then
        return run_apply(extract_tail_arguments(raw_arguments, 2))
    elseif command == "init" then
        return require("archdevel.starter").run(extract_tail_arguments(raw_arguments, 2))
    elseif command == "btrfs-apply" then
        return require("archdevel.btrfs_apply").run(extract_tail_arguments(raw_arguments, 2))
    elseif command == "eval" then
        return run_eval(extract_tail_arguments(raw_arguments, 2))
    end

    io.stderr:write("error: unknown command '" .. tostring(command) .. "' (try 'archdevel help')\n")
    return 1
end


return init_module
