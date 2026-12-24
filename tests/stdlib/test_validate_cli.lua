local harness = require("harness")
local init_module = require("archdevel.init")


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
        name = "validate prints concise summary and supports --mode override",
        run = function()
            harness.with_temp_dir("cli-ok", function(temp_dir)
                assert(core.write_atomic(
                    temp_dir .. "/init.lua",
                    [[
return {
    mode = "additive",
    users = { { name = "alice", files = { [".bashrc"] = { content = "hi" } } } },
    packages = { pacman = { "git", "vim" } },
    files = { ["/etc/motd"] = { content = "welcome" } },
    systemd = { enable = { "sshd.service" } },
    hooks = { post_apply = { "echo done" } },
}
]]
                ))

                local exit_code, stdout_text, stderr_text = capture_cli({ "validate", temp_dir, "--mode", "strict" })
                harness.assert_equal(exit_code, 0)
                harness.assert_equal(stderr_text, "")
                harness.assert_true(stdout_text:find("valid: ", 1, true) ~= nil)
                harness.assert_true(stdout_text:find("mode=strict", 1, true) ~= nil)
                harness.assert_true(stdout_text:find("users=1", 1, true) ~= nil)
                harness.assert_true(stdout_text:find("pacman=2", 1, true) ~= nil)
                harness.assert_true(stdout_text:find("files=2", 1, true) ~= nil)
                harness.assert_true(stdout_text:find("systemd=1", 1, true) ~= nil)
                harness.assert_true(stdout_text:find("hooks=1", 1, true) ~= nil)
            end)
        end,
    },
    {
        name = "validate --json outputs normalized JSON config",
        run = function()
            harness.with_temp_dir("cli-json", function(temp_dir)
                assert(core.write_atomic(
                    temp_dir .. "/init.lua",
                    'return { packages = { pacman = { "base" } } }\n'
                ))

                local exit_code, stdout_text, stderr_text = capture_cli({ "validate", temp_dir, "--json" })
                harness.assert_equal(exit_code, 0)
                harness.assert_equal(stderr_text, "")
                local decoded = core.from_json(stdout_text)
                harness.assert_equal(decoded.mode, "additive")
                harness.assert_deep_equal(decoded.packages.pacman, { "base" })
            end)
        end,
    },
    {
        name = "validate reports multiple errors on stderr and exits 1",
        run = function()
            harness.with_temp_dir("cli-bad", function(temp_dir)
                assert(core.write_atomic(
                    temp_dir .. "/init.lua",
                    'return { mode = "nope", unknown_key = 1, files = { ["/etc/a"] = { content = "x", mode = 644 } } }\n'
                ))

                local exit_code, stdout_text, stderr_text = capture_cli({ "validate", temp_dir })
                harness.assert_equal(exit_code, 1)
                harness.assert_equal(stdout_text, "")
                harness.assert_true(stderr_text:find("mode:", 1, true) ~= nil)
                harness.assert_true(stderr_text:find("unknown_key: unknown field", 1, true) ~= nil)
                harness.assert_true(stderr_text:find("octal string", 1, true) ~= nil)
            end)
        end,
    },
    {
        name = "config.load routes archdevel.merge through require() for overrides",
        run = function()
            harness.with_temp_dir("cli-override", function(temp_dir)
                assert(core.write_atomic(
                    temp_dir .. "/init.lua",
                    'return archdevel.merge({ packages = { pacman = { "base" } } })\n'
                ))
                local original_merge_module = package.loaded["archdevel.merge"]
                local override_called = false
                package.loaded["archdevel.merge"] = {
                    merge = function(...)
                        override_called = true
                        return original_merge_module.merge(...)
                    end,
                }
                local call_succeeded, exit_code = pcall(function()
                    local code = capture_cli({ "validate", temp_dir })
                    return code
                end)
                package.loaded["archdevel.merge"] = original_merge_module
                assert(call_succeeded, exit_code)
                harness.assert_equal(exit_code, 0)
                harness.assert_true(override_called, "expected overridden archdevel.merge to be invoked")
            end)
        end,
    },
}

return function()
    return harness.run_suite("validate_cli", test_cases)
end
