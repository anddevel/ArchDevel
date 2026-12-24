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
        name = "examples/minimal, examples/cachyos, and examples/custom-provider pass validate",
        run = function()
            local minimal_code, minimal_out, minimal_err = capture_cli({ "validate", "examples/minimal" })
            harness.assert_equal(minimal_code, 0)
            harness.assert_equal(minimal_err, "")
            harness.assert_true(minimal_out:find("valid: ", 1, true) ~= nil)

            local cachyos_code, cachyos_out, cachyos_err = capture_cli({ "validate", "examples/cachyos" })
            harness.assert_equal(cachyos_code, 0)
            harness.assert_equal(cachyos_err, "")
            harness.assert_true(cachyos_out:find("valid: ", 1, true) ~= nil)

            local custom_code, custom_out, custom_err = capture_cli({ "validate", "examples/custom-provider" })
            harness.assert_equal(custom_code, 0)
            harness.assert_equal(custom_err, "")
            harness.assert_true(custom_out:find("valid: ", 1, true) ~= nil)
        end,
    },
    {
        name = "examples/cachyos hardware module detects CPU tiers, microcode, and pacman.conf order",
        run = function()
            local hardware_chunk, load_error = loadfile("examples/cachyos/modules/hardware.lua")
            harness.assert_equal(load_error, nil)
            local hardware_module = hardware_chunk()

            -- AMD Zen 4 via gcc -march=native output.
            local zen4_gcc_profile = hardware_module.detect({
                cpuinfo_text = "vendor_id\t: AuthenticAMD\ncpu family\t: 25\nflags\t\t: avx avx2\n",
                linker_output = "  x86-64-v4 (supported, searched)\n  x86-64-v3 (supported, searched)\n",
                gcc_output = "  -march=                               znver4\n",
                skip_exec = true,
            })
            harness.assert_equal(zen4_gcc_profile.cpu_tier, "znver4")
            harness.assert_equal(zen4_gcc_profile.microcode_package, "amd-ucode")
            harness.assert_equal(zen4_gcc_profile.repositories[1].name, "cachyos-znver4")
            harness.assert_equal(zen4_gcc_profile.repositories[2].name, "cachyos-core-znver4")
            harness.assert_equal(zen4_gcc_profile.repositories[3].name, "cachyos-extra-znver4")
            harness.assert_equal(zen4_gcc_profile.repositories[4].name, "cachyos")
            harness.assert_list_contains_substring(zen4_gcc_profile.mirrorlist_packages, "cachyos-v4-mirrorlist")

            -- AMD Zen 4 fallback without gcc (cpu family >= 25 + x86-64-v4).
            local zen4_fallback_profile = hardware_module.detect({
                cpuinfo_text = "vendor_id\t: AuthenticAMD\ncpu family\t: 25\nflags\t\t: avx avx2\n",
                linker_output = "  x86-64-v4 (supported, searched)\n  x86-64-v3 (supported, searched)\n",
                skip_exec = true,
            })
            harness.assert_equal(zen4_fallback_profile.cpu_tier, "znver4")
            harness.assert_equal(zen4_fallback_profile.microcode_package, "amd-ucode")

            -- Intel x86-64-v4.
            local intel_v4_profile = hardware_module.detect({
                cpuinfo_text = "vendor_id\t: GenuineIntel\ncpu family\t: 6\nflags\t\t: avx avx2\n",
                linker_output = "  x86-64-v4 (supported, searched)\n  x86-64-v3 (supported, searched)\n",
                skip_exec = true,
            })
            harness.assert_equal(intel_v4_profile.cpu_tier, "v4")
            harness.assert_equal(intel_v4_profile.microcode_package, "intel-ucode")
            harness.assert_equal(intel_v4_profile.repositories[1].name, "cachyos-v4")
            harness.assert_equal(intel_v4_profile.repositories[2].name, "cachyos-core-v4")
            harness.assert_equal(intel_v4_profile.repositories[3].name, "cachyos-extra-v4")
            harness.assert_list_contains_substring(intel_v4_profile.mirrorlist_packages, "cachyos-v4-mirrorlist")

            -- Intel x86-64-v3 and exact pacman.conf section order.
            local intel_v3_profile = hardware_module.detect({
                cpuinfo_text = "vendor_id\t: GenuineIntel\ncpu family\t: 6\nflags\t\t: avx avx2\n",
                linker_output = "  x86-64-v4\n  x86-64-v3 (supported, searched)\n",
                skip_exec = true,
            })
            harness.assert_equal(intel_v3_profile.cpu_tier, "v3")
            harness.assert_equal(intel_v3_profile.microcode_package, "intel-ucode")
            harness.assert_equal(intel_v3_profile.repositories[1].name, "cachyos-v3")
            harness.assert_list_contains_substring(intel_v3_profile.mirrorlist_packages, "cachyos-v3-mirrorlist")

            local pacman_conf_text = hardware_module.render_pacman_conf(intel_v3_profile)
            harness.assert_true(pacman_conf_text:find("#CheckSpace\n", 1, true) ~= nil)
            local ordered_sections = {
                "[options]",
                "[cachyos-v3]",
                "[cachyos-core-v3]",
                "[cachyos-extra-v3]",
                "[cachyos]",
                "[core]",
                "[extra]",
                "[multilib]",
            }
            local previous_position = 0
            for section_index = 1, #ordered_sections do
                local section_header = ordered_sections[section_index]
                local header_position = pacman_conf_text:find(section_header, 1, true)
                harness.assert_true(header_position ~= nil, "missing section " .. section_header)
                harness.assert_true(
                    header_position > previous_position,
                    "section out of order: " .. section_header
                )
                previous_position = header_position
            end

            -- Baseline x86-64 (no v3/v4).
            local baseline_profile = hardware_module.detect({
                cpuinfo_text = "vendor_id\t: GenuineIntel\ncpu family\t: 6\nflags\t\t: sse4_2\n",
                linker_output = "  x86-64-v4\n  x86-64-v3\n  x86-64-v2 (supported, searched)\n",
                skip_exec = true,
            })
            harness.assert_equal(baseline_profile.cpu_tier, "x86-64")
            harness.assert_equal(#baseline_profile.repositories, 1)
            harness.assert_equal(baseline_profile.repositories[1].name, "cachyos")
            harness.assert_equal(#baseline_profile.mirrorlist_packages, 2)
            harness.assert_list_contains_substring(baseline_profile.mirrorlist_packages, "cachyos-mirrorlist")

            -- Explicit cpu_tier override.
            local overridden_profile = hardware_module.detect({
                cpu_tier = "znver4",
                cpuinfo_text = "vendor_id\t: GenuineIntel\ncpu family\t: 6\nflags\t\t: sse4_2\n",
                skip_exec = true,
            })
            harness.assert_equal(overridden_profile.cpu_tier, "znver4")
            harness.assert_equal(overridden_profile.microcode_package, "intel-ucode")
            harness.assert_equal(overridden_profile.repositories[1].name, "cachyos-znver4")
        end,
    },
    {
        name = "examples/cachyos boot profile supports mkinitcpio and dracut with full CachyOS defaults",
        run = function()
            local boot_chunk, load_error = loadfile("examples/cachyos/profiles/boot.lua")
            harness.assert_equal(load_error, nil)
            local boot_module = boot_chunk()

            -- Explicit mkinitcpio mode.
            local mkinitcpio_config = boot_module.build_config({
                initramfs = "mkinitcpio",
                dracut_dir_exists = true,
            })
            harness.assert_list_contains_substring(mkinitcpio_config.packages.pacman, "mkinitcpio")
            harness.assert_list_contains_substring(mkinitcpio_config.packages.pacman, "limine-mkinitcpio-hook")
            harness.assert_true(mkinitcpio_config.files["/etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf"] ~= nil)
            harness.assert_list_contains_substring(
                mkinitcpio_config.files["/etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf"].on_change,
                "mkinitcpio -P"
            )
            local snapper_conf_text = mkinitcpio_config.files["/etc/limine-snapper-sync.conf"].content
            harness.assert_true(snapper_conf_text:find('TARGET_OS_NAME="CachyOS"', 1, true) ~= nil)
            harness.assert_true(snapper_conf_text:find("LIMIT_USAGE_PERCENT=85", 1, true) ~= nil)
            harness.assert_true(snapper_conf_text:find("MAX_SNAPSHOT_ENTRIES=auto", 1, true) ~= nil)
            harness.assert_true(snapper_conf_text:find('EXCLUDE_SNAPSHOT_ENTRIES="Windows*, windows*"', 1, true) ~= nil)
            harness.assert_true(snapper_conf_text:find("RESTORE_METHOD=replace", 1, true) ~= nil)
            harness.assert_true(snapper_conf_text:find("SNAPSHOT_FORMAT_CHOICE=2", 1, true) ~= nil)

            -- Auto-detected dracut mode.
            local dracut_config = boot_module.build_config({
                dracut_dir_exists = true,
            })
            harness.assert_list_contains_substring(dracut_config.packages.pacman, "dracut")
            harness.assert_equal(dracut_config.packages.extra.aur[1], "limine-dracut-support")
            local dracut_conf_entry = dracut_config.files["/etc/dracut.conf.d/10-cachyos.conf"]
            harness.assert_true(dracut_conf_entry ~= nil)
            harness.assert_true(dracut_conf_entry.content:find('hostonly="yes"', 1, true) ~= nil)
            harness.assert_true(dracut_conf_entry.content:find('add_dracutmodules+=" tpm2-tss systemd btrfs "', 1, true) ~= nil)
            harness.assert_list_contains_substring(dracut_conf_entry.on_change, "limine-update")
        end,
    },
    {
        name = "examples/cachyos loads Hyprland + Noctalia profile and preserves vconsole defaults",
        run = function()
            local normalized_config, validation_errors = config_module.load("examples/cachyos", {
                extensions = pipeline_module.config_extensions(),
            })
            harness.assert_equal(validation_errors, nil)

            local greetd_text = normalized_config.files["/etc/greetd/config.toml"].content
            harness.assert_true(greetd_text:find("uwsm start -e -D Hyprland start-hyprland", 1, true) ~= nil)
            harness.assert_true(greetd_text:find('user = "greeter"', 1, true) ~= nil)
            harness.assert_true(greetd_text:find("vt = 1", 1, true) ~= nil)

            local portals_text = normalized_config.files["/etc/xdg/xdg-desktop-portal/hyprland-portals.conf"].content
            harness.assert_true(portals_text:find("default = hyprland;gtk", 1, true) ~= nil)
            harness.assert_true(
                portals_text:find("org.freedesktop.impl.portal.FileChooser = gtk", 1, true) ~= nil
            )

            local vconsole_text = normalized_config.files["/etc/vconsole.conf"].content
            harness.assert_true(vconsole_text:find("KEYMAP=us\n", 1, true) ~= nil)
            harness.assert_true(vconsole_text:find("XKBLAYOUT=us\n", 1, true) ~= nil)
            harness.assert_true(vconsole_text:find("XKBMODEL=pc105\n", 1, true) ~= nil)

            harness.assert_list_contains_substring(normalized_config.systemd.enable, "greetd.service")
            harness.assert_list_contains_substring(
                normalized_config.systemd.global_user_enable,
                "hyprpolkitagent.service"
            )

            local required_packages = {
                "cachyos-hypr-noctalia",
                "hyprpolkitagent",
                "xdg-desktop-portal-gtk",
                "gnome-keyring",
                "pipewire-pulse",
                "wireplumber",
                "greetd",
                "greetd-tuigreet",
            }
            for package_index = 1, #required_packages do
                harness.assert_list_contains_substring(
                    normalized_config.packages.pacman,
                    required_packages[package_index]
                )
            end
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
