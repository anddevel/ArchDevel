local harness = require("harness")
local btrfs_apply_module = require("archdevel.btrfs_apply")


local function array_contains(source_array, needle_value)
    for item_index = 1, #source_array do
        if source_array[item_index] == needle_value then
            return true
        end
    end
    return false
end


local function find_command(recorded_commands, first_arg, second_arg, third_arg)
    for command_index = 1, #recorded_commands do
        local argv = recorded_commands[command_index].argv
        if argv[1] == first_arg
            and (second_arg == nil or argv[2] == second_arg)
            and (third_arg == nil or argv[3] == third_arg)
        then
            return command_index, argv
        end
    end
    return nil, nil
end


local function build_mock_environment(overrides)
    local config_overrides = overrides or {}
    local is_root_value = config_overrides.is_root
    if is_root_value == nil then
        is_root_value = true
    end
    local env_by_name = config_overrides.env or {
        PATH = "/usr/bin",
    }
    local files_by_path = config_overrides.files or {
        ["/proc/mounts"] = "/dev/sda2 / btrfs rw,relatime 0 0\n",
        ["/usr/local/bin/archdevel"] = "ELF-BINARY",
    }
    local stats_by_path = config_overrides.stats or {
        ["/usr/bin/btrfs"] = { kind = "file", mode = 0x1ED },
        ["/usr/bin/systemd-nspawn"] = { kind = "file", mode = 0x1ED },
        ["/etc/archdevel-config"] = { kind = "dir", mode = 0x1ED },
        ["/var/cache/pacman/pkg"] = { kind = "dir", mode = 0x1ED },
        ["/proc/self"] = { kind = "symlink", target = "4242" },
    }
    local realpaths_by_path = config_overrides.realpaths or {
        ["/proc/self/exe"] = "/usr/local/bin/archdevel",
        ["/etc/archdevel-config"] = "/etc/archdevel-config",
    }
    local recorded_commands = {}
    local written_files = {}
    local removed_paths = {}
    local stdout_chunks = {}
    local stderr_chunks = {}
    local lock_paths = {}

    local mock_options = {
        is_root_fn = function()
            return is_root_value
        end,
        env_getter = function(variable_name)
            return env_by_name[variable_name]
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
        realpath_fn = function(file_path)
            local resolved_path = realpaths_by_path[file_path]
            if resolved_path == nil then
                return nil, "No such file or directory"
            end
            return resolved_path, nil
        end,
        write_atomic_fn = function(file_path, content_bytes, write_options)
            table.insert(written_files, {
                path = file_path,
                content = content_bytes,
                options = write_options,
            })
            return true, nil
        end,
        remove_fn = function(file_path)
            table.insert(removed_paths, file_path)
            return true, nil
        end,
        with_lock_fn = function(lock_path, callback_fn)
            table.insert(lock_paths, lock_path)
            if config_overrides.lock_error ~= nil then
                return nil, config_overrides.lock_error
            end
            return callback_fn()
        end,
        time_fn = function()
            return config_overrides.timestamp or 1700000000
        end,
        exec_fn = function(command_argv, exec_options)
            table.insert(recorded_commands, {
                argv = command_argv,
                options = exec_options,
            })
            if config_overrides.exec_handler ~= nil then
                return config_overrides.exec_handler(command_argv, exec_options)
            end
            if command_argv[1] == "btrfs" and command_argv[2] == "subvolume" and command_argv[3] == "show" then
                return { code = 0, stdout = "snapshots/tx\n\tSubvolume ID: \t\t257\n", stderr = "" }, nil
            end
            return { code = 0, stdout = "", stderr = "" }, nil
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
        commands = recorded_commands,
        written = written_files,
        removed = removed_paths,
        lock_paths = lock_paths,
        stdout = function()
            return table.concat(stdout_chunks)
        end,
        stderr = function()
            return table.concat(stderr_chunks)
        end,
    }
end


