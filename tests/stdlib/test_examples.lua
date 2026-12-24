local harness = require("harness")
local init_module = require("archdevel.init")
local config_module = require("archdevel.config")
local pipeline_module = require("archdevel.pipeline")
local state_module = require("archdevel.state")


local function capture_cli(cli_arguments)
    local stdout_chunks = {}
    local stderr_chunks = {}
    local original_write = io.write
    local original_stderr = io.stderr

    io.write = function(...)
        local argument_count = select("#", ...)
        for argument_index = 1, argument_count do
            table.insert(stdout_chunks, tostring(select(argument_index, ...)))
        end
        return io.stdout
    end
    io.stderr = {
        write = function(_, ...)
            local argument_count = select("#", ...)
            for argument_index = 1, argument_count do
                table.insert(stderr_chunks, tostring(select(argument_index, ...)))
            end
            return io.stderr
        end,
    }

    local call_succeeded, exit_code = xpcall(function()
        return init_module.main(cli_arguments)
    end, debug and debug.traceback or tostring)

    io.write = original_write
    io.stderr = original_stderr

    if not call_succeeded then
        error(exit_code, 2)
    end

    return exit_code, table.concat(stdout_chunks), table.concat(stderr_chunks)
end


local test_cases = {
    {
        name = "examples/minimal and examples/custom-provider pass validate",
        run = function()
            local minimal_code, minimal_out, minimal_err = capture_cli({ "validate", "examples/minimal" })
            harness.assert_equal(minimal_code, 0)
            harness.assert_equal(minimal_err, "")
            harness.assert_true(minimal_out:find("valid: ", 1, true) ~= nil)

            local custom_code, custom_out, custom_err = capture_cli({ "validate", "examples/custom-provider" })
            harness.assert_equal(custom_code, 0)
            harness.assert_equal(custom_err, "")
            harness.assert_true(custom_out:find("valid: ", 1, true) ~= nil)
        end,
    },
    {
        name = "examples/custom-provider sysctl provider plans, applies, and becomes idempotent",
        run = function()
            harness.with_temp_dir("example-sysctl", function(temp_dir)
                local target_path = temp_dir .. "/99-archdevel-example.conf"
                local state_path = temp_dir .. "/state.json"

                local normalized_config, validation_errors = config_module.load("examples/custom-provider", {
                    extensions = pipeline_module.config_extensions(),
                })
                harness.assert_equal(validation_errors, nil)

                local sysctl_spec = normalized_config.providers.sysctl
                sysctl_spec.options.path = target_path
                sysctl_spec.options.apply_live = false

                local ordered_providers, resolve_error = pipeline_module.resolve({}, { sysctl = sysctl_spec })
                harness.assert_equal(resolve_error, nil)

                local initial_state = state_module.empty()
                local first_plan, first_plan_error = pipeline_module.plan(
                    ordered_providers,
                    normalized_config,
                    initial_state,
                    { command = "diff", config_dir = "examples/custom-provider", flags = {} }
                )
                harness.assert_equal(first_plan_error, nil)
                harness.assert_equal(first_plan.has_changes, true)
                harness.assert_equal(first_plan.providers[1].items[1].action, "create")

                local applied_results, apply_error = pipeline_module.apply(
                    ordered_providers,
                    first_plan,
                    initial_state,
                    state_path,
                    { config_dir = "examples/custom-provider", config = normalized_config, flags = {} }
                )
                harness.assert_equal(apply_error, nil)
                harness.assert_equal(#applied_results, 1)

                local written_text = core.read(target_path)
                harness.assert_true(written_text:find("net.ipv4.ip_forward = 0\n", 1, true) ~= nil)
                harness.assert_true(written_text:find("vm.swappiness = 10\n", 1, true) ~= nil)

                local second_plan, second_plan_error = pipeline_module.plan(
                    ordered_providers,
                    normalized_config,
                    initial_state,
                    { command = "diff", config_dir = "examples/custom-provider", flags = {} }
                )
                harness.assert_equal(second_plan_error, nil)
                harness.assert_equal(second_plan.has_changes, false)
                harness.assert_equal(second_plan.has_state_sync, false)
            end)
        end,
    },
    {
        name = "ARCHDEVEL_LIB override wraps core.builtin archdevel.providers.files",
        run = function()
            local wrapper_chunk, load_error = loadfile("examples/custom-provider/lib/archdevel/providers/files.lua")
            harness.assert_equal(load_error, nil)
            local wrapped_files_module = wrapper_chunk()
            local provider_map = wrapped_files_module.providers()
            local global_provider = provider_map.global_files

            local fake_config = {
                mode = "additive",
                files = {
                    ["/etc/archdevel-custom-example.conf"] = {
                        content = "managed=true\n",
                        mode = "0644",
                    },
                },
                users = {},
            }
            local probed_state = {
                entries = {
                    {
                        path = "/etc/archdevel-custom-example.conf",
                        spec = fake_config.files["/etc/archdevel-custom-example.conf"],
                        exists = false,
                        current_kind = nil,
                        current_content = nil,
                        current_mode = nil,
                        current_target = nil,
                        desired_kind = "file",
                        desired_content = "managed=true\n",
                        desired_mode = "0644",
                        desired_target = nil,
                    },
                },
            }
            local planned_result, plan_error = global_provider.plan(fake_config, probed_state, {}, {
                mode = "additive",
                config_dir = "examples/custom-provider",
                flags = {},
            })
            harness.assert_equal(plan_error, nil)
            harness.assert_equal(planned_result.has_changes, true)
            harness.assert_list_contains_substring(planned_result.warnings, "custom ARCHDEVEL_LIB override:")

            harness.with_temp_dir("example-override", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local binary_path = core.realpath("/proc/self/exe")
                local cli_binary_metadata = core.stat("target/debug/archdevel")
                if cli_binary_metadata ~= nil
                    and binary_path ~= nil
                    and binary_path == core.realpath("target/debug/archdevel")
                then
                    local diff_result, spawn_error = core.exec(
                        {
                            binary_path,
                            "diff",
                            "examples/custom-provider",
                            "--no-packages",
                            "--no-pager",
                            "--color",
                            "never",
                            "--state",
                            state_path,
                        },
                        {
                            capture = true,
                            env = { ARCHDEVEL_LIB = "examples/custom-provider/lib" },
                        }
                    )
                    harness.assert_equal(spawn_error, nil)
                    harness.assert_equal(diff_result.code, 0)
                    harness.assert_true(
                        diff_result.stdout:find("custom ARCHDEVEL_LIB override:", 1, true) ~= nil,
                        "expected audit warning from ARCHDEVEL_LIB override, got:\n" .. tostring(diff_result.stdout)
                    )
                    harness.assert_true(diff_result.stdout:find("Sysctl Settings", 1, true) ~= nil)
                end
            end)
        end,
    },
}


return function()
    return harness.run_suite("examples", test_cases)
end
