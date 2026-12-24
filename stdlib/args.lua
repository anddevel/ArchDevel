local args_module = {}

local function append_flag_value(parsed_flags, flag_name, flag_kind, flag_value)
    if flag_kind == "list" then
        local existing_list = parsed_flags[flag_name]
        if existing_list == nil then
            parsed_flags[flag_name] = { flag_value }
        else
            table.insert(existing_list, flag_value)
        end
    else
        parsed_flags[flag_name] = flag_value
    end
end

function args_module.parse(raw_arguments, flag_schema)
    local schema_table = flag_schema or {}
    local parsed_result = {
        positionals = {},
        flags = {},
        passthrough = {},
    }

    local index = 1
    local argument_count = #raw_arguments
    local passthrough_mode = false

    while index <= argument_count do
        local current_argument = raw_arguments[index]
        if passthrough_mode then
            table.insert(parsed_result.passthrough, current_argument)
        elseif current_argument == "--" then
            passthrough_mode = true
        elseif string.sub(current_argument, 1, 2) == "--" and #current_argument > 2 then
            local flag_body = string.sub(current_argument, 3)
            local equals_position = string.find(flag_body, "=", 1, true)
            local flag_name
            local inline_value
            if equals_position ~= nil then
                flag_name = string.sub(flag_body, 1, equals_position - 1)
                inline_value = string.sub(flag_body, equals_position + 1)
            else
                flag_name = flag_body
            end

            local flag_kind = schema_table[flag_name]
            if flag_kind == nil then
                return nil, "unknown flag: --" .. flag_name
            end

            if flag_kind == "bool" then
                if inline_value ~= nil then
                    if inline_value == "true" or inline_value == "1" then
                        parsed_result.flags[flag_name] = true
                    elseif inline_value == "false" or inline_value == "0" then
                        parsed_result.flags[flag_name] = false
                    else
                        return nil, "invalid boolean value for --" .. flag_name .. ": " .. inline_value
                    end
                else
                    parsed_result.flags[flag_name] = true
                end
            elseif flag_kind == "string" or flag_kind == "list" then
                local flag_value = inline_value
                if flag_value == nil then
                    index = index + 1
                    if index > argument_count then
                        return nil, "missing value for flag: --" .. flag_name
                    end
                    flag_value = raw_arguments[index]
                end
                append_flag_value(parsed_result.flags, flag_name, flag_kind, flag_value)
            else
                return nil, "unsupported flag kind for --" .. flag_name .. ": " .. tostring(flag_kind)
            end
        elseif string.sub(current_argument, 1, 1) == "-" and #current_argument == 2 then
            local short_flag = string.sub(current_argument, 2)
            local flag_kind = schema_table[short_flag]
            if flag_kind == nil then
                return nil, "unknown flag: -" .. short_flag
            end

            if flag_kind == "bool" then
                parsed_result.flags[short_flag] = true
            elseif flag_kind == "string" or flag_kind == "list" then
                index = index + 1
                if index > argument_count then
                    return nil, "missing value for flag: -" .. short_flag
                end
                append_flag_value(parsed_result.flags, short_flag, flag_kind, raw_arguments[index])
            else
                return nil, "unsupported flag kind for -" .. short_flag .. ": " .. tostring(flag_kind)
            end
        else
            table.insert(parsed_result.positionals, current_argument)
        end
        index = index + 1
    end

    return parsed_result
end

return args_module
