local harness = require("harness")
local starter_module = require("archdevel.starter")
local config_module = require("archdevel.config")


local function build_mock_environment(overrides)
    local config_overrides = overrides or {}
    local files_by_path = config_overrides.files or {}
    local stats_by_path = config_overrides.stats or {}
    local env_by_name = config_overrides.env or {}
    local recorded_commands = {}
    local stdout_chunks = {}
    local stderr_chunks = {}

    local mock_options = {
        exec_fn = function(command_argv, exec_options)
            table.insert(recorded_commands, {
                argv = command_argv,
                options = exec_options,
            })
            if config_overrides.exec_handler ~= nil then
                return config_overrides.exec_handler(command_argv, exec_options)
            end
            return { code = 0, stdout = "", stderr = "" }, nil
        end,
        read_fn = function(file_path)
            local content = files_by_path[file_path]
            if content == nil then
                return nil, "No such file or directory"
            end
            return content, nil
        end,
        stat_fn = function(file_path, _follow_symlinks)
            return stats_by_path[file_path], nil
        end,
        write_atomic_fn = function(file_path, content_bytes, write_options)
            if config_overrides.write_handler ~= nil then
                return config_overrides.write_handler(file_path, content_bytes, write_options)
            end
            files_by_path[file_path] = content_bytes
            stats_by_path[file_path] = { kind = "file", mode = 0x1A4 }
            return true, nil
        end,
        env_getter = function(variable_name)
            return env_by_name[variable_name]
        end,
        stdout_writer = function(message_text)
            table.insert(stdout_chunks, message_text)
        end,
        stderr_writer = function(message_text)
            table.insert(stderr_chunks, message_text)
        end,
    }

    return {
        options = mock_options,
        files = files_by_path,
        stats = stats_by_path,
        commands = recorded_commands,
        stdout = function()
            return table.concat(stdout_chunks)
        end,
        stderr = function()
            return table.concat(stderr_chunks)
        end,
    }
end


local function extract_flag_for_command(recorded_commands, binary_name)
    for command_index = 1, #recorded_commands do
        local command_entry = recorded_commands[command_index]
        if command_entry.argv[1] == binary_name then
            return command_entry.argv
        end
    end
    return nil
end