local test_cases = {
    {
        name = "parse_mounts_table and parse_subvolume_id extract expected values",
        run = function()
            local mounts = btrfs_apply_module.parse_mounts_table(
                "/dev/nvme0n1p2 / btrfs rw,relatime 0 0\n/dev/nvme0n1p1 /boot vfat rw 0 0\n"
            )
            harness.assert_equal(mounts["/"], "btrfs")
            harness.assert_equal(mounts["/boot"], "vfat")
            harness.assert_equal(
                btrfs_apply_module.parse_subvolume_id("@snap\n\tName: tx\n\tSubvolume ID: \t\t314\n"),
                "314"
            )
        end,
    },
    {
        name = "preflight rejects non-root, nesting, non-btrfs root, relative state, and missing tools",
        run = function()
            local non_root_mock = build_mock_environment({ is_root = false })
            harness.assert_equal(btrfs_apply_module.run({ "/etc/archdevel-config" }, non_root_mock.options), 1)
            harness.assert_true(non_root_mock.stderr():find("must be run as root", 1, true) ~= nil)

            local nested_mock = build_mock_environment({
                env = { PATH = "/usr/bin", ARCHDEVEL_IN_BTRFS_TRANSACTION = "1" },
            })
            harness.assert_equal(btrfs_apply_module.run({ "/etc/archdevel-config" }, nested_mock.options), 1)
            harness.assert_true(nested_mock.stderr():find("refusing to nest", 1, true) ~= nil)

            local ext4_mock = build_mock_environment({
                files = { ["/proc/mounts"] = "/dev/sda2 / ext4 rw 0 0\n" },
            })
            harness.assert_equal(btrfs_apply_module.run({ "/etc/archdevel-config" }, ext4_mock.options), 1)
            harness.assert_true(ext4_mock.stderr():find("Btrfs", 1, true) ~= nil)

            local rel_state_mock = build_mock_environment()
            harness.assert_equal(
                btrfs_apply_module.run({ "/etc/archdevel-config", "--state", "relative/state.json" }, rel_state_mock.options),
                1
            )
            harness.assert_true(rel_state_mock.stderr():find("absolute path", 1, true) ~= nil)

            local missing_nspawn_mock = build_mock_environment({
                stats = {
                    ["/usr/bin/btrfs"] = { kind = "file", mode = 0x1ED },
                },
            })
            harness.assert_equal(btrfs_apply_module.run({ "/etc/archdevel-config" }, missing_nspawn_mock.options), 1)
            harness.assert_true(missing_nspawn_mock.stderr():find("systemd-nspawn", 1, true) ~= nil)
        end,
    },
    {
        name = "btrfs-apply --no-switch stages binary, forwards flags, binds ARCHDEVEL_LIB, warns on /boot, cleans up",
        run = function()
            local mock_env = build_mock_environment({
                env = {
                    PATH = "/usr/bin",
                    ARCHDEVEL_LIB = "/opt/custom-lib",
                },
                files = {
                    ["/proc/mounts"] = "/dev/sda2 / btrfs rw 0 0\n/dev/sda1 /boot vfat rw 0 0\n",
                    ["/usr/local/bin/archdevel"] = "BIN-DATA",
                },
                stats = {
                    ["/usr/bin/btrfs"] = { kind = "file", mode = 0x1ED },
                    ["/usr/bin/systemd-nspawn"] = { kind = "file", mode = 0x1ED },
                    ["/etc/archdevel-config"] = { kind = "dir", mode = 0x1ED },
                    ["/opt/custom-lib"] = { kind = "dir", mode = 0x1ED },
                    ["/var/cache/pacman/pkg"] = { kind = "dir", mode = 0x1ED },
                    ["/proc/self"] = { kind = "symlink", target = "4242" },
                },
                realpaths = {
                    ["/proc/self/exe"] = "/usr/local/bin/archdevel",
                    ["/etc/archdevel-config"] = "/etc/archdevel-config",
                    ["/opt/custom-lib"] = "/opt/custom-lib",
                },
            })

            local exit_code = btrfs_apply_module.run({
                "/etc/archdevel-config",
                "--no-switch",
                "--mode", "strict",
                "--state", "/var/lib/archdevel/custom.json",
                "--skip",
                "--offline",
                "--no-packages",
                "--boot-only",
                "--color", "never",
                "--no-pager",
                "--",
                "--extra-flag",
            }, mock_env.options)

            harness.assert_equal(exit_code, 0)
            harness.assert_true(mock_env.stderr():find("/boot", 1, true) ~= nil)
            harness.assert_deep_equal(mock_env.lock_paths, { "/run/archdevel-tx.lock" })

            local expected_snapshot = "/.snapshots/archdevel/tx-1700000000-4242"
            harness.assert_equal(#mock_env.written, 1)
            harness.assert_equal(mock_env.written[1].path, expected_snapshot .. "/var/tmp/archdevel-tx-bin")
            harness.assert_equal(mock_env.written[1].options.mode, "0755")

            local nspawn_index, nspawn_argv = find_command(mock_env.commands, "systemd-nspawn")
            harness.assert_true(nspawn_index ~= nil)
            harness.assert_true(array_contains(nspawn_argv, "-D"))
            harness.assert_true(array_contains(nspawn_argv, expected_snapshot))
            harness.assert_true(array_contains(nspawn_argv, "--console=pipe"))
            harness.assert_true(array_contains(nspawn_argv, "--bind-ro=/etc/archdevel-config:/var/tmp/archdevel-tx-config"))
            harness.assert_true(array_contains(nspawn_argv, "--bind-ro=/opt/custom-lib:/var/tmp/archdevel-tx-lib"))
            harness.assert_true(array_contains(nspawn_argv, "--setenv=ARCHDEVEL_LIB=/var/tmp/archdevel-tx-lib"))
            harness.assert_true(array_contains(nspawn_argv, "--bind=/var/cache/pacman/pkg:/var/cache/pacman/pkg"))
            harness.assert_true(array_contains(nspawn_argv, "--setenv=ARCHDEVEL_IN_BTRFS_TRANSACTION=1"))
            harness.assert_true(array_contains(nspawn_argv, "--mode"))
            harness.assert_true(array_contains(nspawn_argv, "strict"))
            harness.assert_true(array_contains(nspawn_argv, "/var/lib/archdevel/custom.json"))
            harness.assert_true(array_contains(nspawn_argv, "--skip"))
            harness.assert_true(array_contains(nspawn_argv, "--offline"))
            harness.assert_true(array_contains(nspawn_argv, "--no-packages"))
            harness.assert_true(array_contains(nspawn_argv, "--boot-only"))
            harness.assert_true(array_contains(nspawn_argv, "--color"))
            harness.assert_true(array_contains(nspawn_argv, "never"))
            harness.assert_true(array_contains(nspawn_argv, "--no-pager"))
            harness.assert_true(array_contains(nspawn_argv, "--extra-flag"))

            local set_default_index = find_command(mock_env.commands, "btrfs", "subvolume", "set-default")
            harness.assert_equal(set_default_index, nil)
            harness.assert_true(mock_env.stdout():find("Default subvolume unchanged (--no-switch)", 1, true) ~= nil)
            harness.assert_true(array_contains(mock_env.removed, expected_snapshot .. "/var/tmp/archdevel-tx-bin"))
            harness.assert_true(array_contains(mock_env.removed, expected_snapshot .. "/var/tmp/archdevel-tx-config"))
            harness.assert_true(array_contains(mock_env.removed, expected_snapshot .. "/var/tmp/archdevel-tx-lib"))
        end,
    },
    {
        name = "btrfs-apply switches default subvolume and respects --console and --snapshot-dir",
        run = function()
            local mock_env = build_mock_environment()
            local exit_code = btrfs_apply_module.run({
                "/etc/archdevel-config",
                "--snapshot-dir", "/custom-snaps",
                "--console", "interactive",
            }, mock_env.options)

            harness.assert_equal(exit_code, 0)
            local _, nspawn_argv = find_command(mock_env.commands, "systemd-nspawn")
            harness.assert_true(array_contains(nspawn_argv, "--console=interactive"))
            harness.assert_true(array_contains(nspawn_argv, "/custom-snaps/tx-1700000000-4242"))

            local set_default_index, set_default_argv = find_command(
                mock_env.commands,
                "btrfs",
                "subvolume",
                "set-default"
            )
            harness.assert_true(set_default_index ~= nil)
            harness.assert_deep_equal(set_default_argv, { "btrfs", "subvolume", "set-default", "257", "/" })
            harness.assert_true(mock_env.stdout():find("Default subvolume set to 257", 1, true) ~= nil)
        end,
    },
    {
        name = "btrfs-apply deletes snapshot and cleans up when systemd-nspawn fails",
        run = function()
            local mock_env = build_mock_environment({
                exec_handler = function(command_argv)
                    if command_argv[1] == "systemd-nspawn" then
                        return { code = 1, stdout = "", stderr = "" }, nil
                    end
                    return { code = 0, stdout = "", stderr = "" }, nil
                end,
            })

            local exit_code = btrfs_apply_module.run({ "/etc/archdevel-config" }, mock_env.options)
            harness.assert_equal(exit_code, 1)

            local expected_snapshot = "/.snapshots/archdevel/tx-1700000000-4242"
            local delete_index, delete_argv = find_command(mock_env.commands, "btrfs", "subvolume", "delete")
            harness.assert_true(delete_index ~= nil)
            harness.assert_deep_equal(delete_argv, { "btrfs", "subvolume", "delete", expected_snapshot })
            harness.assert_true(array_contains(mock_env.removed, expected_snapshot .. "/var/tmp/archdevel-tx-bin"))
            harness.assert_true(array_contains(mock_env.removed, expected_snapshot .. "/var/tmp/archdevel-tx-config"))
            harness.assert_true(mock_env.stderr():find("Discarding failed/incomplete Btrfs snapshot", 1, true) ~= nil)
        end,
    },
}


return function()
    return harness.run_suite("btrfs_apply", test_cases)
end
