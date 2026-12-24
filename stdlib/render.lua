local render_module = {}

local DEFAULT_PAGER_COMMAND = "less -R -F"

local VALID_COLOR_MODES = {
    auto = true,
    always = true,
    never = true,
}

local ANSI_RESET = "\27[0m"
local ANSI_BOLD = "\27[1m"
local ANSI_DIM = "\27[2m"
local ANSI_RED = "\27[31m"
local ANSI_GREEN = "\27[32m"
local ANSI_YELLOW = "\27[33m"
local ANSI_CYAN = "\27[36m"

local ACTION_STYLES = {
    create = { symbol = "+", color = ANSI_GREEN },
    install = { symbol = "+", color = ANSI_GREEN },
    enable = { symbol = "+", color = ANSI_GREEN },
    update = { symbol = "~", color = ANSI_YELLOW },
    upgrade = { symbol = "~", color = ANSI_YELLOW },
    delete = { symbol = "-", color = ANSI_RED },
    remove = { symbol = "-", color = ANSI_RED },
    disable = { symbol = "-", color = ANSI_RED },
    run = { symbol = "*", color = ANSI_CYAN },
    warn = { symbol = "!", color = ANSI_YELLOW },
    noop = { symbol = " ", color = ANSI_DIM },
}

local DEFAULT_ACTION_STYLE = {
    symbol = "~",
    color = ANSI_CYAN,
}


local function wrap_ansi(text, ansi_code, use_color)
    if not use_color or ansi_code == nil or ansi_code == "" then
        return text
    end
    return ansi_code .. text .. ANSI_RESET
end


local function split_lines(text)
    local lines = {}
    local search_start = 1
    local text_length = #text
    while search_start <= text_length do
        local newline_position = string.find(text, "\n", search_start, true)
        if newline_position == nil then
            table.insert(lines, string.sub(text, search_start, text_length))
            break
        end
        table.insert(lines, string.sub(text, search_start, newline_position - 1))
        search_start = newline_position + 1
    end
    return lines
end


local function split_command_line(command_text)
    local arguments = {}
    local current_chars = {}
    local has_token = false
    local active_quote = nil
    local text_length = #command_text
    local character_index = 1

    while character_index <= text_length do
        local current_char = string.sub(command_text, character_index, character_index)
        if active_quote ~= nil then
            if current_char == active_quote then
                active_quote = nil
            elseif current_char == "\\" and active_quote == '"' and character_index < text_length then
                character_index = character_index + 1
                table.insert(current_chars, string.sub(command_text, character_index, character_index))
            else
                table.insert(current_chars, current_char)
            end
        elseif current_char == "'" or current_char == '"' then
            active_quote = current_char
            has_token = true
        elseif current_char:match("%s") then
            if has_token then
                table.insert(arguments, table.concat(current_chars))
                current_chars = {}
                has_token = false
            end
        elseif current_char == "\\" and character_index < text_length then
            character_index = character_index + 1
            table.insert(current_chars, string.sub(command_text, character_index, character_index))
            has_token = true
        else
            table.insert(current_chars, current_char)
            has_token = true
        end
        character_index = character_index + 1
    end

    if has_token then
        table.insert(arguments, table.concat(current_chars))
    end
    return arguments
end


function render_module.is_stdout_tty()
    local exec_result = core.exec({ "test", "-t", "1" }, { capture = false })
    return exec_result ~= nil and exec_result.code == 0
end


function render_module.is_stdin_tty()
    local exec_result = core.exec({ "test", "-t", "0" }, { capture = false })
    return exec_result ~= nil and exec_result.code == 0
end


function render_module.should_color(color_mode, env_getter, tty_checker)
    local effective_mode = color_mode or "auto"
    if not VALID_COLOR_MODES[effective_mode] then
        return nil, "invalid --color value '" .. tostring(effective_mode) .. "' (expected auto, always, or never)"
    end
    if effective_mode == "always" then
        return true, nil
    end
    if effective_mode == "never" then
        return false, nil
    end

    local read_env = env_getter or os.getenv
    local check_tty = tty_checker or render_module.is_stdout_tty

    local no_color_value = read_env("NO_COLOR")
    if no_color_value ~= nil and no_color_value ~= "" then
        return false, nil
    end
    local terminal_name = read_env("TERM")
    if terminal_name == "dumb" then
        return false, nil
    end
    return check_tty(), nil
end


function render_module.resolve_pager(env_getter)
    local read_env = env_getter or os.getenv
    local pager_command = read_env("ARCHDEVEL_PAGER")
    if pager_command == nil or pager_command == "" then
        pager_command = read_env("PAGER")
    end
    if pager_command == nil or pager_command == "" then
        pager_command = DEFAULT_PAGER_COMMAND
    end
    return split_command_line(pager_command)
end