local test_cases = {
    {
        name = "parse_human_users filters UIDs, shells, and primary group",
        run = function()
            local passwd_text = table.concat({
                "root:x:0:0:root:/root:/bin/bash",
                "svcacct:x:999:999:service:/var/lib/svc:/bin/bash",
                "alice:x:1000:1000:Alice:/home/alice:/bin/fish",
                "bob:x:1001:1001:Bob:/home/bob:/usr/bin/nologin",
                "carol:x:1002:1002:Carol:/home/carol:/bin/false",
                "nobody:x:65534:65534:Nobody:/:/usr/bin/nologin",
            }, "\n")
            local group_text = table.concat({
                "alice:x:1000:alice",
                "wheel:x:998:alice,bob",
                "video:x:986:alice",
                "audio:x:995:alice,carol",
            }, "\n")

            local human_users = starter_module.parse_human_users(passwd_text, group_text)
            harness.assert_equal(#human_users, 1)
            harness.assert_equal(human_users[1].name, "alice")
            harness.assert_equal(human_users[1].shell, "/bin/fish")
            harness.assert_deep_equal(human_users[1].groups, { "audio", "video", "wheel" })
        end,
    },
    {
        name = "detect_aur_helper finds first helper in PATH or defaults to paru",
        run = function()
            local mock_with_yay = build_mock_environment({
                env = { PATH = "/usr/local/bin:/usr/bin" },
                stats = {
                    ["/usr/bin/yay"] = { kind = "file", mode = 0x1ED },
                    ["/usr/bin/pikaur"] = { kind = "file", mode = 0x1ED },
                },
            })
            harness.assert_equal(starter_module.detect_aur_helper(mock_with_yay.options), "yay")

            local mock_empty = build_mock_environment({
                env = { PATH = "/usr/bin" },
                stats = {
                    ["/usr/bin/paru"] = { kind = "file", mode = 0x1A4 },
                },
            })
            harness.assert_equal(starter_module.detect_aur_helper(mock_empty.options), "paru")
        end,
    },
    {
        name = "init generates valid config with AUR backend and round-trips config.load",
        run = function()
            harness.with_temp_dir("starter-ok", function(temp_dir)
                local mock_env = build_mock_environment({
                    env = { PATH = "/mock-bin" },
                    files = {
                        ["/etc/passwd"] = "alice:x:1000:1000:Alice:/home/alice:/bin/bash\n",
                        ["/etc/group"] = "alice:x:1000:alice\nwheel:x:998:alice\n",
                    },
                    exec_handler = function(command_argv)
                        if command_argv[1] == "pacman" and command_argv[2] == "-Qqen" then
                            return { code = 0, stdout = "git\nbase\nvim\ngit\n", stderr = "" }, nil
                        elseif command_argv[1] == "pacman" and command_argv[2] == "-Qqem" then
                            return { code = 0, stdout = "yay-bin\n", stderr = "" }, nil
                        end
                        return { code = 0, stdout = "", stderr = "" }, nil
                    end,
                    write_handler = function(file_path, content_bytes, write_options)
                        return core.write_atomic(file_path, content_bytes, write_options)
                    end,
                })
                mock_env.options.stat_fn = function(file_path, follow_symlinks)
                    if file_path == "/mock-bin/yay" then
                        return { kind = "file", mode = 0x1ED }, nil
                    end
                    return core.stat(file_path, follow_symlinks)
                end

                local exit_code = starter_module.run({ temp_dir }, mock_env.options)
                harness.assert_equal(exit_code, 0)
                harness.assert_equal(mock_env.stderr(), "")
                harness.assert_true(mock_env.stdout():find("archdevel init complete", 1, true) ~= nil)
                harness.assert_true(mock_env.stdout():find("native packages:  3", 1, true) ~= nil)
                harness.assert_true(mock_env.stdout():find("foreign packages: 1", 1, true) ~= nil)

                local loaded_config, validation_errors = config_module.load(temp_dir)
                harness.assert_equal(validation_errors, nil)
                harness.assert_equal(loaded_config.mode, "additive")
                harness.assert_deep_equal(loaded_config.packages.pacman, { "base", "git", "vim" })
                harness.assert_deep_equal(loaded_config.packages.extra.aur, { "yay-bin" })
                harness.assert_equal(loaded_config.backends.aur.install_cmd[1], "yay")
                harness.assert_equal(loaded_config.backends.aur.as_user, true)
                harness.assert_equal(loaded_config.backends.aur.uses_pacman_db, true)
                harness.assert_equal(#loaded_config.users, 1)
                harness.assert_equal(loaded_config.users[1].name, "alice")
                harness.assert_deep_equal(loaded_config.users[1].groups, { "wheel" })
            end)
        end,
    },
    {
        name = "init supports --leaf-only and --with-systemd including display manager routing",
        run = function()
            local seen_pacman_flags = {}
            local mock_env = build_mock_environment({
                env = { PATH = "/usr/bin" },
                files = {
                    ["/etc/passwd"] = "alice:x:1000:1000::/home/alice:/bin/bash\n",
                    ["/etc/group"] = "alice:x:1000:\n",
                },
                exec_handler = function(command_argv)
                    if command_argv[1] == "pacman" then
                        table.insert(seen_pacman_flags, command_argv[2])
                        if command_argv[2] == "-Qqettn" then
                            return { code = 0, stdout = "base\n", stderr = "" }, nil
                        end
                        return { code = 1, stdout = "", stderr = "" }, nil
                    elseif command_argv[1] == "systemctl" then
                        return {
                            code = 0,
                            stdout = table.concat({
                                "NetworkManager.service enabled enabled",
                                "sddm.service enabled enabled",
                                "greetd.service enabled enabled",
                                "getty@.service enabled enabled",
                            }, "\n"),
                            stderr = "",
                        }, nil
                    end
                    return { code = 0, stdout = "", stderr = "" }, nil
                end,
            })

            local exit_code = starter_module.run({ "/out", "--leaf-only", "--with-systemd" }, mock_env.options)
            harness.assert_equal(exit_code, 0)
            harness.assert_deep_equal(seen_pacman_flags, { "-Qqettn", "-Qqettm" })

            local init_text = mock_env.files["/out/init.lua"]
            harness.assert_true(init_text:find('"NetworkManager.service"', 1, true) ~= nil)
            harness.assert_true(init_text:find('"greetd.service"', 1, true) ~= nil)
            harness.assert_true(init_text:find('"sddm.service"', 1, true) ~= nil)
            harness.assert_equal(init_text:find("getty@.service", 1, true), nil)
            harness.assert_true(mock_env.stdout():find("systemd units:    3", 1, true) ~= nil)
            harness.assert_equal(mock_env.files["/out/profiles/packages.lua"]:find("backends", 1, true), nil)
        end,
    },
    {
        name = "init warns gracefully when systemctl fails with --with-systemd",
        run = function()
            local mock_env = build_mock_environment({
                files = {
                    ["/etc/passwd"] = "",
                    ["/etc/group"] = "",
                },
                exec_handler = function(command_argv)
                    if command_argv[1] == "systemctl" then
                        return { code = 1, stdout = "", stderr = "no bus" }, nil
                    end
                    return { code = 0, stdout = "", stderr = "" }, nil
                end,
            })

            local exit_code = starter_module.run({ "/out", "--with-systemd" }, mock_env.options)
            harness.assert_equal(exit_code, 0)
            harness.assert_true(mock_env.stderr():find("warning: systemctl list-unit-files failed", 1, true) ~= nil)
            harness.assert_true(mock_env.stdout():find("systemd units:    0", 1, true) ~= nil)
        end,
    },
    {
        name = "init comments out foreign packages when no human user exists",
        run = function()
            harness.with_temp_dir("starter-nouser", function(temp_dir)
                local mock_env = build_mock_environment({
                    files = {
                        ["/etc/passwd"] = "root:x:0:0::/root:/bin/bash\n",
                        ["/etc/group"] = "root:x:0:\n",
                    },
                    exec_handler = function(command_argv)
                        if command_argv[1] == "pacman" and command_argv[2] == "-Qqen" then
                            return { code = 0, stdout = "base\n", stderr = "" }, nil
                        elseif command_argv[1] == "pacman" and command_argv[2] == "-Qqem" then
                            return { code = 0, stdout = "aur-tool\n", stderr = "" }, nil
                        end
                        return { code = 0, stdout = "", stderr = "" }, nil
                    end,
                    write_handler = function(file_path, content_bytes, write_options)
                        return core.write_atomic(file_path, content_bytes, write_options)
                    end,
                })
                mock_env.options.stat_fn = function(file_path, follow_symlinks)
                    return core.stat(file_path, follow_symlinks)
                end

                local exit_code = starter_module.run({ temp_dir }, mock_env.options)
                harness.assert_equal(exit_code, 0)
                local packages_text = core.read(temp_dir .. "/profiles/packages.lua")
                harness.assert_true(packages_text:find("no human user", 1, true) ~= nil)
                harness.assert_true(packages_text:find('--     "aur-tool"', 1, true) ~= nil)

                local loaded_config, validation_errors = config_module.load(temp_dir)
                harness.assert_equal(validation_errors, nil)
                harness.assert_equal(loaded_config.backends.aur, nil)
                harness.assert_deep_equal(loaded_config.packages.pacman, { "base" })
            end)
        end,
    },
    {
        name = "init refuses overwrite without --force and overwrites with --force",
        run = function()
            local mock_env = build_mock_environment({
                stats = {
                    ["/out"] = { kind = "dir", mode = 0x1ED },
                    ["/out/init.lua"] = { kind = "file", mode = 0x1A4 },
                },
                files = {
                    ["/etc/passwd"] = "",
                    ["/etc/group"] = "",
                },
                exec_handler = function(command_argv)
                    if command_argv[1] == "pacman" then
                        return { code = 0, stdout = "base\n", stderr = "" }, nil
                    end
                    return { code = 0, stdout = "", stderr = "" }, nil
                end,
            })

            local refuse_code = starter_module.run({ "/out" }, mock_env.options)
            harness.assert_equal(refuse_code, 1)
            harness.assert_true(mock_env.stderr():find("--force", 1, true) ~= nil)
            harness.assert_equal(extract_flag_for_command(mock_env.commands, "pacman"), nil)

            local force_code = starter_module.run({ "/out", "--force" }, mock_env.options)
            harness.assert_equal(force_code, 0)
            harness.assert_true(mock_env.files["/out/init.lua"] ~= nil)
        end,
    },
}


return function()
    return harness.run_suite("starter", test_cases)
end
