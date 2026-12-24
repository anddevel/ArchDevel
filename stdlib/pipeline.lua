local pipeline_module = {}

local state_module = require("archdevel.state")

local ALLOWED_PROVIDER_KEYS = {
    enabled = true,
    title = true,
    state_key = true,
    requires_root = true,
    before = true,
    after = true,
    probe = true,
    plan = true,
    apply = true,
    options = true,
}

local NON_CHANGE_ACTIONS = {
    noop = true,
    warn = true,
}


local function is_array(candidate_table)
    if type(candidate_table) ~= "table" then
        return false
    end
    local entry_count = 0
    for entry_key, _ in pairs(candidate_table) do
        if type(entry_key) ~= "number" or entry_key < 1 or math.floor(entry_key) ~= entry_key then
            return false
        end
        entry_count = entry_count + 1
    end
    return entry_count == #candidate_table
end


local function sorted_keys(source_table)
    local collected_keys = {}
    for entry_key, _ in pairs(source_table) do
        table.insert(collected_keys, entry_key)
    end
    table.sort(collected_keys, function(left_key, right_key)
        return tostring(left_key) < tostring(right_key)
    end)
    return collected_keys
end


local function copy_string_array(source_array)
    if source_array == nil then
        return {}
    end
    local cloned_array = {}
    for item_index = 1, #source_array do
        table.insert(cloned_array, source_array[item_index])
    end
    return cloned_array
end


local function copy_options_table(source_options)
    local cloned_options = {}
    if source_options == nil then
        return cloned_options
    end
    for option_key, option_value in pairs(source_options) do
        cloned_options[option_key] = option_value
    end
    return cloned_options
end


local function copy_provider_fields(source_provider)
    local cloned_provider = {}
    for field_key, field_value in pairs(source_provider) do
        if field_key == "before" or field_key == "after" then
            cloned_provider[field_key] = copy_string_array(field_value)
        elseif field_key == "options" then
            cloned_provider[field_key] = copy_options_table(field_value)
        else
            cloned_provider[field_key] = field_value
        end
    end
    return cloned_provider
end


local function validate_dependency_list(candidate_list, field_label, add_error)
    if candidate_list == nil then
        return nil
    end
    if type(candidate_list) ~= "table" or not is_array(candidate_list) then
        add_error(field_label, "must be an array of non-empty strings")
        return {}
    end
    local validated_names = {}
    for item_index = 1, #candidate_list do
        local dependency_name = candidate_list[item_index]
        if type(dependency_name) ~= "string" or dependency_name == "" then
            add_error(
                field_label .. "[" .. tostring(item_index) .. "]",
                "must be a non-empty string"
            )
        else
            table.insert(validated_names, dependency_name)
        end
    end
    return validated_names
end


local function find_dependency_cycle(active_names, outgoing_edges)
    local visit_state = {}
    local active_stack = {}
    local stack_positions = {}

    local function depth_first_search(current_name)
        visit_state[current_name] = 1
        table.insert(active_stack, current_name)
        stack_positions[current_name] = #active_stack

        local neighbor_names = outgoing_edges[current_name]
        for neighbor_index = 1, #neighbor_names do
            local neighbor_name = neighbor_names[neighbor_index]
            local neighbor_state = visit_state[neighbor_name]
            if neighbor_state == 1 then
                local cycle_start = stack_positions[neighbor_name]
                local cycle_path = {}
                for stack_index = cycle_start, #active_stack do
                    table.insert(cycle_path, active_stack[stack_index])
                end
                table.insert(cycle_path, neighbor_name)
                return cycle_path
            elseif neighbor_state == nil then
                local nested_cycle = depth_first_search(neighbor_name)
                if nested_cycle ~= nil then
                    return nested_cycle
                end
            end
        end

        stack_positions[current_name] = nil
        table.remove(active_stack)
        visit_state[current_name] = 2
        return nil
    end

    for name_index = 1, #active_names do
        local provider_name = active_names[name_index]
        if visit_state[provider_name] == nil then
            local cycle_path = depth_first_search(provider_name)
            if cycle_path ~= nil then
                return cycle_path
            end
        end
    end
    return nil