function render_module.colorize_diff(diff_text, use_color)
    if diff_text == nil or diff_text == "" then
        return ""
    end
    local raw_lines = split_lines(diff_text)
    local formatted_lines = {}
    for line_index = 1, #raw_lines do
        local line_text = raw_lines[line_index]
        local colored_line = line_text
        if use_color then
            if string.sub(line_text, 1, 3) == "---" or string.sub(line_text, 1, 3) == "+++" then
                colored_line = wrap_ansi(line_text, ANSI_BOLD, true)
            elseif string.sub(line_text, 1, 2) == "@@" then
                colored_line = wrap_ansi(line_text, ANSI_CYAN, true)
            elseif string.sub(line_text, 1, 1) == "+" then
                colored_line = wrap_ansi(line_text, ANSI_GREEN, true)
            elseif string.sub(line_text, 1, 1) == "-" then
                colored_line = wrap_ansi(line_text, ANSI_RED, true)
            elseif string.sub(line_text, 1, 1) == "\\" then
                colored_line = wrap_ansi(line_text, ANSI_DIM, true)
            end
        end
        table.insert(formatted_lines, "    " .. colored_line)
    end
    return table.concat(formatted_lines, "\n") .. "\n"
end


function render_module.format_plan(execution_plan, render_options)
    local options_table = render_options or {}
    local use_color = options_table.color == true
    local output_lines = {}

    table.insert(output_lines, wrap_ansi("Plan (mode=" .. tostring(execution_plan.mode or "additive") .. ")", ANSI_BOLD, use_color))

    local provider_plans = execution_plan.providers or {}
    local plan_warnings = execution_plan.warnings or {}
    local plan_hooks = execution_plan.hooks or {}

    local total_change_items = 0
    local changed_provider_count = 0

    for provider_index = 1, #provider_plans do
        local provider_plan = provider_plans[provider_index]
        local provider_items = provider_plan.items or {}
        if provider_plan.has_changes then
            changed_provider_count = changed_provider_count + 1
        end
        if #provider_items > 0 then
            table.insert(output_lines, "")
            table.insert(output_lines, wrap_ansi("== " .. tostring(provider_plan.title or provider_plan.provider) .. " ==", ANSI_BOLD, use_color))

            for item_index = 1, #provider_items do
                local plan_item = provider_items[item_index]
                local action_name = tostring(plan_item.action or "update")
                local action_style = ACTION_STYLES[action_name] or DEFAULT_ACTION_STYLE
                if action_name ~= "noop" and action_name ~= "warn" then
                    total_change_items = total_change_items + 1
                end

                local prefix_label = wrap_ansi(action_style.symbol .. " " .. action_name, action_style.color, use_color)
                local target_label = tostring(plan_item.target or "")
                local item_line = "  " .. prefix_label
                if target_label ~= "" then
                    item_line = item_line .. " " .. target_label
                end
                if plan_item.detail ~= nil and plan_item.detail ~= "" then
                    item_line = item_line .. " " .. wrap_ansi("(" .. tostring(plan_item.detail) .. ")", ANSI_DIM, use_color)
                end
                table.insert(output_lines, item_line)

                if plan_item.diff ~= nil and plan_item.diff ~= "" then
                    local indented_diff = render_module.colorize_diff(plan_item.diff, use_color)
                    local stripped_diff = indented_diff:gsub("\n$", "")
                    table.insert(output_lines, stripped_diff)
                end
            end
        end
    end

    if not execution_plan.has_changes and #plan_warnings == 0 and total_change_items == 0 then
        table.insert(output_lines, "")
        table.insert(output_lines, wrap_ansi("No changes planned.", ANSI_GREEN, use_color))
    end

    if #plan_warnings > 0 then
        table.insert(output_lines, "")
        table.insert(output_lines, wrap_ansi("== Warnings ==", ANSI_YELLOW .. ANSI_BOLD, use_color))
        for warning_index = 1, #plan_warnings do
            table.insert(output_lines, "  " .. wrap_ansi("! ", ANSI_YELLOW, use_color) .. tostring(plan_warnings[warning_index]))
        end
    end

    if #plan_hooks > 0 then
        table.insert(output_lines, "")
        table.insert(output_lines, wrap_ansi("== Planned Hooks ==", ANSI_CYAN .. ANSI_BOLD, use_color))
        for hook_index = 1, #plan_hooks do
            table.insert(output_lines, "  " .. wrap_ansi("* ", ANSI_CYAN, use_color) .. tostring(plan_hooks[hook_index]))
        end
    end

    table.insert(output_lines, "")
    table.insert(
        output_lines,
        wrap_ansi(
            "Summary: "
                .. tostring(changed_provider_count) .. " provider(s) with changes, "
                .. tostring(total_change_items) .. " action(s), "
                .. tostring(#plan_hooks) .. " hook(s), "
                .. tostring(#plan_warnings) .. " warning(s).",
            ANSI_BOLD,
            use_color
        )
    )

    return table.concat(output_lines, "\n") .. "\n"
end


function render_module.display(rendered_text, display_options)
    local options_table = display_options or {}
    local writer_function = options_table.writer or io.write
    local check_tty = options_table.tty_checker or render_module.is_stdout_tty
    local read_env = options_table.env_getter or os.getenv
    local exec_function = options_table.exec_fn or core.exec

    if options_table.no_pager or not check_tty() then
        writer_function(rendered_text)
        return true, nil
    end

    local pager_argv = render_module.resolve_pager(read_env)
    if #pager_argv == 0 then
        writer_function(rendered_text)
        return true, nil
    end

    local pager_result = exec_function(pager_argv, {
        capture = false,
        stdin = rendered_text,
    })
    if pager_result == nil then
        writer_function(rendered_text)
        return true, nil
    end
    return true, nil
end


return render_module
