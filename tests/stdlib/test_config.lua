local harness = require("harness")
local config_module = require("archdevel.config")

local test_cases = {
    {
        name = "loads directory init.lua with relative require, facade helpers, and restores globals",
        run = function()
            harness.with_temp_dir("load-ok", function(temp_dir)
                assert(core.write_atomic(
                    temp_dir .. "/profiles/base.lua",
                    'return { packages = { pacman = { "base", "git" } } }\n'
                ))
                assert(core.write_atomic(temp_dir .. "/files/greeting.txt", "hello\n"))
                assert(core.write_atomic(
                    temp_dir .. "/init.lua",
                    [[
local base = require("profiles.base")
return archdevel.merge(base, {
    mode = "additive",
    users = {
        {
            name = "alice",
            groups = { "wheel" },
            shell = "/bin/bash",
            create_home = true,
            files = {
                [".config/demo.ini"] = {
                    content = archdevel.to_ini({ section = { ok = true } }),
                    mode = "0644",
                },
                [".config/demo.toml"] = {
                    content = archdevel.to_toml({ name = "demo" }),
                    mode = "0644",
                },
                [".config/demo.json"] = {
                    content = archdevel.to_json({ ok = true }),
                    mode = "0644",
                },
            },
        },
    },
    files = {
        ["/etc/greeting.txt"] = {
            source = "files/greeting.txt",
            mode = "0644",
        },
    },
})
]]
                ))

                local previous_path = package.path
                local previous_global = _G.archdevel
                local normalized, validation_errors, metadata = config_module.load(temp_dir)
                harness.assert_equal(validation_errors, nil)
                harness.assert_equal(package.path, previous_path)
                harness.assert_equal(_G.archdevel, previous_global)
                harness.assert_equal(package.loaded["profiles.base"], nil)
                harness.assert_equal(normalized.mode, "additive")
                harness.assert_equal(normalized.users[1].name, "alice")
                harness.assert_true(normalized.users[1].files[".config/demo.ini"].content:find("ok = true", 1, true) ~= nil)
                harness.assert_true(normalized.users[1].files[".config/demo.toml"].content:find('name = "demo"', 1, true) ~= nil)
                harness.assert_equal(normalized.users[1].files[".config/demo.json"].content, '{"ok":true}')
                harness.assert_equal(normalized.files["/etc/greeting.txt"].source, core.realpath(temp_dir .. "/files/greeting.txt"))
                harness.assert_equal(metadata.entrypoint, core.realpath(temp_dir .. "/init.lua"))
            end)
        end,
    },
    {
        name = "isolates config-local require across repeated loads and restores state on error",
        run = function()
            harness.with_temp_dir("isolate", function(temp_dir)
                assert(core.write_atomic(temp_dir .. "/one/profiles/base.lua", 'return { packages = { pacman = { "pkg-one" } } }\n'))
                assert(core.write_atomic(temp_dir .. "/one/init.lua", 'return require("profiles.base")\n'))
                assert(core.write_atomic(temp_dir .. "/two/profiles/base.lua", 'return { packages = { pacman = { "pkg-two" } } }\n'))
                assert(core.write_atomic(temp_dir .. "/two/init.lua", 'return require("profiles.base")\n'))
                assert(core.write_atomic(temp_dir .. "/boom.lua", 'error("config exploded")\n'))

                local first_config, first_errors = config_module.load(temp_dir .. "/one")
                harness.assert_equal(first_errors, nil)
                harness.assert_deep_equal(first_config.packages.pacman, { "pkg-one" })

                local second_config, second_errors = config_module.load(temp_dir .. "/two/init.lua")
                harness.assert_equal(second_errors, nil)
                harness.assert_deep_equal(second_config.packages.pacman, { "pkg-two" })

                local previous_path = package.path
                local previous_global = _G.archdevel
                local failed_config, failed_errors = config_module.load(temp_dir .. "/boom.lua")
                harness.assert_equal(failed_config, nil)
                harness.assert_list_contains_substring(failed_errors, "config exploded")
                harness.assert_equal(package.path, previous_path)
                harness.assert_equal(_G.archdevel, previous_global)
            end)
        end,
    },
    {
        name = "dir_files supports follow, preserve, and skip symlink policies",
        run = function()
            harness.with_temp_dir("dirfiles", function(temp_dir)
                assert(core.write_atomic(temp_dir .. "/target.txt", "target"))
                assert(core.write_atomic(temp_dir .. "/tree/regular.txt", "regular"))
                assert(core.symlink_atomic(temp_dir .. "/target.txt", temp_dir .. "/tree/file_link"))
                assert(core.symlink_atomic(temp_dir .. "/tree", temp_dir .. "/tree/dir_link"))
                assert(core.symlink_atomic(temp_dir .. "/missing", temp_dir .. "/tree/broken_link"))

                local dir_files_fn = config_module.make_dir_files(temp_dir)

                local followed = dir_files_fn("tree", "/etc/demo", {
                    mode = "0644",
                    on_change = { "reload" },
                    validate_cmd = { "true" },
                })
                harness.assert_equal(followed["/etc/demo/regular.txt"].source, core.realpath(temp_dir .. "/tree/regular.txt"))
                harness.assert_equal(followed["/etc/demo/file_link"].source, core.realpath(temp_dir .. "/target.txt"))
                harness.assert_equal(followed["/etc/demo/dir_link"], nil)
                harness.assert_equal(followed["/etc/demo/broken_link"], nil)
                followed["/etc/demo/regular.txt"].on_change[1] = "mutated"
                harness.assert_equal(followed["/etc/demo/file_link"].on_change[1], "reload")

                local preserved = dir_files_fn("tree", ".", {
                    symlinks = "preserve",
                    validate_cmd = { "true" },
                    mode = "0644",
                })
                harness.assert_equal(preserved["regular.txt"].source, core.realpath(temp_dir .. "/tree/regular.txt"))
                harness.assert_deep_equal(preserved["regular.txt"].validate_cmd, { "true" })
                harness.assert_equal(preserved["file_link"].symlink, temp_dir .. "/target.txt")
                harness.assert_equal(preserved["file_link"].validate_cmd, nil)
                harness.assert_equal(preserved["broken_link"].symlink, temp_dir .. "/missing")

                local skipped = dir_files_fn("tree", "/etc/skip", { symlinks = "skip" })
                harness.assert_true(skipped["/etc/skip/regular.txt"] ~= nil)
                harness.assert_equal(skipped["/etc/skip/file_link"], nil)
                harness.assert_equal(skipped["/etc/skip/dir_link"], nil)
                harness.assert_equal(skipped["/etc/skip/broken_link"], nil)
            end)
        end,
    },
    {
        name = "collects all schema validation errors in one pass",
        run = function()
            local normalized, errors = config_module.validate({
                mode = "invalid",
                bogus_top = true,
                users = {
                    {
                        name = "-bad",
                        unknown_user_field = 1,
                        systemd = {
                            global_user_enable = { "foo.service" },
                            enable = { "dup.service" },
                            disable = { "dup.service" },
                        },
                        files = {
                            ["/abs/not-allowed"] = { content = "x" },
                        },
                    },
                    { name = "alice" },
                    { name = "alice" },
                },
                packages = {
                    pacman = { "-badpkg" },
                    extra = {
                        missing_backend = { "somepkg" },
                    },
                },
                backends = {
                    bad_install = {
                        install_cmd = {},
                        as_user = false,
                    },
                    bad_placeholders = {
                        install_cmd = { "tool", "--list={pkgs}", "{pkg}" },
                    },
                },
                files = {
                    ["relative/path"] = { content = "x" },
                    ["/etc/multi"] = { source = "nope.txt", content = "x", mode = 644 },
                    ["/etc/empty"] = {},
                    ["/etc/sym"] = { symlink = "/etc/other", validate_cmd = { "true" } },
                    ["/etc/badmode"] = { content = "x", mode = "9999" },
                },
                systemd = {
                    global_user_enable = { "agent.service" },
                    global_user_disable = { "agent.service" },
                },
            }, { config_dir = "/tmp" })

            harness.assert_equal(normalized, nil)
            harness.assert_list_contains_substring(errors, "mode:")
            harness.assert_list_contains_substring(errors, "bogus_top: unknown field")
            harness.assert_list_contains_substring(errors, "users[1].name")
            harness.assert_list_contains_substring(errors, "users[1].unknown_user_field: unknown field")
            harness.assert_list_contains_substring(errors, "global_user_enable")
            harness.assert_list_contains_substring(errors, "dup.service")
            harness.assert_list_contains_substring(errors, "must be relative to $HOME")
            harness.assert_list_contains_substring(errors, "duplicate user declaration: `alice`")
            harness.assert_list_contains_substring(errors, "invalid package name `-badpkg`")
            harness.assert_list_contains_substring(errors, "unknown backend `missing_backend`")
            harness.assert_list_contains_substring(errors, 'backends["bad_install"].install_cmd')
            harness.assert_list_contains_substring(errors, "`{pkgs}` must appear as a standalone argument")
            harness.assert_list_contains_substring(errors, "cannot mix `{pkg}` and `{pkgs}`")
            harness.assert_list_contains_substring(errors, "must be an absolute path")
            harness.assert_list_contains_substring(errors, "exactly one of `source`, `content`, or `symlink`")
            harness.assert_list_contains_substring(errors, "octal string")
            harness.assert_list_contains_substring(errors, "cannot set `validate_cmd` on a symlink entry")
            harness.assert_list_contains_substring(errors, "invalid octal mode `9999`")
            harness.assert_list_contains_substring(errors, "global_user_enable and global_user_disable")
        end,
    },
    {
        name = "enforces as_user requiring a user, mode override, and extension hooks",
        run = function()
            local no_user_result, no_user_errors = config_module.validate({
                backends = {
                    aur = {
                        install_cmd = { "paru", "-S", "{pkg}" },
                        as_user = true,
                    },
                },
            })
            harness.assert_equal(no_user_result, nil)
            harness.assert_list_contains_substring(no_user_errors, "requires at least one user declared in `users`")

            local extended_result, extended_errors = config_module.validate({
                mode = "additive",
                providers = { { name = "custom" } },
                backends = {
                    custom_lua = function()
                        return true
                    end,
                },
            }, {
                mode = "strict",
                extensions = {
                    top_level = {
                        providers = function(value, _add_error)
                            return value
                        end,
                    },
                    backend = function(_name, spec, _add_error)
                        return { is_lua = type(spec) == "function" }
                    end,
                },
            })
            harness.assert_equal(extended_errors, nil)
            harness.assert_equal(extended_result.mode, "strict")
            harness.assert_equal(extended_result.providers[1].name, "custom")
            harness.assert_equal(extended_result.backends.custom_lua.is_lua, true)
        end,
    },
    {
        name = "validates Lua callback backends, rejects mixed pairs, and allows username string as_user",
        run = function()
            local valid_result, valid_errors = config_module.validate({
                backends = {
                    aur_lua = {
                        list = function()
                            return {}
                        end,
                        install = function()
                            return true
                        end,
                        remove = function()
                            return true
                        end,
                        as_user = "builder",
                        uses_pacman_db = true,
                    },
                },
                packages = {
                    extra = {
                        aur_lua = { "yay-bin" },
                    },
                },
            })
            harness.assert_equal(valid_errors, nil)
            harness.assert_equal(type(valid_result.backends.aur_lua.install), "function")
            harness.assert_equal(valid_result.backends.aur_lua.as_user, "builder")

            local bad_result, bad_errors = config_module.validate({
                backends = {
                    mixed = {
                        list_cmd = { "tool", "list" },
                        list = function()
                            return {}
                        end,
                        install_cmd = { "tool", "install", "{pkg}" },
                        install = function()
                            return true
                        end,
                        remove_cmd = { "tool", "remove", "{pkg}" },
                        remove = function()
                            return true
                        end,
                        as_user = "-baduser",
                    },
                    missing_install = {},
                },
            })
            harness.assert_equal(bad_result, nil)
            harness.assert_list_contains_substring(bad_errors, "cannot specify both `list_cmd` and `list`")
            harness.assert_list_contains_substring(bad_errors, "cannot specify both `install_cmd` and `install`")
            harness.assert_list_contains_substring(bad_errors, "cannot specify both `remove_cmd` and `remove`")
            harness.assert_list_contains_substring(bad_errors, "invalid user name `-baduser`")
            harness.assert_list_contains_substring(bad_errors, "or define `install` function")
        end,
    },
}

return function()
    return harness.run_suite("config", test_cases)
end