end


local function normalize_provider_plan(provider, raw_plan)
    local plan_table = raw_plan
    if plan_table == nil then
        plan_table = {}
    end
    if type(plan_table) ~= "table" then
        return nil, "provider '" .. provider.name .. "' plan() must return a table or nil"
    end

    local plan_items = plan_table.items or {}
    local plan_hooks = plan_table.hooks or {}
    local plan_warnings = plan_table.warnings or {}

    local has_changes = plan_table.has_changes
    if has_changes == nil then
        has_changes = false
        for item_index = 1, #plan_items do
            local plan_item = plan_items[item_index]
            if type(plan_item) == "table" and not NON_CHANGE_ACTIONS[plan_item.action] then
                has_changes = true
                break
            end
        end
    end

    return {
        provider = provider.name,
        title = provider.title,
        state_key = provider.state_key,
        requires_root = provider.requires_root,
        items = plan_items,
        hooks = plan_hooks,
        warnings = plan_warnings,
        has_changes = has_changes == true,
        state_sync = plan_table.state_sync == true,
        metadata = plan_table.metadata,
    }, nil
end


local function append_string_items(target_array, source_array)
    for item_index = 1, #source_array do
        table.insert(target_array, source_array[item_index])
    end
end


function pipeline_module.default_providers()
    local files_provider_module = require("archdevel.providers.files")
    local pacman_provider_module = require("archdevel.providers.pacman")
    local backends_provider_module = require("archdevel.providers.backends")
    local users_provider_module = require("archdevel.providers.users")
    local systemd_provider_module = require("archdevel.providers.systemd")
    local hooks_provider_module = require("archdevel.providers.hooks")

    local files_providers = files_provider_module.providers()
    local pacman_providers = pacman_provider_module.providers()
    local backends_providers = backends_provider_module.providers()
    local users_providers = users_provider_module.providers()
    local systemd_providers = systemd_provider_module.providers()

    return {
        global_files = files_providers.global_files,
        pacman = pacman_providers.pacman,
        users = users_providers.users,
        backends = backends_providers.backends,
        user_files = files_providers.user_files,
        systemd_disable = systemd_providers.systemd_disable,
        files_remove = files_providers.files_remove,
        backends_remove = backends_providers.backends_remove,
        pacman_remove = pacman_providers.pacman_remove,
        users_remove = users_providers.users_remove,
        systemd_enable = systemd_providers.systemd_enable,
        hooks = hooks_provider_module.provider(),
    }
end


