local diff_text_module = {}

local DEFAULT_OLD_LABEL = "a/file"
local DEFAULT_NEW_LABEL = "b/file"
local DEFAULT_CONTEXT_LINES = 3
local DEFAULT_DIFF_ENGINE = "lua"
local DEFAULT_MAX_EDIT_DISTANCE = 2000
local NO_NEWLINE_MARKER = "\\ No newline at end of file"


local function split_lines_with_newline_info(input_text)
    if input_text == "" then
        return {
            lines = {},
            trailing_newline = true,
        }
    end

    local lines = {}
    local search_start = 1
    local text_length = #input_text
    local has_trailing_newline = string.sub(input_text, text_length, text_length) == "\n"

    while search_start <= text_length do
        local newline_position = string.find(input_text, "\n", search_start, true)
        if newline_position == nil then
            table.insert(lines, string.sub(input_text, search_start, text_length))
            break
        end
        table.insert(lines, string.sub(input_text, search_start, newline_position - 1))
        search_start = newline_position + 1
    end

    return {
        lines = lines,
        trailing_newline = has_trailing_newline,
    }
end


local function copy_frontier(frontier_table, min_diagonal, max_diagonal)
    local snapshot_table = {}
    for diagonal = min_diagonal, max_diagonal do
        snapshot_table[diagonal] = frontier_table[diagonal]
    end
    return snapshot_table
end


local function compute_middle_operations(old_lines, new_lines, old_start, old_end, new_start, new_end, max_edit_distance)
    local middle_old_count = old_end - old_start + 1
    local middle_new_count = new_end - new_start + 1

    if middle_old_count == 0 and middle_new_count == 0 then
        return {}
    end
    if middle_old_count == 0 then
        local insert_operations = {}
        for new_index = new_start, new_end do
            table.insert(insert_operations, {
                kind = "insert",
                new_index = new_index,
                text = new_lines[new_index],
            })
        end
        return insert_operations
    end
    if middle_new_count == 0 then
        local delete_operations = {}
        for old_index = old_start, old_end do
            table.insert(delete_operations, {
                kind = "delete",
                old_index = old_index,
                text = old_lines[old_index],
            })
        end
        return delete_operations
    end

    local edit_limit = math.min(middle_old_count + middle_new_count, max_edit_distance)
    local frontier = { [1] = 0 }
    local trace_snapshots = {}
    local found_distance = nil

    for edit_distance = 0, edit_limit do
        trace_snapshots[edit_distance] = copy_frontier(frontier, -edit_distance, edit_distance)
        for diagonal = -edit_distance, edit_distance, 2 do
            local choose_down
            if diagonal == -edit_distance then
                choose_down = true
            elseif diagonal == edit_distance then
                choose_down = false
            else
                local down_old_offset = frontier[diagonal + 1] or 0
                local right_old_offset = frontier[diagonal - 1] or 0
                choose_down = down_old_offset > right_old_offset
            end

            local current_old_offset
            if choose_down then
                current_old_offset = frontier[diagonal + 1] or 0
            else
                current_old_offset = (frontier[diagonal - 1] or 0) + 1
            end
            local current_new_offset = current_old_offset - diagonal

            while current_old_offset < middle_old_count
                and current_new_offset < middle_new_count
                and old_lines[old_start + current_old_offset] == new_lines[new_start + current_new_offset]
            do
                current_old_offset = current_old_offset + 1
                current_new_offset = current_new_offset + 1
            end

            frontier[diagonal] = current_old_offset
            if current_old_offset >= middle_old_count and current_new_offset >= middle_new_count then
                found_distance = edit_distance
                break
            end
        end
        if found_distance ~= nil then
            break
        end
    end

    if found_distance == nil then
        local fallback_operations = {}
        for old_index = old_start, old_end do
            table.insert(fallback_operations, {
                kind = "delete",
                old_index = old_index,
                text = old_lines[old_index],
            })
        end
        for new_index = new_start, new_end do
            table.insert(fallback_operations, {
                kind = "insert",
                new_index = new_index,
                text = new_lines[new_index],
            })
        end
        return fallback_operations
    end

    local reversed_operations = {}
    local walk_old_offset = middle_old_count
    local walk_new_offset = middle_new_count

    for edit_distance = found_distance, 0, -1 do
        local diagonal = walk_old_offset - walk_new_offset
        local previous_frontier = trace_snapshots[edit_distance]
        local previous_diagonal
        if edit_distance == 0 then
            previous_diagonal = diagonal
        elseif diagonal == -edit_distance then
            previous_diagonal = diagonal + 1
        elseif diagonal == edit_distance then
            previous_diagonal = diagonal - 1
        else
            local down_old_offset = previous_frontier[diagonal + 1] or 0
            local right_old_offset = previous_frontier[diagonal - 1] or 0
            if down_old_offset > right_old_offset then
                previous_diagonal = diagonal + 1
            else
                previous_diagonal = diagonal - 1
            end
        end

        local previous_old_offset = previous_frontier[previous_diagonal] or 0
        local previous_new_offset = previous_old_offset - previous_diagonal

        while walk_old_offset > previous_old_offset and walk_new_offset > previous_new_offset do
            table.insert(reversed_operations, {
                kind = "equal",
                old_index = old_start + walk_old_offset - 1,
                new_index = new_start + walk_new_offset - 1,
                text = old_lines[old_start + walk_old_offset - 1],
            })
            walk_old_offset = walk_old_offset - 1
            walk_new_offset = walk_new_offset - 1
        end

        if edit_distance > 0 then
            if walk_old_offset == previous_old_offset then
                table.insert(reversed_operations, {
                    kind = "insert",
                    new_index = new_start + walk_new_offset - 1,
                    text = new_lines[new_start + walk_new_offset - 1],
                })
                walk_new_offset = walk_new_offset - 1
            else
                table.insert(reversed_operations, {
                    kind = "delete",
                    old_index = old_start + walk_old_offset - 1,
                    text = old_lines[old_start + walk_old_offset - 1],
                })
                walk_old_offset = walk_old_offset - 1
            end
        end
    end

    local forward_operations = {}
    for reverse_index = #reversed_operations, 1, -1 do
        table.insert(forward_operations, reversed_operations[reverse_index])
    end
    return forward_operations
