local serialize_module = {}

local BARE_TOML_KEY_PATTERN = "^[A-Za-z0-9_-]+$"
local FORBIDDEN_INI_NAME_PATTERN = "[\n\r%[%]%=]"
local NEWLINE_PATTERN = "[\n\r]"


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


local function is_non_empty_array(candidate_table)
    return is_array(candidate_table) and #candidate_table > 0
end


local function is_finite_number(candidate_number)
    return candidate_number == candidate_number
        and candidate_number ~= math.huge
        and candidate_number ~= -math.huge
end


local function sorted_keys(source_table)
    local collected_keys = {}
    for entry_key, _ in pairs(source_table) do
        table.insert(collected_keys, tostring(entry_key))
    end
    table.sort(collected_keys)
    return collected_keys
end


local function escape_quoted_string(raw_text)
    local escaped_text = raw_text
    escaped_text = escaped_text:gsub("\\", "\\\\")
    escaped_text = escaped_text:gsub('"', '\\"')
    escaped_text = escaped_text:gsub("\n", "\\n")
    escaped_text = escaped_text:gsub("\r", "\\r")
    escaped_text = escaped_text:gsub("\t", "\\t")
    return '"' .. escaped_text .. '"'
end


local function validate_ini_name(candidate_name, name_kind)
    if candidate_name == "" then
        error("INI " .. name_kind .. " cannot be empty")
    end
    if candidate_name:find(FORBIDDEN_INI_NAME_PATTERN) then
        error("INI " .. name_kind .. " `" .. candidate_name .. "` contains forbidden characters")
    end
end


local function format_ini_scalar(scalar_value, key_name)
    local value_type = type(scalar_value)
    if value_type == "string" then
        if scalar_value:find(NEWLINE_PATTERN) then
            error("INI value for key `" .. key_name .. "` cannot contain newline characters")
        end
        return scalar_value
    elseif value_type == "boolean" then
        return tostring(scalar_value)
    elseif value_type == "number" then
        if not is_finite_number(scalar_value) then
            error("INI value for key `" .. key_name .. "` must be a finite number")
        end
        return tostring(scalar_value)
    else
        error("INI value for key `" .. key_name .. "` must be a scalar")
    end
end


local function write_ini_table(output_lines, section_path, source_table)
    local scalar_lines = {}
    local nested_sections = {}
    local ordered_keys = sorted_keys(source_table)

    for key_index = 1, #ordered_keys do
        local key_name = ordered_keys[key_index]
        validate_ini_name(key_name, "key")
        local entry_value = source_table[key_name]
        if type(entry_value) == "table" then
            if is_non_empty_array(entry_value) then
                for item_index = 1, #entry_value do
                    local formatted_item = format_ini_scalar(entry_value[item_index], key_name)
                    table.insert(scalar_lines, key_name .. " = " .. formatted_item)
                end
            else
                table.insert(nested_sections, { key = key_name, value = entry_value })
            end
        else
            local formatted_scalar = format_ini_scalar(entry_value, key_name)
            table.insert(scalar_lines, key_name .. " = " .. formatted_scalar)
        end
    end

    if #section_path > 0 and (#scalar_lines > 0 or #nested_sections == 0) then
        if #output_lines > 0 then
            table.insert(output_lines, "")
        end
        table.insert(output_lines, "[" .. table.concat(section_path, ".") .. "]")
    end

    for line_index = 1, #scalar_lines do
        table.insert(output_lines, scalar_lines[line_index])
    end

    for section_index = 1, #nested_sections do
        local nested_entry = nested_sections[section_index]
        validate_ini_name(nested_entry.key, "section name")
        local child_path = { table.unpack(section_path) }
        table.insert(child_path, nested_entry.key)
        write_ini_table(output_lines, child_path, nested_entry.value)
    end
end


function serialize_module.to_ini(root_table)
    if type(root_table) ~= "table" or is_non_empty_array(root_table) then
        error("serialize.to_ini expects a table at the top level")
    end
    local output_lines = {}
    write_ini_table(output_lines, {}, root_table)
    if #output_lines == 0 then
        return ""
    end
    return table.concat(output_lines, "\n") .. "\n"
end


local function format_toml_key(candidate_key)
    if candidate_key ~= "" and candidate_key:match(BARE_TOML_KEY_PATTERN) then
        return candidate_key
    end
    return escape_quoted_string(candidate_key)
