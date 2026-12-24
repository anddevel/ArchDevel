local harness = require("harness")
local backends_module = require("archdevel.providers.backends")
local pacman_module = require("archdevel.providers.pacman")
local pipeline_module = require("archdevel.pipeline")
local state_module = require("archdevel.state")


local test_cases = {
    {
        name = "expands {pkg} literally (including %) and splices {pkgs} batch templates",
        run = function()
            local single_expanded = backends_module.expand_command_template(
                { "tool", "install", "pkg={pkg}" },
                { "alpha%1", "beta" }
            )
            harness.assert_deep_equal(single_expanded, {
                { "tool", "install", "pkg=alpha%1" },
                { "tool", "install", "pkg=beta" },
            })

            local batch_expanded = backends_module.expand_command_template(
                { "paru", "-S", "--needed", "--", "{pkgs}" },
                { "foo-bin", "bar-git" }
            )
            harness.assert_deep_equal(batch_expanded, {
                { "paru", "-S", "--needed", "--", "foo-bin", "bar-git" },
            })

            harness.assert_deep_equal(
                backends_module.expand_command_template({ "tool", "{pkg}" }, {}),
                {}
            )
        end,
    },
    {
        name = "resolves as_user boolean, explicit username string, and false",
        run = function()
            local config = {
                users = {
                    { name = "alice" },
                    { name = "bob" },
                },
            }
            harness.assert_equal(backends_module.resolve_as_user({ as_user = false }, config), nil)
            harness.assert_equal(backends_module.resolve_as_user({ as_user = true }, config), "alice")
            harness.assert_equal(backends_module.resolve_as_user({ as_user = "builder" }, config), "builder")
        end,
    },
    {
        name = "runs Lua callback backends with ctx.flags.offline, ctx.as_user, and ctx.exec",
        run = function()
            harness.with_temp_dir("backends-lua", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local installed_state = { "old-aur" }
                local seen_offline_flags = {}
                local seen_as_user_values = {}
                local exec_records = {}

                local config = {
                    mode = "strict",
                    users = { { name = "alice" } },
                    backends = {
                        aur_lua = {
                            list_cmd = {},
                            install_cmd = {},
                            remove_cmd = {},
                            list = function(context)
                                table.insert(seen_offline_flags, context.flags.offline)
                                table.insert(seen_as_user_values, context.as_user)
                                context.exec({ "echo", "list" }, { capture = true })
                                return installed_state
                            end,
                            install = function(package_names, context)
                                table.insert(seen_offline_flags, context.flags.offline)
                                context.exec({ "makepkg", "-si", table.concat(package_names, ",") })
                                for index = 1, #package_names do
                                    table.insert(installed_state, package_names[index])
                                end
                                return true
                            end,
                            remove = function(package_names, context)
                                context.exec({ "pacman", "-Rns", table.concat(package_names, ",") })
                                return true
                            end,
                            as_user = "builder",
                            uses_pacman_db = false,
                        },
                    },
                    packages = {
                        pacman = {},
                        extra = {
                            aur_lua = { "new-aur" },
                        },
                    },
                }

                local backends_provider = backends_module.backends_provider()
                local backends_remove_provider = backends_module.backends_remove_provider()
                local injected_options = {
                    user_info_fn = function(username)
                        return { name = username, uid = 1001, gid = 1001, home = "/home/" .. username }
                    end,
                    is_root_fn = function()
                        return true
                    end,
                    exec_fn = function(argv, options)
                        table.insert(exec_records, { argv = argv, as_user = options and options.as_user })
                        return { code = 0, stdout = "", stderr = "" }
                    end,
                }
                backends_provider.options = injected_options
                backends_remove_provider.options = injected_options

                local ordered = pipeline_module.resolve({ backends_provider, backends_remove_provider })
                local execution_plan, plan_error = pipeline_module.plan(
                    ordered,
                    config,
                    state_module.empty(),
                    { command = "apply", flags = { offline = true } }
                )
                harness.assert_equal(plan_error, nil)
                harness.assert_equal(execution_plan.providers[1].items[1].action, "install")
                harness.assert_equal(execution_plan.providers[1].items[1].target, "aur_lua:new-aur")
                harness.assert_equal(execution_plan.providers[2].items[1].action, "remove")
                harness.assert_equal(execution_plan.providers[2].items[1].target, "aur_lua:old-aur")

                local applied, apply_error = pipeline_module.apply(
                    ordered,
                    execution_plan,
                    state_module.empty(),
                    state_path,
                    { config = config, flags = { offline = true } }
                )
                harness.assert_equal(apply_error, nil)
                harness.assert_equal(#applied, 2)
                harness.assert_deep_equal(seen_offline_flags, { true, true })
                harness.assert_deep_equal(seen_as_user_values, { "builder" })
                harness.assert_equal(exec_records[1].as_user, "builder")
                harness.assert_equal(exec_records[2].as_user, "builder")
                harness.assert_equal(exec_records[3].as_user, "builder")
            end)
        end,
    },
    {
        name = "warns gracefully when backend binary or as_user is missing or non-root diff runs",
        run = function()
            local config = {
                mode = "additive",
                users = { { name = "alice" } },
                backends = {
                    missing_bin = {
                        list_cmd = { "no-such-helper", "list" },
                        install_cmd = { "no-such-helper", "install", "{pkg}" },
                        remove_cmd = {},
                        as_user = false,
                        uses_pacman_db = false,
                    },
                    missing_user = {
                        list_cmd = { "paru", "-Qqm" },
                        install_cmd = { "paru", "-S", "{pkg}" },
                        remove_cmd = {},
                        as_user = true,
                        uses_pacman_db = false,
                    },
                    nonroot_user = {
                        list_cmd = { "paru", "-Qqm" },
                        install_cmd = { "paru", "-S", "{pkg}" },
                        remove_cmd = {},
                        as_user = "bob",
                        uses_pacman_db = false,
                    },
                },
                packages = {
                    pacman = {},
                    extra = {
                        missing_bin = { "one" },
                        missing_user = { "two" },
                        nonroot_user = { "three" },
                    },
                },
            }

            local backends_provider = backends_module.backends_provider()
            backends_provider.options = {
                is_root_fn = function()
                    return false
                end,
                user_info_fn = function(username)
                    if username == "bob" then
                        return { name = "bob", uid = 1002, gid = 1002, home = "/home/bob" }
                    end
                    return nil
                end,
                exec_fn = function(argv)
                    if argv[1] == "no-such-helper" then
                        return nil, "No such file or directory"
                    end
                    return { code = 1, stdout = "", stderr = "runuser: may not be used by non-root users" }
                end,
            }

            local ordered = pipeline_module.resolve({ backends_provider })
            local execution_plan, plan_error = pipeline_module.plan(
                ordered,
                config,
                state_module.empty(),
                { command = "diff", flags = {} }
            )
            harness.assert_equal(plan_error, nil)
            harness.assert_equal(#execution_plan.warnings, 3)
            harness.assert_true(execution_plan.warnings[1]:find("not found", 1, true) ~= nil)
            harness.assert_true(execution_plan.warnings[2]:find("does not exist yet", 1, true) ~= nil)
            harness.assert_true(execution_plan.warnings[3]:find("re-run diff with sudo", 1, true) ~= nil)
        end,
    },
    {
        name = "coordinates uses_pacman_db backends with pacman direct DB lookup and strict protection",
        run = function()
            local local_database = {
                ["aur-direct"] = { name = "aur-direct", explicit = true, depends = {}, provides = {}, groups = {} },
                ["aur-req"] = { name = "aur-req", explicit = false, depends = {}, provides = {}, groups = {} },
                ["aur-drop"] = { name = "aur-drop", explicit = true, depends = {}, provides = {}, groups = {} },
                app = { name = "app", explicit = true, depends = { "aur-req" }, provides = {}, groups = {} },
            }
            local config = {
                mode = "strict",
                users = {},
                backends = {
                    direct_aur = {
                        list_cmd = {},
                        install_cmd = { "paru", "-S", "{pkg}" },
                        remove_cmd = {},
                        as_user = false,
                        uses_pacman_db = true,
                    },
                    listed_aur = {
                        list_cmd = { "paru", "-Qqm" },
                        install_cmd = { "paru", "-S", "{pkg}" },
                        remove_cmd = { "paru", "-Rns", "{pkg}" },
                        as_user = false,
                        uses_pacman_db = true,
                    },
                },
                packages = {
                    pacman = { "app" },
                    extra = {
                        direct_aur = { "aur-direct", "aur-missing" },
                        listed_aur = {},
                    },
                },
            }

            local pacman_provider = pacman_module.pacman_provider()
            local backends_provider = backends_module.backends_provider()
            local backends_remove_provider = backends_module.backends_remove_provider()
            local pacman_remove_provider = pacman_module.pacman_remove_provider()

            local exec_fn = function(argv)
                if argv[1] == "pacman" and argv[2] == "-Qi" then
                    return {
                        code = 0,
                        stdout = "Name : app\nDepends On : aur-req\nInstall Reason : Explicitly installed\n\n"
                            .. "Name : aur-direct\nDepends On : None\nInstall Reason : Explicitly installed\n\n"
                            .. "Name : aur-req\nDepends On : None\nInstall Reason : Installed as a dependency\n\n"
                            .. "Name : aur-drop\nDepends On : None\nInstall Reason : Explicitly installed\n",
                        stderr = "",
                    }
                elseif argv[1] == "paru" and argv[2] == "-Qqm" then
                    return { code = 0, stdout = "aur-req\naur-drop\n", stderr = "" }
                end
                return { code = 0, stdout = "", stderr = "" }
            end
            pacman_provider.options = { exec_fn = exec_fn }
            backends_provider.options = { exec_fn = exec_fn }
            backends_remove_provider.options = { exec_fn = exec_fn }
            pacman_remove_provider.options = {
                exec_fn = exec_fn,
                kernel_images_fn = function()
                    return {}, nil
                end,
            }

            local ordered = pipeline_module.resolve({
                pacman_provider,
                backends_provider,
                backends_remove_provider,
                pacman_remove_provider,
            })
            local execution_plan, plan_error = pipeline_module.plan(
                ordered,
                config,
                state_module.empty(),
                { command = "diff", flags = {} }
            )
            harness.assert_equal(plan_error, nil)

            local by_name = {}
            for index = 1, #execution_plan.providers do
                by_name[execution_plan.providers[index].provider] = execution_plan.providers[index]
            end

            -- direct_aur detects aur-direct is already installed via pacman DB, only plans aur-missing.
            harness.assert_deep_equal(by_name.backends.metadata.install_by_backend.direct_aur, { "aur-missing" })
            -- listed_aur protects aur-req (required by app) and removes only aur-drop.
            harness.assert_deep_equal(by_name.backends_remove.metadata.remove_by_backend.listed_aur, { "aur-drop" })
            -- pacman_remove skips aur-drop because backends_remove already handles it.
            harness.assert_deep_equal(by_name.pacman_remove.metadata.pacman_remove, {})
            -- unused local variable guard
            harness.assert_equal(local_database.app.name, "app")
        end,
    },
}

return function()
    return harness.run_suite("backends", test_cases)
end
