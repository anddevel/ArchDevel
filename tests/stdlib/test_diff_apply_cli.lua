local harness = require("harness")
local init_module = require("archdevel.init")
local state_module = require("archdevel.state")


local function capture_cli(cli_arguments, stdin_lines)
    local stdout_chunks = {}
    local stderr_chunks = {}
    local original_write = io.write
    local original_read = io.read
    local original_stderr = io.stderr
    local line_cursor = 0

    io.write = function(...)
        local argument_count = select("#", ...)
        for argument_index = 1, argument_count do
            table.insert(stdout_chunks, tostring(select(argument_index, ...)))
        end
        return io.stdout
    end
    io.read = function(_format)
        if stdin_lines == nil then
            return nil
        end
        line_cursor = line_cursor + 1
        return stdin_lines[line_cursor]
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
    io.read = original_read
    io.stderr = original_stderr

    if not call_succeeded then
        error(exit_code, 2)
    end

    return exit_code, table.concat(stdout_chunks), table.concat(stderr_chunks)
end


local function write_demo_config(config_directory, requires_root_value)
    local requires_root_literal = requires_root_value and "true" or "false"
    local config_source = [[
local diff_text = require("archdevel.diff_text")
return {
    providers = {
        demo = {
            title = "Demo",
            requires_root = ]] .. requires_root_literal .. [[,
            probe = function(_config, state_slice)
                return { current = state_slice.value or "" }
            end,
            plan = function(_config, probed)
                if probed.current == "desired" then
                    return { items = {}, has_changes = false }
                end
                return {
                    items = {
                        {
                            action = "update",
                            target = "demo-item",
                            detail = "set desired",
                            diff = diff_text.unified(probed.current, "desired\n", {
                                old_label = "a/demo",
                                new_label = "b/demo",
                            }),
                        },
                    },
                    hooks = { "echo demo-updated" },
                    has_changes = true,
                }
            end,
            apply = function()
                return { value = "desired" }
            end,
        },
    },
}
]]
    assert(core.write_atomic(config_directory .. "/init.lua", config_source))
end


