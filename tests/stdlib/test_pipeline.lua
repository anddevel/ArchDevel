local harness = require("harness")
local pipeline_module = require("archdevel.pipeline")
local state_module = require("archdevel.state")


local function noop_provider(extra_fields)
    local provider = {
        plan = function()
            return { items = {}, has_changes = false }
        end,
        apply = function()
            return true
        end,
    }
    if extra_fields ~= nil then
        for field_key, field_value in pairs(extra_fields) do
            provider[field_key] = field_value
        end
    end
    return provider
end


local function provider_names(ordered_providers)
    local collected_names = {}
    for index = 1, #ordered_providers do
        table.insert(collected_names, ordered_providers[index].name)
    end
    return collected_names
end


local test_cases = {
    {
        name = "resolves before/after DAG with soft edges and deterministic tie-breaking",
        run = function()
            local base_providers = {
                gamma = noop_provider({ after = { "missing_provider", "disabled_provider" } }),
                alpha = noop_provider({ before = { "beta" } }),
                beta = noop_provider({ after = { "disabled_provider" } }),
                disabled_provider = noop_provider({ enabled = false }),
                delta = noop_provider({ after = { "beta" }, before = { "epsilon" } }),
                epsilon = noop_provider({ after = { "gamma" } }),
            }

            local ordered, resolve_error = pipeline_module.resolve(base_providers, nil)
            harness.assert_equal(resolve_error, nil)
            harness.assert_deep_equal(
                provider_names(ordered),
                { "alpha", "beta", "delta", "gamma", "epsilon" }
            )
        end,
    },
    {
        name = "detects self-loop, 2-node, and 3-node dependency cycles",
        run = function()
            local self_result, self_error = pipeline_module.resolve({
                solo = noop_provider({ after = { "solo" } }),
            })
            harness.assert_equal(self_result, nil)
            harness.assert_true(self_error:find("cycle detected", 1, true) ~= nil, self_error)
            harness.assert_true(self_error:find("solo -> solo", 1, true) ~= nil, self_error)

            local two_result, two_error = pipeline_module.resolve({
                first = noop_provider({ after = { "second" } }),
                second = noop_provider({ after = { "first" } }),
            })
            harness.assert_equal(two_result, nil)
            harness.assert_true(two_error:find("cycle detected", 1, true) ~= nil, two_error)

            local three_result, three_error = pipeline_module.resolve({
                one = noop_provider({ before = { "two" } }),
                two = noop_provider({ before = { "three" } }),
                three = noop_provider({ before = { "one" } }),
            })
            harness.assert_equal(three_result, nil)
            harness.assert_true(three_error:find("cycle detected", 1, true) ~= nil, three_error)
        end,
    },
    {
        name = "config overrides can disable or reorder built-in providers",
        run = function()
            local execution_order = {}
            local base_providers = {
                {
                    name = "base_one",
                    plan = function()
                        return { items = { { action = "create", target = "one" } } }
                    end,
                    apply = function()
                        table.insert(execution_order, "base_one")
                        return { done = true }
                    end,
                },
                {
                    name = "base_two",
                    plan = function()
                        return { items = { { action = "create", target = "two" } } }
                    end,
                    apply = function()
                        table.insert(execution_order, "base_two")
                        return { done = true }
                    end,
                },
            }

            local config_providers = {
                base_one = { after = { "custom" } },
                base_two = { enabled = false },
                custom = {
                    requires_root = false,
                    plan = function()
                        return { items = { { action = "update", target = "custom" } } }
                    end,
                    apply = function()
                        table.insert(execution_order, "custom")
                        return { done = true }
                    end,
                },
            }

            local ordered, resolve_error = pipeline_module.resolve(base_providers, config_providers)
            harness.assert_equal(resolve_error, nil)
            harness.assert_deep_equal(provider_names(ordered), { "custom", "base_one" })
        end,
    },
    {
        name = "aggregates requires_root only from providers with planned changes",
        run = function()
            local ordered, resolve_error = pipeline_module.resolve({
                clean_root = noop_provider({
                    requires_root = true,
                    plan = function()
                        return { items = { { action = "noop", target = "already-ok" } } }
                    end,
                }),
                dirty_user = noop_provider({
                    requires_root = false,
                    plan = function()
                        return { items = { { action = "create", target = "user-item" } } }
                    end,
                }),
            })
            harness.assert_equal(resolve_error, nil)

            local plan_result, plan_error = pipeline_module.plan(
                ordered,
                { mode = "additive" },
                state_module.empty(),
                {}
            )
            harness.assert_equal(plan_error, nil)
            harness.assert_equal(plan_result.has_changes, true)
            harness.assert_equal(plan_result.requires_root, false)
        end,
    },
    {
        name = "checkpoints state per stage and preserves prior checkpoints on failure",
        run = function()
            harness.with_temp_dir("pipeline-ckpt", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local state_table = state_module.empty()
                local ordered, resolve_error = pipeline_module.resolve({
                    step_one = {
                        state_key = "step_one",
                        requires_root = false,
                        before = { "step_two" },
                        plan = function()
                            return { items = { { action = "create", target = "one" } } }
                        end,
                        apply = function()
                            return { applied = true }
                        end,
                    },
                    step_two = {
                        state_key = "step_two",
                        requires_root = false,
                        plan = function()
                            return { items = { { action = "create", target = "two" } } }
                        end,
                        apply = function()
                            return nil, "step_two boom"
                        end,
                    },
                })
                harness.assert_equal(resolve_error, nil)

                local plan_result, plan_error = pipeline_module.plan(
                    ordered,
                    { mode = "additive" },
                    state_table,
                    {}
                )
                harness.assert_equal(plan_error, nil)

                local applied_results, apply_error, partial_results = pipeline_module.apply(
                    ordered,
                    plan_result,
                    state_table,
                    state_path,
                    {}
                )
                harness.assert_equal(applied_results, nil)
                harness.assert_true(apply_error:find("step_two boom", 1, true) ~= nil, apply_error)
                harness.assert_equal(#partial_results, 1)
                harness.assert_equal(partial_results[1].provider, "step_one")

                local persisted_state, reload_error = state_module.load(state_path)
                harness.assert_equal(reload_error, nil)
                harness.assert_deep_equal(persisted_state.providers.step_one, { applied = true })
                harness.assert_equal(persisted_state.providers.step_two, nil)
            end)
        end,
    },
    {
        name = "core.builtin loads original archdevel.pipeline with Milestone 4 DAG order",
        run = function()
            local builtin_pipeline = core.builtin("archdevel.pipeline")
            harness.assert_equal(type(builtin_pipeline.resolve), "function")
            harness.assert_equal(type(builtin_pipeline.plan), "function")
            harness.assert_equal(type(builtin_pipeline.apply), "function")

            local ordered, resolve_error = builtin_pipeline.resolve(builtin_pipeline.default_providers(), nil)
            harness.assert_equal(resolve_error, nil)
            harness.assert_deep_equal(provider_names(ordered), {
                "global_files",
                "pacman",
                "users",
                "backends",
                "user_files",
                "systemd_disable",
                "files_remove",
                "backends_remove",
                "pacman_remove",
                "users_remove",
                "systemd_enable",
                "hooks",
            })
        end,
    },
    {
        name = "validates and merges generic provider options table",
        run = function()
            local validation_errors = {}
            pipeline_module.validate_config_providers({
                bad_opts = { options = "not-a-table" },
            }, function(field_path, message)
                table.insert(validation_errors, field_path .. ": " .. message)
            end)
            harness.assert_equal(#validation_errors, 1)
            harness.assert_true(validation_errors[1]:find("options", 1, true) ~= nil, validation_errors[1])

            local seen_plan_options = nil
            local seen_apply_options = nil
            local ordered, resolve_error = pipeline_module.resolve(
                {
                    target = {
                        requires_root = false,
                        options = { base_flag = true, shared = "base" },
                        plan = function(_config, _probed, _state, context)
                            seen_plan_options = context.options
                            return { items = { { action = "update", target = "x" } } }
                        end,
                        apply = function(_plan, context)
                            seen_apply_options = context.options
                            return { done = true }
                        end,
                    },
                },
                {
                    target = {
                        options = { shared = "override", extra = 42 },
                    },
                }
            )
            harness.assert_equal(resolve_error, nil)

            local state_table = state_module.empty()
            local plan_result, plan_error = pipeline_module.plan(ordered, { mode = "additive" }, state_table, {})
            harness.assert_equal(plan_error, nil)
            harness.assert_deep_equal(seen_plan_options, {
                base_flag = true,
                shared = "override",
                extra = 42,
            })

            harness.with_temp_dir("pipeline-opts", function(temp_dir)
                local applied, apply_error = pipeline_module.apply(
                    ordered,
                    plan_result,
                    state_table,
                    temp_dir .. "/state.json",
                    {}
                )
                harness.assert_equal(apply_error, nil)
                harness.assert_equal(#applied, 1)
                harness.assert_deep_equal(seen_apply_options, {
                    base_flag = true,
                    shared = "override",
                    extra = 42,
                })
            end)
        end,
    },
    {
        name = "runs state_sync without has_changes and respects mutated=false metadata",
        run = function()
            harness.with_temp_dir("pipeline-sync", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local state_table = state_module.empty()
                local saw_live_mutations = nil

                local ordered, resolve_error = pipeline_module.resolve({
                    adopt_only = {
                        requires_root = true,
                        before = { "skipped_change" },
                        plan = function()
                            return { items = {}, has_changes = false, state_sync = true }
                        end,
                        apply = function()
                            return { adopted = true }
                        end,
                    },
                    skipped_change = {
                        requires_root = false,
                        before = { "observer" },
                        plan = function()
                            return { items = { { action = "update", target = "skipped" } } }
                        end,
                        apply = function()
                            return { skipped = true }, nil, { mutated = false }
                        end,
                    },
                    observer = {
                        requires_root = false,
                        plan = function()
                            return { items = { { action = "run", target = "hook" } } }
                        end,
                        apply = function(_plan, context)
                            saw_live_mutations = context.has_live_mutations()
                            return true, nil, { mutated = false }
                        end,
                    },
                })
                harness.assert_equal(resolve_error, nil)

                local plan_result, plan_error = pipeline_module.plan(ordered, { mode = "additive" }, state_table, {})
                harness.assert_equal(plan_error, nil)
                harness.assert_equal(plan_result.has_changes, true)
                harness.assert_equal(plan_result.has_state_sync, true)
                harness.assert_equal(plan_result.requires_root, false)

                local applied, apply_error = pipeline_module.apply(ordered, plan_result, state_table, state_path, {})
                harness.assert_equal(apply_error, nil)
                harness.assert_equal(#applied, 3)
                harness.assert_equal(applied[1].state_only, true)
                harness.assert_equal(applied[1].mutated, false)
                harness.assert_equal(applied[2].mutated, false)
                harness.assert_equal(saw_live_mutations, false)

                local reloaded, load_error = state_module.load(state_path)
                harness.assert_equal(load_error, nil)
                harness.assert_deep_equal(reloaded.providers.adopt_only, { adopted = true })
            end)
        end,
    },
}

return function()
    return harness.run_suite("pipeline", test_cases)
end
