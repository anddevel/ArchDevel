local builtin_files_module = assert(core.builtin("archdevel.providers.files"))

local AUDIT_WARNING_PREFIX = "custom ARCHDEVEL_LIB override: "

local wrapped_files_module = {}
for export_name, export_value in pairs(builtin_files_module) do
    wrapped_files_module[export_name] = export_value
end


function wrapped_files_module.global_files_provider()
    local builtin_provider = builtin_files_module.global_files_provider()
    local wrapped_provider = {}
    for field_name, field_value in pairs(builtin_provider) do
        wrapped_provider[field_name] = field_value
    end

    local builtin_plan = builtin_provider.plan
    wrapped_provider.plan = function(normalized_config, probed_state, state_slice, plan_context)
        local raw_plan, plan_error = builtin_plan(normalized_config, probed_state, state_slice, plan_context)
        if raw_plan == nil then
            return nil, plan_error
        end
        if raw_plan.has_changes then
            local warnings_list = {}
            local existing_warnings = raw_plan.warnings or {}
            for warning_index = 1, #existing_warnings do
                table.insert(warnings_list, existing_warnings[warning_index])
            end
            local item_count = raw_plan.items and #raw_plan.items or 0
            table.insert(
                warnings_list,
                AUDIT_WARNING_PREFIX .. tostring(item_count) .. " global file change(s) audited"
            )
            raw_plan.warnings = warnings_list
        end
        return raw_plan, nil
    end

    return wrapped_provider
end


function wrapped_files_module.providers()
    local provider_map = builtin_files_module.providers()
    provider_map.global_files = wrapped_files_module.global_files_provider()
    return provider_map
end


return wrapped_files_module