function pipeline_module.validate_config_providers(raw_providers, add_error, _normalized_config)
    if type(raw_providers) ~= "table" or (is_array(raw_providers) and #raw_providers > 0) then
        add_error("providers", "must be a table keyed by provider name")
        return {}
    end

    local normalized_providers = {}
    local ordered_names = sorted_keys(raw_providers)
    for name_index = 1, #ordered_names do
        local provider_name = ordered_names[name_index]
        local provider_label = 'providers["' .. tostring(provider_name):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"]'
        if type(provider_name) ~= "string" or provider_name == "" then
            add_error(provider_label, "provider name must be a non-empty string")
        else
            local provider_spec = raw_providers[provider_name]
            if type(provider_spec) ~= "table" or (is_array(provider_spec) and #provider_spec > 0) then
                add_error(provider_label, "must be a table")
            else
                local spec_keys = sorted_keys(provider_spec)
                for key_index = 1, #spec_keys do
                    local field_key = spec_keys[key_index]
                    if type(field_key) ~= "string" or not ALLOWED_PROVIDER_KEYS[field_key] then
                        add_error(provider_label .. "." .. tostring(field_key), "unknown field")
                    end
                end

                local normalized_entry = {}
                if provider_spec.enabled ~= nil then
                    if type(provider_spec.enabled) ~= "boolean" then
                        add_error(provider_label .. ".enabled", "must be a boolean, got " .. type(provider_spec.enabled))
                    else
                        normalized_entry.enabled = provider_spec.enabled
                    end
                end
                if provider_spec.requires_root ~= nil then
                    if type(provider_spec.requires_root) ~= "boolean" then
                        add_error(
                            provider_label .. ".requires_root",
                            "must be a boolean, got " .. type(provider_spec.requires_root)
                        )
                    else
                        normalized_entry.requires_root = provider_spec.requires_root
                    end
                end
                if provider_spec.title ~= nil then
                    if type(provider_spec.title) ~= "string" or provider_spec.title == "" then
                        add_error(provider_label .. ".title", "must be a non-empty string")
                    else
                        normalized_entry.title = provider_spec.title
                    end
                end
                if provider_spec.state_key ~= nil then
                    if type(provider_spec.state_key) ~= "string" or provider_spec.state_key == "" then
                        add_error(provider_label .. ".state_key", "must be a non-empty string")
                    else
                        normalized_entry.state_key = provider_spec.state_key
                    end
                end
                local validated_before = validate_dependency_list(
                    provider_spec.before,
                    provider_label .. ".before",
                    add_error
                )
                if validated_before ~= nil then
                    normalized_entry.before = validated_before
                end
                local validated_after = validate_dependency_list(
                    provider_spec.after,
                    provider_label .. ".after",
                    add_error
                )
                if validated_after ~= nil then
                    normalized_entry.after = validated_after
                end
                if provider_spec.probe ~= nil then
                    if type(provider_spec.probe) ~= "function" then
                        add_error(provider_label .. ".probe", "must be a function, got " .. type(provider_spec.probe))
                    else
                        normalized_entry.probe = provider_spec.probe
                    end
                end
                if provider_spec.plan ~= nil then
                    if type(provider_spec.plan) ~= "function" then
                        add_error(provider_label .. ".plan", "must be a function, got " .. type(provider_spec.plan))
                    else
                        normalized_entry.plan = provider_spec.plan
                    end
                end
                if provider_spec.apply ~= nil then
                    if type(provider_spec.apply) ~= "function" then
                        add_error(provider_label .. ".apply", "must be a function, got " .. type(provider_spec.apply))
                    else
                        normalized_entry.apply = provider_spec.apply
                    end
                end
                if provider_spec.options ~= nil then
                    if type(provider_spec.options) ~= "table" then
                        add_error(provider_label .. ".options", "must be a table, got " .. type(provider_spec.options))
                    else
                        normalized_entry.options = copy_options_table(provider_spec.options)
                    end
                end

                normalized_providers[provider_name] = normalized_entry
            end
        end
    end

    return normalized_providers
end


function pipeline_module.config_extensions()
    return {
        top_level = {
            providers = pipeline_module.validate_config_providers,
        },
    }
end


function pipeline_module.resolve(base_providers, config_providers)
    local merged_by_name = {}
    local source_base = base_providers
    if source_base == nil then
        source_base = pipeline_module.default_providers()
    end

    if is_array(source_base) then
        for provider_index = 1, #source_base do
            local provider_entry = source_base[provider_index]
            if type(provider_entry) ~= "table" or type(provider_entry.name) ~= "string" or provider_entry.name == "" then
                return nil, "base provider at index " .. tostring(provider_index) .. " must have a non-empty string name"
            end
            merged_by_name[provider_entry.name] = copy_provider_fields(provider_entry)
        end
    elseif type(source_base) == "table" then
        local ordered_base_names = sorted_keys(source_base)
        for name_index = 1, #ordered_base_names do
            local provider_name = ordered_base_names[name_index]
            local provider_entry = source_base[provider_name]
            if type(provider_name) ~= "string" or provider_name == "" or type(provider_entry) ~= "table" then
                return nil, "invalid base provider entry for '" .. tostring(provider_name) .. "'"
            end
            local cloned_entry = copy_provider_fields(provider_entry)
            cloned_entry.name = provider_name
            merged_by_name[provider_name] = cloned_entry
        end
    else
        return nil, "base_providers must be a table or nil"
    end

    if config_providers ~= nil then
        if type(config_providers) ~= "table" then
            return nil, "config_providers must be a table or nil"
        end
        local ordered_config_names = sorted_keys(config_providers)
        for name_index = 1, #ordered_config_names do
            local provider_name = ordered_config_names[name_index]
            local override_entry = config_providers[provider_name]
            if type(provider_name) ~= "string" or provider_name == "" or type(override_entry) ~= "table" then
                return nil, "invalid config provider entry for '" .. tostring(provider_name) .. "'"
            end
            local target_entry = merged_by_name[provider_name]
            if target_entry == nil then
                target_entry = {}
                merged_by_name[provider_name] = target_entry
            end
            for field_key, field_value in pairs(override_entry) do
                if field_key == "before" or field_key == "after" then
                    target_entry[field_key] = copy_string_array(field_value)
                elseif field_key == "options" then
                    if type(target_entry.options) ~= "table" then
                        target_entry.options = {}
                    end
                    for option_key, option_value in pairs(field_value) do
                        target_entry.options[option_key] = option_value
                    end
                else
                    target_entry[field_key] = field_value
                end
            end
            target_entry.name = provider_name
        end
    end

    local active_by_name = {}
    local active_names = {}
    local all_names = sorted_keys(merged_by_name)
    for name_index = 1, #all_names do
        local provider_name = all_names[name_index]
        local candidate = merged_by_name[provider_name]
        if candidate.enabled ~= false then
            if type(candidate.plan) ~= "function" then
                return nil, "provider '" .. provider_name .. "' must define a plan function"
            end
            if type(candidate.apply) ~= "function" then
                return nil, "provider '" .. provider_name .. "' must define an apply function"
            end
            if candidate.probe ~= nil and type(candidate.probe) ~= "function" then
                return nil, "provider '" .. provider_name .. "' probe must be a function"
            end
            local normalized_provider = {
                name = provider_name,
                title = candidate.title or provider_name,
                enabled = true,
                state_key = candidate.state_key or provider_name,
                requires_root = candidate.requires_root ~= false,
                before = copy_string_array(candidate.before),
                after = copy_string_array(candidate.after),
                probe = candidate.probe,
                plan = candidate.plan,
                apply = candidate.apply,
                options = copy_options_table(candidate.options),
            }
            active_by_name[provider_name] = normalized_provider
            table.insert(active_names, provider_name)
        end
    end

    local edge_sets = {}
    local outgoing_edges = {}
    local indegree_counts = {}
    for name_index = 1, #active_names do
        local provider_name = active_names[name_index]
        edge_sets[provider_name] = {}
        outgoing_edges[provider_name] = {}
        indegree_counts[provider_name] = 0
    end

    local function add_edge(source_name, target_name)
        if source_name == target_name then
            return nil, "provider dependency cycle detected: " .. source_name .. " -> " .. target_name
        end
        if active_by_name[source_name] == nil or active_by_name[target_name] == nil then
            return true, nil
        end
        if not edge_sets[source_name][target_name] then
            edge_sets[source_name][target_name] = true
            table.insert(outgoing_edges[source_name], target_name)
            indegree_counts[target_name] = indegree_counts[target_name] + 1
        end
        return true, nil
    end

    for name_index = 1, #active_names do
        local provider_name = active_names[name_index]
        local provider = active_by_name[provider_name]
        for before_index = 1, #provider.before do
            local target_name = provider.before[before_index]
            local edge_ok, edge_error = add_edge(provider_name, target_name)
            if not edge_ok then
                return nil, edge_error
            end
        end
        for after_index = 1, #provider.after do
            local dependency_name = provider.after[after_index]
            local edge_ok, edge_error = add_edge(dependency_name, provider_name)
            if not edge_ok then
                return nil, edge_error
            end
        end
    end

    for name_index = 1, #active_names do
        table.sort(outgoing_edges[active_names[name_index]])
    end

    local ready_queue = {}
    for name_index = 1, #active_names do
        local provider_name = active_names[name_index]
        if indegree_counts[provider_name] == 0 then
            table.insert(ready_queue, provider_name)
        end
    end
    table.sort(ready_queue)

    local ordered_providers = {}
    while #ready_queue > 0 do
        local current_name = table.remove(ready_queue, 1)
        table.insert(ordered_providers, active_by_name[current_name])

        local neighbors = outgoing_edges[current_name]
        local queue_changed = false
        for neighbor_index = 1, #neighbors do
            local neighbor_name = neighbors[neighbor_index]
            indegree_counts[neighbor_name] = indegree_counts[neighbor_name] - 1
            if indegree_counts[neighbor_name] == 0 then
                table.insert(ready_queue, neighbor_name)
                queue_changed = true
            end
        end
        if queue_changed then
            table.sort(ready_queue)
        end
    end

    if #ordered_providers < #active_names then
        local cycle_path = find_dependency_cycle(active_names, outgoing_edges)
        if cycle_path ~= nil then
            return nil, "provider dependency cycle detected: " .. table.concat(cycle_path, " -> ")
        end
        return nil, "provider dependency cycle detected"
    end

    return ordered_providers, nil
end


function pipeline_module.plan(ordered_providers, normalized_config, state_table, run_context)
    local context_options = run_context or {}
    local plan_context = {
        command = context_options.command,
        mode = normalized_config.mode,
        config_dir = context_options.config_dir,
        flags = context_options.flags or {},
        probed_by_name = {},
        plans_by_name = {},
    }

    local provider_plans = {}
    local aggregated_hooks = {}
    local aggregated_warnings = {}
    local overall_has_changes = false
    local overall_has_state_sync = false
    local overall_requires_root = false

    for provider_index = 1, #ordered_providers do
        local provider = ordered_providers[provider_index]
        local state_slice = state_module.get_provider(state_table, provider.state_key)
        local probed_state = {}
        local provider_plan_context = {
            command = plan_context.command,
            mode = plan_context.mode,
            config_dir = plan_context.config_dir,
            flags = plan_context.flags,
            options = copy_options_table(provider.options),
            probed_by_name = plan_context.probed_by_name,
            plans_by_name = plan_context.plans_by_name,
        }

        if provider.probe ~= nil then
            local probe_succeeded, probe_result, probe_error = xpcall(function()
                return provider.probe(normalized_config, state_slice, provider_plan_context)
            end, debug and debug.traceback or tostring)
            if not probe_succeeded then
                return nil, "provider '" .. provider.name .. "' probe failed: " .. tostring(probe_result)
            end
            if probe_result == nil and probe_error ~= nil then
                return nil, "provider '" .. provider.name .. "' probe failed: " .. tostring(probe_error)
            end
            if probe_result ~= nil then
                probed_state = probe_result
            end
        end
        plan_context.probed_by_name[provider.name] = probed_state

        local plan_succeeded, raw_plan, plan_error = xpcall(function()
            return provider.plan(normalized_config, probed_state, state_slice, provider_plan_context)
        end, debug and debug.traceback or tostring)
        if not plan_succeeded then
            return nil, "provider '" .. provider.name .. "' plan failed: " .. tostring(raw_plan)
        end
        if raw_plan == nil and plan_error ~= nil then
            return nil, "provider '" .. provider.name .. "' plan failed: " .. tostring(plan_error)
        end

        local normalized_plan, normalize_error = normalize_provider_plan(provider, raw_plan)
        if normalized_plan == nil then
            return nil, normalize_error
        end

        plan_context.plans_by_name[provider.name] = normalized_plan
        table.insert(provider_plans, normalized_plan)
        append_string_items(aggregated_hooks, normalized_plan.hooks)
        append_string_items(aggregated_warnings, normalized_plan.warnings)

        if normalized_plan.state_sync then
            overall_has_state_sync = true
        end
        if normalized_plan.has_changes then
            overall_has_changes = true
            if provider.requires_root then
                overall_requires_root = true
            end
        end
    end

    return {
        mode = normalized_config.mode,
        providers = provider_plans,
        hooks = aggregated_hooks,
        warnings = aggregated_warnings,
        has_changes = overall_has_changes,
        has_state_sync = overall_has_state_sync,
        requires_root = overall_requires_root,
    }, nil
end


function pipeline_module.apply(ordered_providers, execution_plan, state_table, state_path, run_context)
    local context_options = run_context or {}
    local plan_by_name = {}
    for plan_index = 1, #execution_plan.providers do
        local provider_plan = execution_plan.providers[plan_index]
        plan_by_name[provider_plan.provider] = provider_plan
    end

    local applied_results = {}
    local mutated_provider_count = 0
    for provider_index = 1, #ordered_providers do
        local provider = ordered_providers[provider_index]
        local provider_plan = plan_by_name[provider.name]
        if provider_plan ~= nil and (provider_plan.has_changes or provider_plan.state_sync) then
            local state_slice = state_module.get_provider(state_table, provider.state_key)
            local provider_marked_mutated = false
            local apply_context = {
                mode = execution_plan.mode,
                config_dir = context_options.config_dir,
                flags = context_options.flags or {},
                options = copy_options_table(provider.options),
                config = context_options.config,
                execution_plan = execution_plan,
                probed = context_options.probed_by_name and context_options.probed_by_name[provider.name] or nil,
                state_slice = state_slice,
                save_state = function(updated_slice)
                    state_module.set_provider(state_table, provider.state_key, updated_slice)
                    return state_module.save(state_path, state_table)
                end,
                has_live_mutations = function()
                    return mutated_provider_count > 0
                end,
                mark_mutated = function()
                    provider_marked_mutated = true
                end,
            }

            local apply_succeeded, updated_slice, apply_error, apply_meta = xpcall(function()
                return provider.apply(provider_plan, apply_context)
            end, debug and debug.traceback or tostring)
            if not apply_succeeded then
                return nil,
                    "provider '" .. provider.name .. "' apply failed: " .. tostring(updated_slice),
                    applied_results
            end
            if updated_slice == nil and apply_error ~= nil then
                return nil,
                    "provider '" .. provider.name .. "' apply failed: " .. tostring(apply_error),
                    applied_results
            end

            if updated_slice ~= nil and type(updated_slice) ~= "boolean" then
                state_module.set_provider(state_table, provider.state_key, updated_slice)
            end

            local saved_ok, save_error = state_module.save(state_path, state_table)
            if not saved_ok then
                return nil,
                    "failed to checkpoint state after provider '" .. provider.name .. "': " .. tostring(save_error),
                    applied_results
            end

            local provider_did_mutate = false
            if type(apply_meta) == "table" and apply_meta.mutated ~= nil then
                provider_did_mutate = apply_meta.mutated == true
            else
                provider_did_mutate = provider_marked_mutated or provider_plan.has_changes == true
            end
            if provider_did_mutate then
                mutated_provider_count = mutated_provider_count + 1
            end

            table.insert(applied_results, {
                provider = provider.name,
                state_key = provider.state_key,
                state_only = not provider_plan.has_changes,
                mutated = provider_did_mutate,
            })
        end
    end

    return applied_results, nil
end


return pipeline_module
