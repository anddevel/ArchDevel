local harness = require("harness")
local hooks_module = require("archdevel.providers.hooks")
local render_module = require("archdevel.render")


local test_cases = {
    {
        name = "run_commands executes shell commands in order and propagates failures",
        run = function()
            local recorded_calls = {}
            local output_chunks = {}
            local ok, run_error = hooks_module.run_commands({ "echo one", "echo two" }, {
                writer = function(text)
                    table.insert(output_chunks, text)
                end,
                exec_fn = function(argv, options)
                    table.insert(recorded_calls, { argv = argv, capture = options.capture })
                    return { code = 0, stdout = "", stderr = "" }
                end,
            })
            harness.assert_equal(ok, true)
            harness.assert_equal(run_error, nil)
            harness.assert_equal(#recorded_calls, 2)
            harness.assert_deep_equal(recorded_calls[1].argv, { "sh", "-c", "echo one" })
            harness.assert_equal(recorded_calls[1].capture, false)
            harness.assert_true(table.concat(output_chunks):find("==> Running hook: echo one", 1, true) ~= nil)

            local fail_ok, fail_error = hooks_module.run_commands({ "exit 9" }, {
                writer = function() end,
                exec_fn = function()
                    return { code = 9, stdout = "", stderr = "" }
                end,
            })
            harness.assert_equal(fail_ok, nil)
            harness.assert_true(fail_error:find("status 9", 1, true) ~= nil, fail_error)

            local spawn_ok, spawn_error = hooks_module.run_commands({ "missing" }, {
                writer = function() end,
                exec_fn = function()
                    return nil, "spawn boom"
                end,
            })
            harness.assert_equal(spawn_ok, nil)
            harness.assert_true(spawn_error:find("spawn boom", 1, true) ~= nil, spawn_error)
        end,
    },
    {
        name = "hooks provider plans only when prior changes exist and skips when nothing mutated",
        run = function()
            local provider = hooks_module.provider()
            local config = {
                hooks = { post_apply = { "systemctl daemon-reload" } },
            }

            local empty_plan = provider.plan(config, {}, {}, {
                plans_by_name = {
                    global_files = { has_changes = false },
                },
            })
            harness.assert_equal(empty_plan.has_changes, false)
            harness.assert_deep_equal(empty_plan.hooks, {})

            local active_plan = provider.plan(config, {}, {}, {
                plans_by_name = {
                    global_files = { has_changes = true },
                },
            })
            harness.assert_equal(active_plan.has_changes, true)
            harness.assert_deep_equal(active_plan.hooks, { "systemctl daemon-reload" })

            local rendered = render_module.format_plan({
                mode = "additive",
                providers = {
                    {
                        provider = "hooks",
                        title = "Post-Apply Hooks",
                        items = {},
                        hooks = active_plan.hooks,
                        has_changes = true,
                    },
                },
                hooks = active_plan.hooks,
                warnings = {},
                has_changes = true,
            }, { color = false })
            harness.assert_equal(rendered:find("== Post-Apply Hooks ==", 1, true), nil, rendered)
            harness.assert_true(rendered:find("== Planned Hooks ==", 1, true) ~= nil, rendered)

            local ran_commands = {}
            local skipped_ok, skipped_err, skipped_meta = provider.apply(active_plan, {
                options = {
                    writer = function() end,
                    exec_fn = function(argv)
                        table.insert(ran_commands, argv[3])
                        return { code = 0, stdout = "", stderr = "" }
                    end,
                },
                has_live_mutations = function()
                    return false
                end,
            })
            harness.assert_equal(skipped_ok, true)
            harness.assert_equal(skipped_err, nil)
            harness.assert_equal(skipped_meta.mutated, false)
            harness.assert_equal(#ran_commands, 0)

            local applied_ok, applied_err, applied_meta = provider.apply(active_plan, {
                options = {
                    writer = function() end,
                    exec_fn = function(argv)
                        table.insert(ran_commands, argv[3])
                        return { code = 0, stdout = "", stderr = "" }
                    end,
                },
                has_live_mutations = function()
                    return true
                end,
            })
            harness.assert_equal(applied_ok, true)
            harness.assert_equal(applied_err, nil)
            harness.assert_equal(applied_meta.mutated, true)
            harness.assert_deep_equal(ran_commands, { "systemctl daemon-reload" })
        end,
    },
}

return function()
    return harness.run_suite("hooks", test_cases)
end
