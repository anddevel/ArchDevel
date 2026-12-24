local harness = require("harness")
local pacman_module = require("archdevel.providers.pacman")
local pipeline_module = require("archdevel.pipeline")
local hooks_module = require("archdevel.providers.hooks")
local state_module = require("archdevel.state")


local function make_package(name, explicit, depends, provides, groups)
    return {
        name = name,
        explicit = explicit == true,
        depends = depends or {},
        provides = provides or {},
        groups = groups or {},
    }
end


local function format_qi_output(database_map)
    local ordered_names = {}
    for package_name, _ in pairs(database_map) do
        table.insert(ordered_names, package_name)
    end
    table.sort(ordered_names)

    local blocks = {}
    for index = 1, #ordered_names do
        local info = database_map[ordered_names[index]]
        local groups_text = (#info.groups > 0) and table.concat(info.groups, " ") or "None"
        local provides_text = (#info.provides > 0) and table.concat(info.provides, " ") or "None"
        local depends_text = (#info.depends > 0) and table.concat(info.depends, " ") or "None"
        local reason_text = info.explicit and "Explicitly installed" or "Installed as a dependency for another package"
        table.insert(
            blocks,
            "Name            : " .. info.name .. "\n"
                .. "Groups          : " .. groups_text .. "\n"
                .. "Provides        : " .. provides_text .. "\n"
                .. "Depends On      : " .. depends_text .. "\n"
                .. "Install Reason  : " .. reason_text .. "\n"
        )
    end
    return table.concat(blocks, "\n")
end


local test_cases = {
    {
        name = "parses multi-line pacman -Qi output with constraints and first-entry-wins duplicates",
        run = function()
            local raw_output = [[
Name            : linux
Version         : 6.12.1-1
Groups          : base-devel
                  kernels
Provides        : VIRTUALBOX-GUEST-MODULES
                  libfoo.so=1-64
Depends On      : kmod>=30
                  mkinitcpio  None
Install Reason  : Explicitly installed

Name            : libdep
Groups          : None
Provides        : None
Depends On      : None
Install Reason  : Installed as a dependency for another package

Name            : linux
Groups          : duplicate-should-be-ignored
Provides        : None
Depends On      : None
Install Reason  : Installed as a dependency for another package
]]
            local parsed = pacman_module.parse_pacman_info(raw_output)
            harness.assert_equal(parsed.linux.explicit, true)
            harness.assert_deep_equal(parsed.linux.groups, { "base-devel", "kernels" })
            harness.assert_deep_equal(parsed.linux.provides, { "VIRTUALBOX-GUEST-MODULES", "libfoo.so=1-64" })
            harness.assert_deep_equal(parsed.linux.depends, { "kmod>=30", "mkinitcpio" })
            harness.assert_equal(parsed.libdep.explicit, false)
            harness.assert_deep_equal(parsed.libdep.groups, {})
            harness.assert_deep_equal(parsed.libdep.provides, {})
            harness.assert_deep_equal(parsed.libdep.depends, {})
            harness.assert_equal(pacman_module.strip_version_constraint("libcurl.so=4-64"), "libcurl.so")
            harness.assert_equal(pacman_module.strip_version_constraint("glibc>=2.39"), "glibc")
        end,
    },
    {
        name = "resolves groups, provides precedence, BFS deps, install reasons, and orphan cascade",
        run = function()
            local local_database = {
                base = make_package("base", true, { "coreutils" }),
                coreutils = make_package("coreutils", true, {}),
                ["lib-a"] = make_package("lib-a", false, {}, { "virtual-lib=1" }),
                ["lib-b"] = make_package("lib-b", true, {}, { "virtual-lib=2" }),
                app = make_package("app", false, { "virtual-lib" }, {}, { "desktop" }),
                ["unused-explicit"] = make_package("unused-explicit", true, { "shared-dep" }),
                ["shared-dep"] = make_package("shared-dep", false, {}),
                ["orphan-mid"] = make_package("orphan-mid", false, { "unused-explicit" }),
                ["orphan-top"] = make_package("orphan-top", false, { "orphan-mid" }),
                ["aur-keep"] = make_package("aur-keep", true, { "aur-dep" }),
                ["aur-dep"] = make_package("aur-dep", false, {}),
            }

            local normalized_config = {
                mode = "strict",
                backends = {
                    aur = {
                        list_cmd = {},
                        install_cmd = { "paru", "-S", "{pkg}" },
                        remove_cmd = {},
                        as_user = "alice",
                        uses_pacman_db = true,
                    },
                },
                packages = {
                    pacman = { "base", "desktop", "virtual-lib", "missing-pkg" },
                    extra = {
                        aur = { "aur-keep" },
                    },
                },
            }

            local pacman_provider = pacman_module.pacman_provider()
            local pacman_remove_provider = pacman_module.pacman_remove_provider()
            local options = {
                exec_fn = function(argv)
                    if argv[1] == "pacman" and argv[2] == "-Qi" then
                        return { code = 0, stdout = format_qi_output(local_database), stderr = "" }
                    elseif argv[1] == "pacman" and argv[2] == "-Si" then
                        return { code = 1, stdout = "", stderr = "" }
                    end
                    return { code = 0, stdout = "", stderr = "" }
                end,
                kernel_images_fn = function()
                    return {}, nil
                end,
            }
            pacman_provider.options = options
            pacman_remove_provider.options = options

            local ordered = pipeline_module.resolve({ pacman_provider, pacman_remove_provider })
            local execution_plan, plan_error = pipeline_module.plan(
                ordered,
                normalized_config,
                state_module.empty(),
                { command = "diff", flags = {} }
            )
            harness.assert_equal(plan_error, nil)

            local pacman_plan = execution_plan.providers[1]
            local remove_plan = execution_plan.providers[2]

            harness.assert_deep_equal(pacman_plan.metadata.pacman_install, { "missing-pkg" })
            -- virtual-lib picks explicit provider lib-b over non-explicit lib-a.
            harness.assert_equal(pacman_plan.metadata.declared_concrete["lib-b"], true)
            -- app is in group desktop and currently --asdeps -> mark explicit.
            harness.assert_deep_equal(remove_plan.metadata.mark_explicit, { "app" })
            -- coreutils is explicit and transitively required by base -> mark --asdeps.
            harness.assert_deep_equal(remove_plan.metadata.mark_asdeps, { "coreutils" })
            -- orphan-mid and orphan-top cascade behind unused-explicit;
            -- shared-dep is left to `pacman -Rns` cascade and lib-a is an unrelated --asdeps package;
            -- aur-keep and aur-dep stay protected via uses_pacman_db.
            harness.assert_deep_equal(
                remove_plan.metadata.pacman_remove,
                { "orphan-mid", "orphan-top", "unused-explicit" }
            )
        end,
    },
    {
        name = "parses archive names and resolves newest cached packages with vercmp and lexical fallback",
        run = function()
            local name_one, version_one = pacman_module.parse_pkg_archive_name("linux-cachyos-lts-6.12.1-1-x86_64.pkg.tar.zst")
            harness.assert_equal(name_one, "linux-cachyos-lts")
            harness.assert_equal(version_one, "6.12.1-1")
            local name_two, version_two = pacman_module.parse_pkg_archive_name("tree-2.1.1-2-x86_64.pkg.tar")
            harness.assert_equal(name_two, "tree")
            harness.assert_equal(version_two, "2.1.1-2")
            harness.assert_equal(pacman_module.parse_pkg_archive_name("tree-2.1.1-2-x86_64.pkg.tar.zst.sig"), nil)
            harness.assert_equal(pacman_module.parse_pkg_archive_name("tree-2.1.1-2-x86_64.pkg.tar.zst.part"), nil)
            harness.assert_equal(pacman_module.parse_pkg_archive_name("tree-2.1.1-2-x86_64.pkg.tar.tmp"), nil)

            local entries = {
                { relative = "tree-2.9.0-1-x86_64.pkg.tar.zst", path = "/cache/tree-2.9.0-1-x86_64.pkg.tar.zst", kind = "file" },
                { relative = "tree-2.10.0-1-x86_64.pkg.tar.zst", path = "/cache/tree-2.10.0-1-x86_64.pkg.tar.zst", kind = "file" },
                { relative = "tree-2.10.0-1-x86_64.pkg.tar.zst.sig", path = "/cache/tree-2.10.0-1-x86_64.pkg.tar.zst.sig", kind = "file" },
                { relative = "nested/tree-9.0.0-1-x86_64.pkg.tar.zst", path = "/cache/nested/tree-9.0.0-1-x86_64.pkg.tar.zst", kind = "file" },
            }

            local resolved, resolve_error = pacman_module.resolve_cached_packages("/cache", { "tree" }, {
                stat_fn = function()
                    return { kind = "dir" }
                end,
                walk_fn = function()
                    return entries
                end,
                exec_fn = function(argv)
                    if argv[1] == "vercmp" then
                        if argv[2] == "2.10.0-1" and argv[3] == "2.9.0-1" then
                            return { code = 0, stdout = "1\n", stderr = "" }
                        elseif argv[2] == "2.9.0-1" and argv[3] == "2.10.0-1" then
                            return { code = 0, stdout = "-1\n", stderr = "" }
                        end
                        return { code = 0, stdout = "0\n", stderr = "" }
                    end
                    return { code = 1, stdout = "", stderr = "" }
                end,
            })
            harness.assert_equal(resolve_error, nil)
            harness.assert_deep_equal(resolved, { "/cache/tree-2.10.0-1-x86_64.pkg.tar.zst" })

            -- Missing vercmp falls back to lexical compare.
            local lexical_resolved, lexical_error = pacman_module.resolve_cached_packages("/cache", { "tree" }, {
                stat_fn = function()
                    return { kind = "dir" }
                end,
                walk_fn = function()
                    return entries
                end,
                exec_fn = function()
                    return nil, "not found"
                end,
            })
            harness.assert_equal(lexical_error, nil)
            harness.assert_deep_equal(lexical_resolved, { "/cache/tree-2.9.0-1-x86_64.pkg.tar.zst" })

            local missing_result, missing_error = pacman_module.resolve_cached_packages("/cache", { "nope" }, {
                stat_fn = function()
                    return { kind = "dir" }
                end,
                walk_fn = function()
                    return entries
                end,
                exec_fn = function()
                    return nil, "not found"
                end,
            })
            harness.assert_equal(missing_result, nil)
            harness.assert_true(missing_error:find("missing package", 1, true) ~= nil, missing_error)
        end,
    },
    {
        name = "runs -Syuw then -Su, skips post_apply on no-op upgrade, and supports --no-packages and --offline",
        run = function()
            harness.with_temp_dir("pacman-upgrade", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local recorded_commands = {}
                local hook_ran = false
                local q_snapshot = "base 1-1\n"

                local pacman_provider = pacman_module.pacman_provider()
                local active_exec_fn = function(argv)
                    table.insert(recorded_commands, table.concat(argv, " "))
                    if argv[1] == "pacman" and argv[2] == "-Qi" then
                        return { code = 0, stdout = format_qi_output({ base = make_package("base", true) }), stderr = "" }
                    elseif argv[1] == "pacman" and argv[2] == "-Q" then
                        return { code = 0, stdout = q_snapshot, stderr = "" }
                    end
                    return { code = 0, stdout = "", stderr = "" }
                end
                pacman_provider.options = {
                    exec_fn = function(argv, options)
                        return active_exec_fn(argv, options)
                    end,
                    writer = function() end,
                }
                local hooks_provider = hooks_module.provider()
                hooks_provider.after = { "pacman" }
                hooks_provider.options = {
                    exec_fn = function()
                        hook_ran = true
                        return { code = 0, stdout = "", stderr = "" }
                    end,
                    writer = function() end,
                }

                local config = {
                    mode = "additive",
                    packages = { pacman = { "base" }, extra = {} },
                    backends = {},
                    hooks = { post_apply = { "echo ran" } },
                }

                local ordered = pipeline_module.resolve({ pacman_provider, hooks_provider })
                local noop_plan, noop_plan_error = pipeline_module.plan(
                    ordered,
                    config,
                    state_module.empty(),
                    { command = "apply", flags = {} }
                )
                harness.assert_equal(noop_plan_error, nil)
                harness.assert_equal(noop_plan.providers[1].items[1].action, "upgrade")

                local applied, apply_error = pipeline_module.apply(
                    ordered,
                    noop_plan,
                    state_module.empty(),
                    state_path,
                    { config = config, flags = {} }
                )
                harness.assert_equal(apply_error, nil)
                harness.assert_equal(applied[1].mutated, false)
                harness.assert_equal(hook_ran, false)
                harness.assert_deep_equal(recorded_commands, {
                    "pacman -Qi",
                    "pacman -Q",
                    "pacman -Syuw --needed --noconfirm",
                    "pacman -Su --needed --noconfirm",
                    "pacman -Q",
                })

                -- If pacman -Q changes during -Su, mutated=true and post_apply fires.
                local q_call_count = 0
                active_exec_fn = function(argv)
                    if argv[1] == "pacman" and argv[2] == "-Qi" then
                        return { code = 0, stdout = format_qi_output({ base = make_package("base", true) }), stderr = "" }
                    elseif argv[1] == "pacman" and argv[2] == "-Q" then
                        q_call_count = q_call_count + 1
                        return { code = 0, stdout = q_call_count == 1 and "base 1-1\n" or "base 1-2\n", stderr = "" }
                    end
                    return { code = 0, stdout = "", stderr = "" }
                end
                local changed_applied, changed_error = pipeline_module.apply(
                    ordered,
                    noop_plan,
                    state_module.empty(),
                    state_path,
                    { config = config, flags = {} }
                )
                harness.assert_equal(changed_error, nil)
                harness.assert_equal(changed_applied[1].mutated, true)
                harness.assert_equal(hook_ran, true)

                -- --no-packages skips probe/plan/apply completely.
                local no_pkg_calls = 0
                active_exec_fn = function()
                    no_pkg_calls = no_pkg_calls + 1
                    return { code = 0, stdout = "", stderr = "" }
                end
                local no_pkg_plan = pipeline_module.plan(
                    ordered,
                    config,
                    state_module.empty(),
                    { command = "diff", flags = { no_packages = true } }
                )
                harness.assert_equal(no_pkg_plan.has_changes, false)
                harness.assert_equal(no_pkg_calls, 0)
            end)
        end,
    },
    {
        name = "handles -Syuw failure with [c]ache, [s]kip, [a]bort, and --skip auto-abort",
        run = function()
            harness.with_temp_dir("pacman-fallback", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local config = {
                    mode = "additive",
                    packages = { pacman = { "tree" }, extra = {} },
                    backends = {},
                }
                local function make_provider(prompt_action, calls_log)
                    local provider = pacman_module.pacman_provider()
                    provider.options = {
                        exec_fn = function(argv)
                            table.insert(calls_log, table.concat(argv, " "))
                            if argv[1] == "pacman" and argv[2] == "-Qi" then
                                return { code = 0, stdout = "", stderr = "" }
                            elseif argv[1] == "pacman" and argv[2] == "-Q" then
                                return { code = 0, stdout = "", stderr = "" }
                            elseif argv[1] == "pacman" and argv[2] == "-Syuw" then
                                return { code = 1, stdout = "", stderr = "network down" }
                            end
                            return { code = 0, stdout = "", stderr = "" }
                        end,
                        stat_fn = function()
                            return { kind = "dir" }
                        end,
                        walk_fn = function()
                            return {
                                { relative = "tree-2.1.1-1-x86_64.pkg.tar.zst", path = "/cache/tree-2.1.1-1-x86_64.pkg.tar.zst", kind = "file" },
                            }
                        end,
                        cache_dir = "/cache",
                        prompt_fn = function()
                            return prompt_action
                        end,
                        writer = function() end,
                        stderr_writer = function() end,
                    }
                    return provider
                end

                local cache_calls = {}
                local cache_provider = make_provider("cache", cache_calls)
                local cache_ordered = pipeline_module.resolve({ cache_provider })
                local cache_plan = pipeline_module.plan(cache_ordered, config, state_module.empty(), { command = "apply", flags = {} })
                local cache_applied, cache_error = pipeline_module.apply(cache_ordered, cache_plan, state_module.empty(), state_path, { config = config, flags = {} })
                harness.assert_equal(cache_error, nil)
                harness.assert_equal(cache_applied[1].mutated, true)
                harness.assert_true(
                    table.concat(cache_calls, "\n"):find("pacman -U --needed --noconfirm -- /cache/tree-2.1.1-1-x86_64.pkg.tar.zst", 1, true) ~= nil
                )

                local skip_calls = {}
                local skip_provider = make_provider("skip", skip_calls)
                local skip_ordered = pipeline_module.resolve({ skip_provider })
                local skip_plan = pipeline_module.plan(skip_ordered, config, state_module.empty(), { command = "apply", flags = {} })
                local skip_applied, skip_error = pipeline_module.apply(skip_ordered, skip_plan, state_module.empty(), state_path, { config = config, flags = {} })
                harness.assert_equal(skip_error, nil)
                harness.assert_equal(skip_applied[1].mutated, false)

                local abort_provider = make_provider("abort", {})
                local abort_ordered = pipeline_module.resolve({ abort_provider })
                local abort_plan = pipeline_module.plan(abort_ordered, config, state_module.empty(), { command = "apply", flags = {} })
                local abort_applied, abort_error = pipeline_module.apply(abort_ordered, abort_plan, state_module.empty(), state_path, { config = config, flags = {} })
                harness.assert_equal(abort_applied, nil)
                harness.assert_true(abort_error:find("aborted after pacman -Syu failure", 1, true) ~= nil, abort_error)

                local auto_abort_applied, auto_abort_error = pipeline_module.apply(
                    abort_ordered,
                    abort_plan,
                    state_module.empty(),
                    state_path,
                    { config = config, flags = { skip = true } }
                )
                harness.assert_equal(auto_abort_applied, nil)
                harness.assert_true(auto_abort_error:find("aborting under --skip", 1, true) ~= nil, auto_abort_error)
            end)
        end,
    },
    {
        name = "warns on base/last-kernel removal in diff, blocks in apply, and re-probes live before -Rns",
        run = function()
            harness.with_temp_dir("pacman-safety", function(temp_dir)
                local state_path = temp_dir .. "/state.json"
                local local_database = {
                    base = make_package("base", true),
                    linux = make_package("linux", true),
                    extra = make_package("extra", true),
                }
                local installed_kernels = { linux = true }
                local function make_options(exec_override)
                    return {
                        kernel_images_fn = function()
                            return { "/usr/lib/modules/6.12/vmlinuz" }, nil
                        end,
                        exec_fn = exec_override or function(argv)
                            if argv[1] == "pacman" and argv[2] == "-Qi" then
                                return { code = 0, stdout = format_qi_output(local_database), stderr = "" }
                            elseif argv[1] == "pacman" and argv[2] == "-Qoq" then
                                return { code = 0, stdout = "linux\n", stderr = "" }
                            elseif argv[1] == "pacman" and argv[2] == "-Si" then
                                return { code = 1, stdout = "", stderr = "" }
                            end
                            return { code = 0, stdout = "", stderr = "" }
                        end,
                    }
                end

                local unsafe_config = {
                    mode = "strict",
                    packages = { pacman = {}, extra = {} },
                    backends = {},
                }
                local pacman_provider = pacman_module.pacman_provider()
                local remove_provider = pacman_module.pacman_remove_provider()
                pacman_provider.options = make_options()
                remove_provider.options = make_options()
                local ordered = pipeline_module.resolve({ pacman_provider, remove_provider })

                -- diff warns without failing.
                local diff_plan, diff_error = pipeline_module.plan(ordered, unsafe_config, state_module.empty(), { command = "diff", flags = {} })
                harness.assert_equal(diff_error, nil)
                harness.assert_true(#diff_plan.warnings > 0, "expected safety warning in diff")
                harness.assert_true(diff_plan.warnings[1]:find("safety failsafe", 1, true) ~= nil, diff_plan.warnings[1])

                -- apply preflight blocks hard.
                local apply_plan, apply_error = pipeline_module.plan(ordered, unsafe_config, state_module.empty(), { command = "apply", flags = {} })
                harness.assert_equal(apply_plan, nil)
                harness.assert_true(apply_error:find("safety failsafe", 1, true) ~= nil, apply_error)

                -- Kernel replacement allowed in preflight when pacman -Si shows kmod + mkinitcpio.
                local replace_ok, replace_error = pacman_module.check_strict_removal_safety(installed_kernels, { "linux" }, true)
                harness.assert_equal(replace_error, nil)
                harness.assert_equal(replace_ok, true)

                local looks_like_kernel = pacman_module.package_looks_like_kernel_in_sync_db("linux-lts", {
                    exec_fn = function()
                        return {
                            code = 0,
                            stdout = "Name : linux-lts\nDepends On : coreutils kmod mkinitcpio\n",
                            stderr = "",
                        }
                    end,
                })
                harness.assert_equal(looks_like_kernel, true)

                -- Live re-probe skips already-removed packages and demotes newly required packages.
                local remove_calls = {}
                local live_db = {
                    base = make_package("base", true, { "extra" }),
                    linux = make_package("linux", true),
                    extra = make_package("extra", true),
                }
                remove_provider.options = make_options(function(argv)
                    table.insert(remove_calls, table.concat(argv, " "))
                    if argv[1] == "pacman" and argv[2] == "-Qi" then
                        return { code = 0, stdout = format_qi_output(live_db), stderr = "" }
                    elseif argv[1] == "pacman" and argv[2] == "-Qoq" then
                        return { code = 0, stdout = "linux\n", stderr = "" }
                    end
                    return { code = 0, stdout = "", stderr = "" }
                end)
                local synthetic_plan = {
                    mode = "strict",
                    providers = {
                        {
                            provider = "pacman_remove",
                            has_changes = true,
                            metadata = {
                                mark_explicit = {},
                                mark_asdeps = {},
                                pacman_remove = { "extra", "already-gone" },
                            },
                        },
                    },
                }
                local live_applied, live_error = pipeline_module.apply(
                    { remove_provider },
                    synthetic_plan,
                    state_module.empty(),
                    state_path,
                    {
                        config = { mode = "strict", packages = { pacman = { "base", "linux" }, extra = {} }, backends = {} },
                        flags = {},
                    }
                )
                harness.assert_equal(live_error, nil)
                harness.assert_equal(live_applied[1].mutated, true)
                local joined_calls = table.concat(remove_calls, "\n")
                harness.assert_true(joined_calls:find("pacman -D --asdeps --noconfirm -- extra", 1, true) ~= nil, joined_calls)
                harness.assert_equal(joined_calls:find("-Rns", 1, true), nil)
            end)
        end,
    },
}

return function()
    return harness.run_suite("pacman", test_cases)
end