local test_cases = {
    {
        name = "validate --json handles custom Lua provider functions cleanly",
        run = function()
            harness.with_temp_dir("cli-m2-val", function(temp_dir)
                write_demo_config(temp_dir, false)
                local exit_code, stdout_text, stderr_text = capture_cli({ "validate", temp_dir, "--json" })
                harness.assert_equal(exit_code, 0)
                harness.assert_equal(stderr_text, "")
                local decoded = core.from_json(stdout_text)
                harness.assert_equal(decoded.providers.demo.plan, "<function>")
                harness.assert_equal(decoded.providers.demo.apply, "<function>")
            end)
        end,
    },
    {
        name = "diff supports plain output, --json, --exit-code, and rejects invalid --color",
        run = function()
            harness.with_temp_dir("cli-m2-diff", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                write_demo_config(temp_dir, false)

                local bad_code, _, bad_stderr = capture_cli({
                    "diff", temp_dir, "--state", state_path, "--no-packages", "--color", "purple",
                })
                harness.assert_equal(bad_code, 1)
                harness.assert_true(bad_stderr:find("invalid --color", 1, true) ~= nil, bad_stderr)

                local drift_code, drift_stdout, drift_stderr = capture_cli({
                    "diff", temp_dir, "--state", state_path, "--no-packages", "--color", "never", "--no-pager", "--exit-code",
                })
                harness.assert_equal(drift_code, 2)
                harness.assert_equal(drift_stderr, "")
                harness.assert_true(drift_stdout:find("== Demo ==", 1, true) ~= nil)
                harness.assert_true(drift_stdout:find("+desired", 1, true) ~= nil)

                local json_code, json_stdout = capture_cli({
                    "diff", temp_dir, "--state", state_path, "--no-packages", "--json",
                })
                harness.assert_equal(json_code, 0)
                local decoded_plan = core.from_json(json_stdout)
                harness.assert_equal(decoded_plan.has_changes, true)
                harness.assert_equal(decoded_plan.requires_root, false)

                local clean_state = state_module.empty()
                state_module.set_provider(clean_state, "demo", { value = "desired" })
                assert(state_module.save(state_path, clean_state))

                local clean_code, clean_stdout = capture_cli({
                    "diff", temp_dir, "--state", state_path, "--no-packages", "--no-pager", "--exit-code",
                })
                harness.assert_equal(clean_code, 0)
                harness.assert_true(clean_stdout:find("No changes planned.", 1, true) ~= nil)
            end)
        end,
    },
    {
        name = "apply prompts [y/N], persists v2 state, and skips when clean",
        run = function()
            harness.with_temp_dir("cli-m2-apply", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                write_demo_config(temp_dir, false)

                local abort_code, abort_stdout, abort_stderr = capture_cli({
                    "apply", temp_dir, "--state", state_path, "--no-packages", "--color", "never", "--no-pager",
                }, { "n" })
                harness.assert_equal(abort_code, 0)
                harness.assert_equal(abort_stderr, "")
                harness.assert_true(abort_stdout:find("Aborted.", 1, true) ~= nil)
                harness.assert_equal(core.stat(state_path), nil)

                local apply_code, apply_stdout, apply_stderr = capture_cli({
                    "apply", temp_dir, "--state", state_path, "--no-packages", "--color", "never", "--no-pager",
                }, { "y" })
                harness.assert_equal(apply_code, 0)
                harness.assert_equal(apply_stderr, "")
                harness.assert_true(apply_stdout:find("Applied 1 provider(s).", 1, true) ~= nil)

                local loaded_state, load_error = state_module.load(state_path)
                harness.assert_equal(load_error, nil)
                harness.assert_deep_equal(loaded_state.providers.demo, { value = "desired" })

                local noop_code, noop_stdout = capture_cli({
                    "apply", temp_dir, "--state", state_path, "--no-packages", "--skip", "--no-pager",
                })
                harness.assert_equal(noop_code, 0)
                harness.assert_true(noop_stdout:find("No changes to apply.", 1, true) ~= nil)
            end)
        end,
    },
    {
        name = "apply enforces requires_root before prompting or creating lockfile",
        run = function()
            if core.is_root() then
                return
            end
            harness.with_temp_dir("cli-m2-root", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                write_demo_config(temp_dir, true)

                local exit_code, _, stderr_text = capture_cli({
                    "apply", temp_dir, "--state", state_path, "--no-packages", "--skip", "--no-pager",
                })
                harness.assert_equal(exit_code, 1)
                harness.assert_true(stderr_text:find("requires root privileges", 1, true) ~= nil, stderr_text)
                harness.assert_equal(core.stat(state_path .. ".lock"), nil)
                harness.assert_equal(core.stat(state_path), nil)
            end)
        end,
    },
    {
        name = "end-to-end --no-packages apply handles create, state adoption, idempotency, and strict removal",
        run = function()
            harness.with_temp_dir("cli-m3-e2e", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local config_dir = temp_dir .. "/config"
                local target_file = temp_dir .. "/etc/app.conf"
                local marker_file = temp_dir .. "/hook.marker"

                local v1_config = string.format([[
return {
    mode = "strict",
    files = {
        [%q] = {
            content = "alpha=1\n",
            mode = "0644",
            on_change = { "printf changed > " .. %q },
        },
    },
    providers = {
        global_files = { requires_root = false },
        files_remove = { requires_root = false },
        hooks = { requires_root = false },
    },
}
]], target_file, marker_file)
                assert(core.write_atomic(config_dir .. "/init.lua", v1_config))

                local diff_code, diff_stdout, diff_stderr = capture_cli({
                    "diff", config_dir, "--state", state_path, "--no-packages", "--color", "never", "--no-pager", "--exit-code",
                })
                harness.assert_equal(diff_code, 2, diff_stderr)
                harness.assert_true(diff_stdout:find("== Global Files ==", 1, true) ~= nil, diff_stdout)
                harness.assert_true(diff_stdout:find("+alpha=1", 1, true) ~= nil, diff_stdout)
                harness.assert_true(diff_stdout:find("== Planned Hooks ==", 1, true) ~= nil, diff_stdout)

                local apply_code, apply_stdout, apply_stderr = capture_cli({
                    "apply", config_dir, "--state", state_path, "--skip", "--no-packages", "--color", "never", "--no-pager",
                })
                harness.assert_equal(apply_code, 0, apply_stderr)
                harness.assert_true(apply_stdout:find("Applied 1 provider(s).", 1, true) ~= nil, apply_stdout)
                harness.assert_equal(core.read(target_file), "alpha=1\n")
                harness.assert_equal(core.read(marker_file), "changed")

                local clean_code, clean_stdout = capture_cli({
                    "apply", config_dir, "--state", state_path, "--skip", "--no-packages", "--no-pager",
                })
                harness.assert_equal(clean_code, 0)
                harness.assert_true(clean_stdout:find("No changes to apply.", 1, true) ~= nil, clean_stdout)

                assert(core.remove(state_path))
                local adopt_diff_code, adopt_diff_stdout = capture_cli({
                    "diff", config_dir, "--state", state_path, "--no-packages", "--no-pager", "--exit-code",
                })
                harness.assert_equal(adopt_diff_code, 0)
                harness.assert_true(adopt_diff_stdout:find("No changes planned.", 1, true) ~= nil, adopt_diff_stdout)

                local adopt_apply_code, adopt_apply_stdout = capture_cli({
                    "apply", config_dir, "--state", state_path, "--skip", "--no-packages", "--no-pager",
                })
                harness.assert_equal(adopt_apply_code, 0)
                harness.assert_true(adopt_apply_stdout:find("synced state", 1, true) ~= nil, adopt_apply_stdout)
                local adopted_state = state_module.load(state_path)
                harness.assert_deep_equal(adopted_state.providers.files.managed, { target_file })

                local v2_config = [[
return {
    mode = "strict",
    providers = {
        global_files = { requires_root = false },
        files_remove = { requires_root = false },
        hooks = { requires_root = false },
    },
}
]]
                assert(core.write_atomic(config_dir .. "/init.lua", v2_config))

                local remove_code, remove_stdout, remove_stderr = capture_cli({
                    "apply", config_dir, "--state", state_path, "--skip", "--no-packages", "--color", "never", "--no-pager",
                })
                harness.assert_equal(remove_code, 0, remove_stderr)
                harness.assert_true(remove_stdout:find("Applied 1 provider(s).", 1, true) ~= nil, remove_stdout)
                harness.assert_equal(core.stat(target_file), nil)
                local post_remove_state = state_module.load(state_path)
                harness.assert_deep_equal(post_remove_state.providers.files.managed, {})
            end)
        end,
    },
    {
        name = "diff CLI supports --offline and --no-packages flags without touching pacman",
        run = function()
            harness.with_temp_dir("cli-m4-flags", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local offline_config = [[
return {
    providers = {
        pacman = {
            options = {
                exec_fn = function(argv)
                    if argv[1] == "pacman" and argv[2] == "-Qi" then
                        return { code = 0, stdout = "", stderr = "" }
                    end
                    return { code = 0, stdout = "", stderr = "" }
                end,
            },
        },
    },
    packages = {
        pacman = { "tree" },
    },
}
]]
                assert(core.write_atomic(temp_dir .. "/init.lua", offline_config))

                local online_code, online_stdout = capture_cli({
                    "diff", temp_dir, "--state", state_path, "--color", "never", "--no-pager", "--exit-code",
                })
                harness.assert_equal(online_code, 2)
                harness.assert_true(online_stdout:find("upgrade system", 1, true) ~= nil, online_stdout)
                harness.assert_true(online_stdout:find("install tree", 1, true) ~= nil, online_stdout)

                local offline_code, offline_stdout = capture_cli({
                    "diff", temp_dir, "--state", state_path, "--offline", "--color", "never", "--no-pager", "--exit-code",
                })
                harness.assert_equal(offline_code, 2)
                harness.assert_equal(offline_stdout:find("upgrade system", 1, true), nil)
                harness.assert_true(offline_stdout:find("offline cache (-U)", 1, true) ~= nil, offline_stdout)

                local no_pkg_code, no_pkg_stdout = capture_cli({
                    "diff", temp_dir, "--state", state_path, "--no-packages", "--color", "never", "--no-pager", "--exit-code",
                })
                harness.assert_equal(no_pkg_code, 0)
                harness.assert_true(no_pkg_stdout:find("No changes planned.", 1, true) ~= nil, no_pkg_stdout)
            end)
        end,
    },
}

return function()
    return harness.run_suite("diff_apply_cli", test_cases)
end
