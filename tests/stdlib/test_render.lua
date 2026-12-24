local harness = require("harness")
local render_module = require("archdevel.render")

local test_cases = {
    {
        name = "should_color respects mode, NO_COLOR, TERM=dumb, and TTY probe",
        run = function()
            local function make_env(values)
                return function(variable_name)
                    return values[variable_name]
                end
            end

            harness.assert_equal(render_module.should_color("always", make_env({ NO_COLOR = "1" }), function() return false end), true)
            harness.assert_equal(render_module.should_color("never", make_env({}), function() return true end), false)
            harness.assert_equal(render_module.should_color("auto", make_env({ NO_COLOR = "1" }), function() return true end), false)
            harness.assert_equal(render_module.should_color("auto", make_env({ TERM = "dumb" }), function() return true end), false)
            harness.assert_equal(render_module.should_color("auto", make_env({ TERM = "xterm-256color" }), function() return false end), false)
            harness.assert_equal(render_module.should_color("auto", make_env({ TERM = "xterm-256color" }), function() return true end), true)

            local invalid_value, invalid_error = render_module.should_color("rainbow", make_env({}), function() return true end)
            harness.assert_equal(invalid_value, nil)
            harness.assert_true(invalid_error:find("invalid --color value", 1, true) ~= nil, invalid_error)
        end,
    },
    {
        name = "resolve_pager prefers ARCHDEVEL_PAGER over PAGER over default less -R -F",
        run = function()
            harness.assert_deep_equal(
                render_module.resolve_pager(function(variable_name)
                    if variable_name == "ARCHDEVEL_PAGER" then
                        return "bat --paging=always --style='plain'"
                    elseif variable_name == "PAGER" then
                        return "more"
                    end
                    return nil
                end),
                { "bat", "--paging=always", "--style=plain" }
            )
            harness.assert_deep_equal(
                render_module.resolve_pager(function(variable_name)
                    if variable_name == "PAGER" then
                        return "less -S"
                    end
                    return nil
                end),
                { "less", "-S" }
            )
            harness.assert_deep_equal(
                render_module.resolve_pager(function() return nil end),
                { "less", "-R", "-F" }
            )
        end,
    },
    {
        name = "format_plan renders clean plan and rich plan with diffs, warnings, hooks, and ANSI color",
        run = function()
            local clean_text = render_module.format_plan({
                mode = "additive",
                providers = {},
                hooks = {},
                warnings = {},
                has_changes = false,
            }, { color = false })
            harness.assert_true(clean_text:find("Plan (mode=additive)", 1, true) ~= nil)
            harness.assert_true(clean_text:find("No changes planned.", 1, true) ~= nil)

            local rich_plan = {
                mode = "strict",
                has_changes = true,
                providers = {
                    {
                        provider = "files",
                        title = "Files",
                        has_changes = true,
                        items = {
                            {
                                action = "update",
                                target = "/etc/motd",
                                detail = "mode 0644",
                                diff = "--- a/motd\n+++ b/motd\n@@ -1 +1 @@\n-old\n+new\n",
                            },
                        },
                    },
                },
                warnings = { "kernel check skipped" },
                hooks = { "systemctl reload sshd" },
            }

            local plain_text = render_module.format_plan(rich_plan, { color = false })
            harness.assert_true(plain_text:find("\27[", 1, true) == nil)
            harness.assert_true(plain_text:find("== Files ==", 1, true) ~= nil)
            harness.assert_true(plain_text:find("~ update /etc/motd (mode 0644)", 1, true) ~= nil)
            harness.assert_true(plain_text:find("    -old", 1, true) ~= nil)
            harness.assert_true(plain_text:find("    +new", 1, true) ~= nil)
            harness.assert_true(plain_text:find("== Warnings ==", 1, true) ~= nil)
            harness.assert_true(plain_text:find("== Planned Hooks ==", 1, true) ~= nil)

            local colored_text = render_module.format_plan(rich_plan, { color = true })
            harness.assert_true(colored_text:find("\27[31m-old\27[0m", 1, true) ~= nil)
            harness.assert_true(colored_text:find("\27[32m+new\27[0m", 1, true) ~= nil)
            harness.assert_true(colored_text:find("\27[36m@@ -1 +1 @@\27[0m", 1, true) ~= nil)
        end,
    },
    {
        name = "display handles no_pager, non-TTY direct write, pager invocation, and spawn fallback",
        run = function()
            local written_chunks = {}
            local function writer(text)
                table.insert(written_chunks, text)
            end

            local invoked_argv = nil
            local invoked_stdin = nil
            render_module.display("hello\n", {
                no_pager = true,
                tty_checker = function() return true end,
                writer = writer,
                exec_fn = function(argv, options)
                    invoked_argv = argv
                    invoked_stdin = options.stdin
                    return { code = 0, stdout = "", stderr = "" }
                end,
            })
            harness.assert_equal(invoked_argv, nil)
            harness.assert_equal(table.concat(written_chunks), "hello\n")

            written_chunks = {}
            render_module.display("paged\n", {
                no_pager = false,
                tty_checker = function() return true end,
                env_getter = function(variable_name)
                    if variable_name == "ARCHDEVEL_PAGER" then
                        return "custom-pager -r"
                    end
                    return nil
                end,
                writer = writer,
                exec_fn = function(argv, options)
                    invoked_argv = argv
                    invoked_stdin = options.stdin
                    return { code = 0, stdout = "", stderr = "" }
                end,
            })
            harness.assert_deep_equal(invoked_argv, { "custom-pager", "-r" })
            harness.assert_equal(invoked_stdin, "paged\n")
            harness.assert_equal(table.concat(written_chunks), "")

            written_chunks = {}
            render_module.display("fallback\n", {
                no_pager = false,
                tty_checker = function() return true end,
                writer = writer,
                exec_fn = function()
                    return nil, "spawn failed"
                end,
            })
            harness.assert_equal(table.concat(written_chunks), "fallback\n")
        end,
    },
}

return function()
    return harness.run_suite("render", test_cases)
end
