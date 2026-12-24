local hooks_module = {}

local HOOK_SHELL_BINARY = "sh"
local HOOK_SHELL_FLAG = "-c"
local HOOK_PROVIDER_NAME = "hooks"
local HOOK_PROVIDER_TITLE = "Post-Apply Hooks"
local HOOK_STATE_KEY = "hooks"
local HOOK_AFTER_PROVIDERS = { "systemd_enable" }


local function copy_string_array(source_array)
    local copied_array = {}
    if source_array == nil then
        return copied_array
    end
    for item_index = 1, #source_array do
        table.insert(copied_array, source_array[item_index])
    end
    return copied_array
end


local function any_plan_has_changes(plans_by_name)
    if type(plans_by_name) ~= "table" then
        return false
    end
    for _, provider_plan in pairs(plans_by_name) do
        if type(provider_plan) == "table" and provider_plan.has_changes then
            return true
        end
    end
    return false
end


function hooks_module.run_commands(hook_commands, run_options)
    if hook_commands == nil or #hook_commands == 0 then
        return true, nil
    end

    local options_table = run_options or {}
    local exec_function = options_table.exec_fn or core.exec
    local writer_function = options_table.writer or io.write

    for command_index = 1, #hook_commands do
        local hook_command = hook_commands[command_index]
        writer_function("==> Running hook: " .. hook_command .. "\n")
        local command_result, spawn_error = exec_function(
            { HOOK_SHELL_BINARY, HOOK_SHELL_FLAG, hook_command },
            { capture = false }
        )
        if command_result == nil then
            return nil, "failed to run hook `" .. hook_command .. "`: " .. tostring(spawn_error)
        end
        if command_result.code ~= 0 then
            return nil,
                "hook `" .. hook_command .. "` exited with status " .. tostring(command_result.code)
        end
    end

    return true, nil
end


function hooks_module.provider()
    return {
        name = HOOK_PROVIDER_NAME,
        title = HOOK_PROVIDER_TITLE,
        state_key = HOOK_STATE_KEY,
        requires_root = true,
        after = copy_string_array(HOOK_AFTER_PROVIDERS),
        plan = function(normalized_config, _probed_state, _state_slice, plan_context)
            local declared_hooks = normalized_config.hooks and normalized_config.hooks.post_apply or {}
            if #declared_hooks == 0 then
                return {
                    items = {},
                    hooks = {},
                    has_changes = false,
                }
            end
            if not any_plan_has_changes(plan_context.plans_by_name) then
                return {
                    items = {},
                    hooks = {},
                    has_changes = false,
                }
            end
            return {
                items = {},
                hooks = copy_string_array(declared_hooks),
                has_changes = true,
            }
        end,
        apply = function(provider_plan, apply_context)
            local planned_hooks = provider_plan.hooks or {}
            if #planned_hooks == 0 then
                return true, nil, { mutated = false }
            end
            if apply_context.has_live_mutations ~= nil and not apply_context.has_live_mutations() then
                return true, nil, { mutated = false }
            end
            local run_succeeded, run_error = hooks_module.run_commands(planned_hooks, apply_context.options)
            if not run_succeeded then
                return nil, run_error
            end
            return true, nil, { mutated = true }
        end,
    }
end


return hooks_module
