local merge_module = {}

local COMMAND_ARGV_FIELDS = {
    validate_cmd = true,
    list_cmd = true,
    install_cmd = true,
    remove_cmd = true,
}

local BACKEND_MUTUALLY_EXCLUSIVE_PAIRS = {
    list_cmd = "list",
    list = "list_cmd",
    install_cmd = "install",
    install = "install_cmd",
    remove_cmd = "remove",
    remove = "remove_cmd",
}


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


local function is_string_array(candidate_table)
    if not is_array(candidate_table) then
        return false
    end
    for index = 1, #candidate_table do
        if type(candidate_table[index]) ~= "string" then
            return false
        end
    end
    return true
end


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


local function merge_string_arrays(first_array, second_array)
    local seen_items = {}
    local merged_items = {}
    local source_arrays = { first_array, second_array }
    for array_index = 1, #source_arrays do
        local current_array = source_arrays[array_index]
        for item_index = 1, #current_array do
            local item_value = current_array[item_index]
            if not seen_items[item_value] then
                seen_items[item_value] = true
                table.insert(merged_items, item_value)
            end
        end
    end
    return merged_items
end


local function has_file_source_field(candidate_table)
    return candidate_table.source ~= nil
        or candidate_table.content ~= nil
        or candidate_table.symlink ~= nil
end


local merge_tables


local function merge_user_arrays(existing_users, incoming_users)
    local users_by_name = {}
    local ordered_entries = {}
    local user_lists = { existing_users, incoming_users }
    for list_index = 1, #user_lists do
        local current_list = user_lists[list_index]
        for entry_index = 1, #current_list do
            local user_entry = current_list[entry_index]
            if type(user_entry) == "table" and type(user_entry.name) == "string" then
                local username = user_entry.name
                local existing_entry = users_by_name[username]
                if existing_entry == nil then
                    local cloned_entry = deep_copy(user_entry)
                    users_by_name[username] = cloned_entry
                    table.insert(ordered_entries, cloned_entry)
                else
                    merge_tables(existing_entry, user_entry, "user")
                end
            else
                -- Preserve malformed entries so schema validation reports them.
                table.insert(ordered_entries, deep_copy(user_entry))
            end
        end
    end
    return ordered_entries
end


merge_tables = function(destination_table, source_table, parent_key_name)
    for entry_key, entry_value in pairs(source_table) do
        local exclusive_counterpart = BACKEND_MUTUALLY_EXCLUSIVE_PAIRS[entry_key]
        if exclusive_counterpart ~= nil and destination_table[exclusive_counterpart] ~= nil then
            destination_table[exclusive_counterpart] = nil
        end
        local existing_value = destination_table[entry_key]
        if existing_value == nil then
            destination_table[entry_key] = deep_copy(entry_value)
        elseif COMMAND_ARGV_FIELDS[entry_key] then
            destination_table[entry_key] = deep_copy(entry_value)
        elseif entry_key == "users" and is_array(existing_value) and is_array(entry_value) then
            destination_table[entry_key] = merge_user_arrays(existing_value, entry_value)
        elseif type(existing_value) == "table" and type(entry_value) == "table" then
            if is_string_array(existing_value) and is_string_array(entry_value) then
                destination_table[entry_key] = merge_string_arrays(existing_value, entry_value)
            elseif is_array(existing_value) and is_array(entry_value) then
                local concatenated_array = deep_copy(existing_value)
                for item_index = 1, #entry_value do
                    table.insert(concatenated_array, deep_copy(entry_value[item_index]))
                end
                destination_table[entry_key] = concatenated_array
            else
                if (parent_key_name == "files" or has_file_source_field(existing_value))
                    and has_file_source_field(entry_value)
                then
                    existing_value.source = nil
                    existing_value.content = nil
                    existing_value.symlink = nil
                end
                merge_tables(existing_value, entry_value, entry_key)
            end
        else
            destination_table[entry_key] = deep_copy(entry_value)
        end
    end
    return destination_table
end


function merge_module.merge(...)
    local argument_count = select("#", ...)
    local merged_result = {}
    for argument_index = 1, argument_count do
        local argument_value = select(argument_index, ...)
        if type(argument_value) ~= "table" then
            error("archdevel.merge expects table arguments, got " .. type(argument_value))
        end
        merge_tables(merged_result, argument_value, nil)
    end
    return merged_result
end


setmetatable(merge_module, {
    __call = function(_, ...)
        return merge_module.merge(...)
    end,
})

return merge_module
