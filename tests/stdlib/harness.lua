local harness_module = {}

local TEMP_DIR_COUNTER = 0


local function format_value(candidate_value)
    if type(candidate_value) == "string" then
        return string.format("%q", candidate_value)
    end
    return tostring(candidate_value)
end


function harness_module.assert_true(condition_value, message)
    if not condition_value then
        error(message or "expected truthy value, got " .. format_value(condition_value), 2)
    end
end


function harness_module.assert_equal(actual_value, expected_value, message)
    if actual_value ~= expected_value then
        local detail = "expected " .. format_value(expected_value) .. ", got " .. format_value(actual_value)
        if message ~= nil then
            detail = message .. ": " .. detail
        end
        error(detail, 2)
    end
end


local function values_deep_equal(left_value, right_value)
    if type(left_value) ~= type(right_value) then
        return false
    end
    if type(left_value) ~= "table" then
        return left_value == right_value
    end
    for left_key, left_entry in pairs(left_value) do
        if not values_deep_equal(left_entry, right_value[left_key]) then
            return false
        end
    end
    for right_key, _ in pairs(right_value) do
        if left_value[right_key] == nil then
            return false
        end
    end
    return true
end


function harness_module.assert_deep_equal(actual_value, expected_value, message)
    if not values_deep_equal(actual_value, expected_value) then
        local actual_json = core.to_json(actual_value) or tostring(actual_value)
        local expected_json = core.to_json(expected_value) or tostring(expected_value)
        local detail = "expected " .. expected_json .. ", got " .. actual_json
        if message ~= nil then
            detail = message .. ": " .. detail
        end
        error(detail, 2)
    end
end


function harness_module.assert_error_contains(target_function, expected_substring, message)
    local succeeded, caught_error = pcall(target_function)
    if succeeded then
        error((message or "expected error") .. ": function succeeded instead of failing", 2)
    end
    local error_text = tostring(caught_error)
    if not error_text:find(expected_substring, 1, true) then
        error(
            (message or "error mismatch")
                .. ": expected substring " .. format_value(expected_substring)
                .. " in " .. format_value(error_text),
            2
        )
    end
end


function harness_module.assert_list_contains_substring(error_list, expected_substring, message)
    if type(error_list) ~= "table" then
        error((message or "expected error list") .. ": got " .. type(error_list), 2)
    end
    for item_index = 1, #error_list do
        if tostring(error_list[item_index]):find(expected_substring, 1, true) then
            return
        end
    end
    error(
        (message or "missing expected error")
            .. ": substring " .. format_value(expected_substring)
            .. " not found in:\n  - " .. table.concat(error_list, "\n  - "),
        2
    )
end


function harness_module.with_temp_dir(label, callback)
    TEMP_DIR_COUNTER = TEMP_DIR_COUNTER + 1
    local random_result = core.exec({ "mktemp", "-d", "/tmp/archdevel-stdlib-" .. label .. "-XXXXXX" })
    if random_result == nil or random_result.code ~= 0 then
        error("failed to create temp directory for test: " .. label)
    end
    local temp_directory = random_result.stdout:gsub("%s+$", "")
    local call_succeeded, call_result = xpcall(function()
        return callback(temp_directory)
    end, debug and debug.traceback or tostring)
    core.exec({ "rm", "-rf", temp_directory })
    if not call_succeeded then
        error(call_result, 2)
    end
    return call_result
end


function harness_module.run_suite(suite_name, test_cases)
    local passed_count = 0
    local failed_count = 0
    for case_index = 1, #test_cases do
        local test_case = test_cases[case_index]
        local call_succeeded, call_error = xpcall(test_case.run, debug and debug.traceback or tostring)
        if call_succeeded then
            passed_count = passed_count + 1
        else
            failed_count = failed_count + 1
            io.stderr:write("FAIL [" .. suite_name .. "] " .. test_case.name .. ":\n" .. tostring(call_error) .. "\n")
        end
    end
    io.write("suite " .. suite_name .. ": " .. tostring(passed_count) .. " passed, " .. tostring(failed_count) .. " failed\n")
    return passed_count, failed_count
end


return harness_module