end


local function build_edit_script(old_info, new_info, max_edit_distance)
    local old_lines = old_info.lines
    local new_lines = new_info.lines
    local old_count = #old_lines
    local new_count = #new_lines
    local hold_back_final_pair = (old_info.trailing_newline ~= new_info.trailing_newline)
        and old_count > 0
        and new_count > 0
        and old_lines[old_count] == new_lines[new_count]

    local effective_old_count = hold_back_final_pair and (old_count - 1) or old_count
    local effective_new_count = hold_back_final_pair and (new_count - 1) or new_count

    local prefix_length = 0
    local max_prefix_length = math.min(effective_old_count, effective_new_count)
    while prefix_length < max_prefix_length
        and old_lines[prefix_length + 1] == new_lines[prefix_length + 1]
    do
        prefix_length = prefix_length + 1
    end

    local suffix_length = 0
    local remaining_old_count = effective_old_count - prefix_length
    local remaining_new_count = effective_new_count - prefix_length
    local max_suffix_length = math.min(remaining_old_count, remaining_new_count)
    while suffix_length < max_suffix_length
        and old_lines[effective_old_count - suffix_length] == new_lines[effective_new_count - suffix_length]
    do
        suffix_length = suffix_length + 1
    end

    local operations = {}
    for prefix_index = 1, prefix_length do
        table.insert(operations, {
            kind = "equal",
            old_index = prefix_index,
            new_index = prefix_index,
            text = old_lines[prefix_index],
        })
    end

    local middle_operations = compute_middle_operations(
        old_lines,
        new_lines,
        prefix_length + 1,
        effective_old_count - suffix_length,
        prefix_length + 1,
        effective_new_count - suffix_length,
        max_edit_distance
    )
    for middle_index = 1, #middle_operations do
        table.insert(operations, middle_operations[middle_index])
    end

    local suffix_old_start = effective_old_count - suffix_length + 1
    local suffix_new_start = effective_new_count - suffix_length + 1
    for suffix_offset = 0, suffix_length - 1 do
        table.insert(operations, {
            kind = "equal",
            old_index = suffix_old_start + suffix_offset,
            new_index = suffix_new_start + suffix_offset,
            text = old_lines[suffix_old_start + suffix_offset],
        })
    end

    if hold_back_final_pair then
        table.insert(operations, {
            kind = "delete",
            old_index = old_count,
            text = old_lines[old_count],
        })
        table.insert(operations, {
            kind = "insert",
            new_index = new_count,
            text = new_lines[new_count],
        })
    end

    return operations
