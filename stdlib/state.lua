local state_module = {}

local DEFAULT_STATE_PATH = "/var/lib/archdevel/state.json"
local STATE_SCHEMA_VERSION = 2
local LOCK_FILE_SUFFIX = ".lock"
local LEGACY_V1_KEYS = {
    "managed_users",
    "managed_files",
    "managed_services",
    "managed_packages",
}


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


local function has_legacy_v1_keys(candidate_table)
    for key_index = 1, #LEGACY_V1_KEYS do
        if candidate_table[LEGACY_V1_KEYS[key_index]] ~= nil then
            return true
        end
    end
    return false
end


local function validate_state_schema(candidate_state, state_label)
    if type(candidate_state) ~= "table" then
        return nil, state_label .. " must be a JSON object"
    end
    if candidate_state.version ~= STATE_SCHEMA_VERSION then
        if candidate_state.version == nil and has_legacy_v1_keys(candidate_state) then
            return nil,
                state_label
                    .. ": unsupported legacy v1 state schema (expected version="
                    .. tostring(STATE_SCHEMA_VERSION)
                    .. " with a `providers` table)"
        end
        return nil,
            state_label
                .. ": unsupported state schema version "
                .. tostring(candidate_state.version)
                .. " (expected "
                .. tostring(STATE_SCHEMA_VERSION)
                .. ")"
    end
    if type(candidate_state.providers) ~= "table" then
        return nil, state_label .. ": `providers` must be a table"
    end
    return true, nil
end


function state_module.default_path()
    return DEFAULT_STATE_PATH
end


function state_module.resolve_path(state_path)
    if state_path == nil or state_path == "" then
        return DEFAULT_STATE_PATH
    end
    return state_path
end


function state_module.lock_path(state_path)
    return state_module.resolve_path(state_path) .. LOCK_FILE_SUFFIX
end


function state_module.empty()
    return {
        version = STATE_SCHEMA_VERSION,
        providers = {},
    }
end


function state_module.load(state_path)
    local resolved_path = state_module.resolve_path(state_path)
    local file_metadata, stat_error = core.stat(resolved_path)
    if stat_error ~= nil then
        return nil, "failed to stat state file '" .. resolved_path .. "': " .. tostring(stat_error)
    end
    if file_metadata == nil then
        return state_module.empty(), nil
    end

    local raw_contents, read_error = core.read(resolved_path)
    if raw_contents == nil then
        return nil, "failed to read state file '" .. resolved_path .. "': " .. tostring(read_error)
    end

    local parsed_state, parse_error = core.from_json(raw_contents)
    if parse_error ~= nil then
        return nil, "failed to parse state file '" .. resolved_path .. "': " .. tostring(parse_error)
    end

    local is_valid, validation_error = validate_state_schema(parsed_state, "state file '" .. resolved_path .. "'")
    if not is_valid then
        return nil, validation_error
    end

    return {
        version = STATE_SCHEMA_VERSION,
        providers = parsed_state.providers,
    }, nil
end


function state_module.save(state_path, state_table)
    local resolved_path = state_module.resolve_path(state_path)
    local is_valid, validation_error = validate_state_schema(state_table, "state table")
    if not is_valid then
        return nil, validation_error
    end

    local serialized_json, serialize_error = core.to_json(state_table, true)
    if serialized_json == nil then
        return nil, "failed to serialize state for '" .. resolved_path .. "': " .. tostring(serialize_error)
    end

    local write_succeeded, write_error = core.write_atomic(resolved_path, serialized_json)
    if not write_succeeded then
        return nil, "failed to write state file '" .. resolved_path .. "': " .. tostring(write_error)
    end
    return true, nil
end


function state_module.get_provider(state_table, state_key)
    if type(state_table) ~= "table" or type(state_table.providers) ~= "table" then
        return {}
    end
    if type(state_key) ~= "string" or state_key == "" then
        error("state.get_provider expects a non-empty string state_key")
    end
    local stored_slice = state_table.providers[state_key]
    if stored_slice == nil then
        return {}
    end
    return deep_copy(stored_slice)
end


function state_module.set_provider(state_table, state_key, provider_state)
    if type(state_table) ~= "table" or type(state_table.providers) ~= "table" then
        error("state.set_provider expects a valid state table")
    end
    if type(state_key) ~= "string" or state_key == "" then
        error("state.set_provider expects a non-empty string state_key")
    end
    if provider_state == nil then
        state_table.providers[state_key] = nil
    else
        state_table.providers[state_key] = deep_copy(provider_state)
    end
end


function state_module.with_lock(state_path, callback_function)
    return core.with_lock(state_module.lock_path(state_path), callback_function)
end


return state_module
