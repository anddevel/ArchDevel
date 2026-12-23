local serialize = {}

local function is_array(candidate_table)
    if type(candidate_table) ~= "table" then
        return false
    end
    local key_count = 0
    for key, _ in pairs(candidate_table) do
        if type(key) ~= "number" or key < 1 or math.floor(key) ~= key then
            return false
        end
        key_count = key_count + 1
    end
    return key_count == #candidate_table
end

local function sorted_keys(source_table)
    local keys = {}
    for key, _ in pairs(source_table) do
        table.insert(keys, tostring(key))
    end
    table.sort(keys)
    return keys
end

local function escape_quoted_string(raw_text)
    local escaped = raw_text
    escaped = escaped:gsub("\\", "\\\\")
    escaped = escaped:gsub('"', '\\"')
    escaped = escaped:gsub("\n", "\\n")
    escaped = escaped:gsub("\r", "\\r")
    escaped = escaped:gsub("\t", "\\t")
    return '"' .. escaped .. '"'
end

local function validate_ini_name(candidate_name, name_kind)
    if candidate_name == "" then
        error("INI " .. name_kind .. " cannot be empty")
    end
    if candidate_name:find("[\n\r%[%]%=]") then
        error("INI " .. name_kind .. " `" .. candidate_name .. "` contains forbidden characters")
    end
end

local function format_ini_scalar(scalar_value, key_name)
    local value_type = type(scalar_value)
    if value_type == "string" then
        if scalar_value:find("[\n\r]") then
            error("INI value for key `" .. key_name .. "` cannot contain newline characters")
        end
        return scalar_value
    elseif value_type == "boolean" or value_type == "number" then
        return tostring(scalar_value)
    else
        error("INI value for key `" .. key_name .. "` must be a scalar")
    end
end

local function write_ini_table(output_lines, section_path, source_table)
    local scalar_lines = {}
    local nested_sections = {}
    for _, key_name in ipairs(sorted_keys(source_table)) do
        validate_ini_name(key_name, "key")
        local entry_value = source_table[key_name]
        if type(entry_value) == "table" then
            if is_array(entry_value) then
                for _, array_item in ipairs(entry_value) do
                    table.insert(scalar_lines, key_name .. " = " .. format_ini_scalar(array_item, key_name))
                end
            else
                table.insert(nested_sections, { key = key_name, value = entry_value })
            end
        else
            table.insert(scalar_lines, key_name .. " = " .. format_ini_scalar(entry_value, key_name))
        end
    end

    if #section_path > 0 and (#scalar_lines > 0 or #nested_sections == 0) then
        if #output_lines > 0 then
            table.insert(output_lines, "")
        end
        table.insert(output_lines, "[" .. table.concat(section_path, ".") .. "]")
    end

    for _, line_text in ipairs(scalar_lines) do
        table.insert(output_lines, line_text)
    end

    for _, nested_entry in ipairs(nested_sections) do
        validate_ini_name(nested_entry.key, "section name")
        local child_path = { table.unpack(section_path) }
        table.insert(child_path, nested_entry.key)
        write_ini_table(output_lines, child_path, nested_entry.value)
    end
end

function serialize.to_ini(root_table)
    if type(root_table) ~= "table" or is_array(root_table) then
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
    if candidate_key ~= "" and candidate_key:match("^[A-Za-z0-9_-]+$") then
        return candidate_key
    end
    return escape_quoted_string(candidate_key)
end

local function is_toml_array_of_tables(candidate_value)
    if not is_array(candidate_value) or #candidate_value == 0 then
        return false
    end
    for _, item in ipairs(candidate_value) do
        if type(item) ~= "table" or is_array(item) then
            return false
        end
    end
    return true
end

local function format_toml_inline_value(inline_value, context_name)
    local value_type = type(inline_value)
    if value_type == "string" then
        return escape_quoted_string(inline_value)
    elseif value_type == "boolean" or value_type == "number" then
        return tostring(inline_value)
    elseif value_type == "table" then
        if is_array(inline_value) then
            local formatted_items = {}
            for _, item in ipairs(inline_value) do
                table.insert(formatted_items, format_toml_inline_value(item, context_name))
            end
            return "[" .. table.concat(formatted_items, ", ") .. "]"
        else
            local formatted_entries = {}
            for _, key_name in ipairs(sorted_keys(inline_value)) do
                local formatted_key = format_toml_key(key_name)
                local formatted_val = format_toml_inline_value(inline_value[key_name], key_name)
                table.insert(formatted_entries, formatted_key .. " = " .. formatted_val)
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

    for _, key_name in ipairs(sorted_keys(source_table)) do
        local formatted_key = format_toml_key(key_name)
        local entry_value = source_table[key_name]
        if type(entry_value) == "table" and not is_array(entry_value) then
            table.insert(child_tables, { key = formatted_key, value = entry_value })
        elseif is_toml_array_of_tables(entry_value) then
            table.insert(array_of_tables_entries, { key = formatted_key, items = entry_value })
        else
            local formatted_val = format_toml_inline_value(entry_value, key_name)
            table.insert(inline_entries, formatted_key .. " = " .. formatted_val)
        end
    end

    for _, line_text in ipairs(inline_entries) do
        table.insert(output_lines, line_text)
    end

    for _, child_entry in ipairs(child_tables) do
        local child_path = { table.unpack(table_path) }
        table.insert(child_path, child_entry.key)
        if #output_lines > 0 and output_lines[#output_lines] ~= "" then
            table.insert(output_lines, "")
        end
        table.insert(output_lines, "[" .. table.concat(child_path, ".") .. "]")
        write_toml_table(output_lines, child_path, child_entry.value)
    end

    for _, array_entry in ipairs(array_of_tables_entries) do
        local array_path = { table.unpack(table_path) }
        table.insert(array_path, array_entry.key)
        local header_name = table.concat(array_path, ".")
        for _, item_table in ipairs(array_entry.items) do
            if #output_lines > 0 and output_lines[#output_lines] ~= "" then
                table.insert(output_lines, "")
            end
            table.insert(output_lines, "[[" .. header_name .. "]]")
            write_toml_table(output_lines, array_path, item_table)
        end
    end
end

function serialize.to_toml(root_table)
    if type(root_table) ~= "table" or is_array(root_table) then
        error("serialize.to_toml expects a table at the top level")
    end
    local output_lines = {}
    write_toml_table(output_lines, {}, root_table)
    if #output_lines == 0 then
        return ""
    end
    return table.concat(output_lines, "\n") .. "\n"
end

return serialize