end


local function format_hunk_range(start_line, line_count)
    if line_count == 0 then
        return tostring(start_line - 1) .. ",0"
    end
    if line_count == 1 then
        return tostring(start_line)
    end
    return tostring(start_line) .. "," .. tostring(line_count)
end


local function compute_hunk_ranges(operations, context_lines)
    local total_operations = #operations
    local change_ranges = {}
    local operation_index = 1

    while operation_index <= total_operations do
        if operations[operation_index].kind ~= "equal" then
            local range_start = operation_index
            while operation_index <= total_operations and operations[operation_index].kind ~= "equal" do
                operation_index = operation_index + 1
            end
            local range_end = operation_index - 1
            local context_start = math.max(1, range_start - context_lines)
            local context_end = math.min(total_operations, range_end + context_lines)
            local last_range = change_ranges[#change_ranges]
            if last_range ~= nil and context_start <= last_range.stop_index + 1 then
                last_range.stop_index = context_end
            else
                table.insert(change_ranges, {
                    start_index = context_start,
                    stop_index = context_end,
                })
            end
        else
            operation_index = operation_index + 1
        end
    end

    return change_ranges
end


local function unified_diff_lua(old_text, new_text, old_label, new_label, context_lines, max_edit_distance)
    local old_info = split_lines_with_newline_info(old_text)
    local new_info = split_lines_with_newline_info(new_text)
    local old_count = #old_info.lines
    local new_count = #new_info.lines

    local operations = build_edit_script(old_info, new_info, max_edit_distance)
    local hunk_ranges = compute_hunk_ranges(operations, context_lines)
    if #hunk_ranges == 0 then
        return ""
    end

    local output_lines = {
        "--- " .. old_label,
        "+++ " .. new_label,
    }

    for hunk_index = 1, #hunk_ranges do
        local hunk_range = hunk_ranges[hunk_index]
        local old_start = nil
        local new_start = nil
        local hunk_old_count = 0
        local hunk_new_count = 0
        local prior_old_position = 1
        local prior_new_position = 1

        for scan_index = 1, hunk_range.start_index - 1 do
            local prior_operation = operations[scan_index]
            if prior_operation.kind == "equal" or prior_operation.kind == "delete" then
                prior_old_position = prior_old_position + 1
            end
            if prior_operation.kind == "equal" or prior_operation.kind == "insert" then
                prior_new_position = prior_new_position + 1
            end
        end

        local body_lines = {}
        for operation_index = hunk_range.start_index, hunk_range.stop_index do
            local operation = operations[operation_index]
            if operation.kind == "equal" then
                if old_start == nil then
                    old_start = operation.old_index
                end
                if new_start == nil then
                    new_start = operation.new_index
                end
                hunk_old_count = hunk_old_count + 1
                hunk_new_count = hunk_new_count + 1
                table.insert(body_lines, " " .. operation.text)
                if operation.old_index == old_count and not old_info.trailing_newline then
                    table.insert(body_lines, NO_NEWLINE_MARKER)
                elseif operation.new_index == new_count and not new_info.trailing_newline then
                    table.insert(body_lines, NO_NEWLINE_MARKER)
                end
            elseif operation.kind == "delete" then
                if old_start == nil then
                    old_start = operation.old_index
                end
                hunk_old_count = hunk_old_count + 1
                table.insert(body_lines, "-" .. operation.text)
                if operation.old_index == old_count and not old_info.trailing_newline then
                    table.insert(body_lines, NO_NEWLINE_MARKER)
                end
            elseif operation.kind == "insert" then
                if new_start == nil then
                    new_start = operation.new_index
                end
                hunk_new_count = hunk_new_count + 1
                table.insert(body_lines, "+" .. operation.text)
                if operation.new_index == new_count and not new_info.trailing_newline then
                    table.insert(body_lines, NO_NEWLINE_MARKER)
                end
            end
        end

        if old_start == nil then
            old_start = prior_old_position
        end
        if new_start == nil then
            new_start = prior_new_position
        end

        table.insert(
            output_lines,
            "@@ -"
                .. format_hunk_range(old_start, hunk_old_count)
                .. " +"
                .. format_hunk_range(new_start, hunk_new_count)
                .. " @@"
        )
        for body_index = 1, #body_lines do
            table.insert(output_lines, body_lines[body_index])
        end
    end

    return table.concat(output_lines, "\n") .. "\n"
end


local function unified_diff_external(old_text, new_text, old_label, new_label, context_lines)
    local mktemp_result = core.exec({ "mktemp", "-d", "/tmp/archdevel-diff-XXXXXX" })
    if mktemp_result == nil or mktemp_result.code ~= 0 then
        return nil
    end

    local temp_directory = mktemp_result.stdout:gsub("%s+$", "")
    local old_file_path = temp_directory .. "/old"
    local new_file_path = temp_directory .. "/new"
    local diff_output = nil

    local wrote_old = core.write_atomic(old_file_path, old_text)
    local wrote_new = wrote_old and core.write_atomic(new_file_path, new_text)
    if wrote_old and wrote_new then
        local diff_result = core.exec({
            "diff",
            "-u",
            "-U",
            tostring(context_lines),
            "--label",
            old_label,
            "--label",
            new_label,
            old_file_path,
            new_file_path,
        })
        if diff_result ~= nil then
            if diff_result.code == 0 then
                diff_output = ""
            elseif diff_result.code == 1 then
                diff_output = diff_result.stdout
            end
        end
    end

    core.remove(old_file_path)
    core.remove(new_file_path)
    core.remove(temp_directory)
    return diff_output
end


function diff_text_module.unified(old_text, new_text, diff_options)
    if type(old_text) ~= "string" then
        return nil, "diff_text.unified expects old_text to be a string, got " .. type(old_text)
    end
    if type(new_text) ~= "string" then
        return nil, "diff_text.unified expects new_text to be a string, got " .. type(new_text)
    end

    local options_table = diff_options or {}
    if type(options_table) ~= "table" then
        return nil, "diff_text.unified expects options to be a table, got " .. type(options_table)
    end

    local old_label = options_table.old_label or DEFAULT_OLD_LABEL
    local new_label = options_table.new_label or DEFAULT_NEW_LABEL
    local context_lines = options_table.context
    if context_lines == nil then
        context_lines = DEFAULT_CONTEXT_LINES
    end
    if type(context_lines) ~= "number" or context_lines < 0 or math.floor(context_lines) ~= context_lines then
        return nil, "diff_text.unified expects non-negative integer context"
    end

    local selected_engine = options_table.engine or DEFAULT_DIFF_ENGINE
    if selected_engine ~= "lua" and selected_engine ~= "diff" then
        return nil, "diff_text.unified unsupported engine: " .. tostring(selected_engine)
    end

    local max_edit_distance = options_table.max_edit_distance or DEFAULT_MAX_EDIT_DISTANCE
    if type(max_edit_distance) ~= "number" or max_edit_distance < 0 or math.floor(max_edit_distance) ~= max_edit_distance then
        return nil, "diff_text.unified expects non-negative integer max_edit_distance"
    end

    if old_text == new_text then
        return "", nil
    end

    if string.find(old_text, "\0", 1, true) ~= nil or string.find(new_text, "\0", 1, true) ~= nil then
        return "Binary files " .. old_label .. " and " .. new_label .. " differ\n", nil
    end

    if selected_engine == "diff" then
        local external_result = unified_diff_external(old_text, new_text, old_label, new_label, context_lines)
        if external_result ~= nil then
            return external_result, nil
        end
    end

    return unified_diff_lua(old_text, new_text, old_label, new_label, context_lines, max_edit_distance), nil
end


return diff_text_module