end


local function is_toml_array_of_tables(candidate_value)
    if not is_non_empty_array(candidate_value) then
        return false
    end
    for item_index = 1, #candidate_value do
        local item_value = candidate_value[item_index]
        if type(item_value) ~= "table" or is_non_empty_array(item_value) then
            return false
        end
    end
    return true
end


local function format_toml_inline_value(inline_value, context_name)
    local value_type = type(inline_value)
    if value_type == "string" then
        return escape_quoted_string(inline_value)
    elseif value_type == "boolean" then
        return tostring(inline_value)
    elseif value_type == "number" then
        if not is_finite_number(inline_value) then
            error("TOML value for `" .. context_name .. "` must be a finite number")
        end
        return tostring(inline_value)
    elseif value_type == "table" then
        if is_array(inline_value) then
            local formatted_items = {}
            for item_index = 1, #inline_value do
                table.insert(formatted_items, format_toml_inline_value(inline_value[item_index], context_name))
            end
            return "[" .. table.concat(formatted_items, ", ") .. "]"
        else
            local formatted_entries = {}
            local ordered_keys = sorted_keys(inline_value)
            for key_index = 1, #ordered_keys do
                local key_name = ordered_keys[key_index]
                local formatted_key = format_toml_key(key_name)
                local formatted_value = format_toml_inline_value(inline_value[key_name], key_name)
                table.insert(formatted_entries, formatted_key .. " = " .. formatted_value)
            end
            return "{ " .. table.concat(formatted_entries, ", ") .. " }"
        end
    else
        error("TOML value for `" .. context_name .. "` must be string, boolean, number, or table")
    end
end


local function write_toml_table(output_lines, table_path, source_table)
    local inline_entries = {}
    local child_tables = {}
    local array_of_tables_entries = {}
    local ordered_keys = sorted_keys(source_table)

    for key_index = 1, #ordered_keys do
        local key_name = ordered_keys[key_index]
        local formatted_key = format_toml_key(key_name)
        local entry_value = source_table[key_name]
        if type(entry_value) == "table" and not is_array(entry_value) then
            table.insert(child_tables, { key = formatted_key, value = entry_value })
        elseif is_toml_array_of_tables(entry_value) then
            table.insert(array_of_tables_entries, { key = formatted_key, items = entry_value })
        else
            local formatted_value = format_toml_inline_value(entry_value, key_name)
            table.insert(inline_entries, formatted_key .. " = " .. formatted_value)
        end
    end

    for entry_index = 1, #inline_entries do
        table.insert(output_lines, inline_entries[entry_index])
    end

    for child_index = 1, #child_tables do
        local child_entry = child_tables[child_index]
        local child_path = { table.unpack(table_path) }
        table.insert(child_path, child_entry.key)
        if #output_lines > 0 and output_lines[#output_lines] ~= "" then
            table.insert(output_lines, "")
        end
        table.insert(output_lines, "[" .. table.concat(child_path, ".") .. "]")
        write_toml_table(output_lines, child_path, child_entry.value)
    end

    for array_index = 1, #array_of_tables_entries do
        local array_entry = array_of_tables_entries[array_index]
        local array_path = { table.unpack(table_path) }
        table.insert(array_path, array_entry.key)
        local header_name = table.concat(array_path, ".")
        for item_index = 1, #array_entry.items do
            if #output_lines > 0 and output_lines[#output_lines] ~= "" then
                table.insert(output_lines, "")
            end
            table.insert(output_lines, "[[" .. header_name .. "]]")
            write_toml_table(output_lines, array_path, array_entry.items[item_index])
        end
    end
end


function serialize_module.to_toml(root_table)
    if type(root_table) ~= "table" or is_non_empty_array(root_table) then
        error("serialize.to_toml expects a table at the top level")
    end
    local output_lines = {}
    write_toml_table(output_lines, {}, root_table)
    if #output_lines == 0 then
        return ""
    end
    return table.concat(output_lines, "\n") .. "\n"
end


function serialize_module.to_json(input_value, pretty_output)
    local json_text, serialize_error = core.to_json(input_value, pretty_output == true)
    if json_text == nil then
        error("serialize.to_json failed: " .. tostring(serialize_error))
    end
    return json_text
end


return serialize_module
