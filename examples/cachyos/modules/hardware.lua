local hardware_module = {}

local CPU_TIER_ZNVER4 = "znver4"
local CPU_TIER_V4 = "v4"
local CPU_TIER_V3 = "v3"
local CPU_TIER_BASE = "x86-64"
local CPU_TIER_ENV_VAR = "CACHYOS_CPU_TIER"
local DYNAMIC_LINKER_PATH = "/lib/ld-linux-x86-64.so.2"
local CPUINFO_PATH = "/proc/cpuinfo"
local DEFAULT_PARALLEL_DOWNLOADS = 10

local VALID_CPU_TIERS = {
    znver4 = true,
    v4 = true,
    v3 = true,
    ["x86-64"] = true,
}

local CPU_VENDOR_MICROCODE = {
    intel = "intel-ucode",
    amd = "amd-ucode",
}

local V3_BASE_FLAGS = {
    "avx",
    "avx2",
    "bmi1",
    "bmi2",
    "f16c",
    "fma",
    "movbe",
    "xsave",
}

local V4_REQUIRED_FLAGS = {
    "avx512f",
    "avx512bw",
    "avx512cd",
    "avx512dq",
    "avx512vl",
}

local TIER_SPECIFICATIONS = {
    znver4 = {
        repositories = {
            { name = "cachyos-znver4", include = "/etc/pacman.d/cachyos-v4-mirrorlist" },
            { name = "cachyos-core-znver4", include = "/etc/pacman.d/cachyos-v4-mirrorlist" },
            { name = "cachyos-extra-znver4", include = "/etc/pacman.d/cachyos-v4-mirrorlist" },
            { name = "cachyos", include = "/etc/pacman.d/cachyos-mirrorlist" },
        },
        mirrorlist_packages = {
            "cachyos-keyring",
            "cachyos-mirrorlist",
            "cachyos-v4-mirrorlist",
        },
    },
    v4 = {
        repositories = {
            { name = "cachyos-v4", include = "/etc/pacman.d/cachyos-v4-mirrorlist" },
            { name = "cachyos-core-v4", include = "/etc/pacman.d/cachyos-v4-mirrorlist" },
            { name = "cachyos-extra-v4", include = "/etc/pacman.d/cachyos-v4-mirrorlist" },
            { name = "cachyos", include = "/etc/pacman.d/cachyos-mirrorlist" },
        },
        mirrorlist_packages = {
            "cachyos-keyring",
            "cachyos-mirrorlist",
            "cachyos-v4-mirrorlist",
        },
    },
    v3 = {
        repositories = {
            { name = "cachyos-v3", include = "/etc/pacman.d/cachyos-v3-mirrorlist" },
            { name = "cachyos-core-v3", include = "/etc/pacman.d/cachyos-v3-mirrorlist" },
            { name = "cachyos-extra-v3", include = "/etc/pacman.d/cachyos-v3-mirrorlist" },
            { name = "cachyos", include = "/etc/pacman.d/cachyos-mirrorlist" },
        },
        mirrorlist_packages = {
            "cachyos-keyring",
            "cachyos-mirrorlist",
            "cachyos-v3-mirrorlist",
        },
    },
    ["x86-64"] = {
        repositories = {
            { name = "cachyos", include = "/etc/pacman.d/cachyos-mirrorlist" },
        },
        mirrorlist_packages = {
            "cachyos-keyring",
            "cachyos-mirrorlist",
        },
    },
}

local STANDARD_ARCH_REPOSITORIES = {
    { name = "core", include = "/etc/pacman.d/mirrorlist" },
    { name = "extra", include = "/etc/pacman.d/mirrorlist" },
    { name = "multilib", include = "/etc/pacman.d/mirrorlist" },
}


local function copy_string_array(source_array)
    local copied_array = {}
    for item_index = 1, #source_array do
        table.insert(copied_array, source_array[item_index])
    end
    return copied_array
end


local function copy_repository_list(source_repositories)
    local copied_repositories = {}
    for repository_index = 1, #source_repositories do
        local source_entry = source_repositories[repository_index]
        table.insert(copied_repositories, {
            name = source_entry.name,
            include = source_entry.include,
        })
    end
    return copied_repositories
end


local function parse_cpuinfo(cpuinfo_text)
    local details = {
        vendor = "unknown",
        cpu_family = nil,
        flags = {},
    }
    if type(cpuinfo_text) ~= "string" or cpuinfo_text == "" then
        return details
    end

    local parsed_flags = false
    for line in cpuinfo_text:gmatch("[^\r\n]+") do
        if details.vendor == "unknown" then
            local vendor_identifier = line:match("^vendor_id%s*:%s*(%S+)")
            if vendor_identifier == "GenuineIntel" then
                details.vendor = "intel"
            elseif vendor_identifier == "AuthenticAMD" then
                details.vendor = "amd"
            end
        end

        if details.cpu_family == nil then
            local family_text = line:match("^cpu family%s*:%s*(%d+)")
            if family_text ~= nil then
                details.cpu_family = tonumber(family_text)
            end
        end

        if not parsed_flags then
            local flags_text = line:match("^flags%s*:%s*(.+)$")
            if flags_text ~= nil then
                parsed_flags = true
                for flag_name in flags_text:gmatch("%S+") do
                    details.flags[flag_name] = true
                end
            end
        end

        if details.vendor ~= "unknown" and details.cpu_family ~= nil and parsed_flags then
            break
        end
    end

    return details
end


local function read_cpuinfo_text(probe_options)
    if probe_options.cpuinfo_text ~= nil then
        return probe_options.cpuinfo_text
    end
    if core ~= nil and type(core.read) == "function" then
        local content = core.read(CPUINFO_PATH)
        if type(content) == "string" then
            return content
        end
    end
    return ""
end


local function probe_linker_levels(probe_options)
    local linker_text = nil
    if probe_options.linker_output ~= nil then
        linker_text = probe_options.linker_output
    elseif not probe_options.skip_exec and core ~= nil and type(core.exec) == "function" then
        local exec_result = core.exec({ DYNAMIC_LINKER_PATH, "--help" }, { capture = true })
        if exec_result ~= nil and exec_result.code == 0 and type(exec_result.stdout) == "string" then
            linker_text = exec_result.stdout
        end
    end

    if type(linker_text) ~= "string" then
        return {
            available = false,
            supports_v4 = false,
            supports_v3 = false,
        }
    end

    return {
        available = true,
        supports_v4 = linker_text:find("x86-64-v4 (supported, searched)", 1, true) ~= nil,
        supports_v3 = linker_text:find("x86-64-v3 (supported, searched)", 1, true) ~= nil,
    }
end


local function probe_gcc_znver4(probe_options)
    local compiler_text = nil
    if probe_options.gcc_output ~= nil then
        compiler_text = probe_options.gcc_output
    elseif not probe_options.skip_exec and core ~= nil and type(core.exec) == "function" then
        local exec_result = core.exec(
            { "gcc", "-march=native", "-Q", "--help=target" },
            { capture = true }
        )
        if exec_result ~= nil and exec_result.code == 0 then
            compiler_text = tostring(exec_result.stdout or "") .. "\n" .. tostring(exec_result.stderr or "")
        end
    end

    if type(compiler_text) ~= "string" or compiler_text == "" then
        return false
    end

    for line in compiler_text:gmatch("[^\r\n]+") do
        local march_target = line:match("^%s*%-march=%s*(%S+)")
        if march_target == "znver4" or march_target == "znver5" then
            return true
        end
    end
    return false
end


local function flags_support_v3(cpu_flags)
    for flag_index = 1, #V3_BASE_FLAGS do
        local required_flag = V3_BASE_FLAGS[flag_index]
        if not cpu_flags[required_flag] then
            return false
        end
    end
    return cpu_flags.abm == true or (cpu_flags.lzcnt == true and cpu_flags.popcnt == true)
end


local function flags_support_v4(cpu_flags)
    if not flags_support_v3(cpu_flags) then
        return false
    end
    for flag_index = 1, #V4_REQUIRED_FLAGS do
        local required_flag = V4_REQUIRED_FLAGS[flag_index]
        if not cpu_flags[required_flag] then
            return false
        end
    end
    return true
end


local function detect_cpu_tier(cpuinfo_details, probe_options)
    local explicit_tier = probe_options.cpu_tier
    if explicit_tier == nil or explicit_tier == "" then
        local environment_tier = os.getenv(CPU_TIER_ENV_VAR)
        if environment_tier ~= nil and environment_tier ~= "" then
            explicit_tier = environment_tier
        end
    end

    if explicit_tier ~= nil and explicit_tier ~= "" then
        if not VALID_CPU_TIERS[explicit_tier] then
            error(
                "invalid CachyOS CPU tier '" .. tostring(explicit_tier)
                .. "' (expected one of: znver4, v4, v3, x86-64)"
            )
        end
        return explicit_tier
    end

    local linker_levels = probe_linker_levels(probe_options)
    local supports_v4 = false
    local supports_v3 = false
    if linker_levels.available then
        supports_v4 = linker_levels.supports_v4
        supports_v3 = linker_levels.supports_v3
    else
        supports_v4 = flags_support_v4(cpuinfo_details.flags)
        supports_v3 = flags_support_v3(cpuinfo_details.flags)
    end

    local is_gcc_znver4 = probe_gcc_znver4(probe_options)
    local is_family_znver4 = cpuinfo_details.vendor == "amd"
        and supports_v4
        and cpuinfo_details.cpu_family ~= nil
        and cpuinfo_details.cpu_family >= 25
    if is_gcc_znver4 or is_family_znver4 then
        return CPU_TIER_ZNVER4
    end

    if supports_v4 then
        return CPU_TIER_V4
    end

    if supports_v3 then
        return CPU_TIER_V3
    end

    return CPU_TIER_BASE
end


function hardware_module.detect(options_table)
    local probe_options = options_table or {}
    local cpuinfo_text = read_cpuinfo_text(probe_options)
    local cpuinfo_details = parse_cpuinfo(cpuinfo_text)
    local cpu_tier = detect_cpu_tier(cpuinfo_details, probe_options)
    local tier_specification = TIER_SPECIFICATIONS[cpu_tier]
    local microcode_package = CPU_VENDOR_MICROCODE[cpuinfo_details.vendor]

    return {
        cpu_tier = cpu_tier,
        cpu_vendor = cpuinfo_details.vendor,
        microcode_package = microcode_package,
        repositories = copy_repository_list(tier_specification.repositories),
        mirrorlist_packages = copy_string_array(tier_specification.mirrorlist_packages),
    }
end


function hardware_module.render_pacman_conf(hardware_profile, pacman_options)
    local effective_options = pacman_options or {}
    local parallel_downloads = effective_options.parallel_downloads
    if parallel_downloads == nil then
        parallel_downloads = DEFAULT_PARALLEL_DOWNLOADS
    end
    local enable_multilib = effective_options.enable_multilib
    if enable_multilib == nil then
        enable_multilib = true
    end

    local output_lines = {
        "# Generated by archdevel examples/cachyos/modules/hardware.lua",
        "# Detected CachyOS CPU tier: " .. hardware_profile.cpu_tier,
        "# Override with " .. CPU_TIER_ENV_VAR .. "=znver4|v4|v3|x86-64",
        "",
        "[options]",
        "HoldPkg     = pacman glibc",
        "Architecture = auto",
        "Color",
        "ILoveCandy",
        "#CheckSpace",
        "VerbosePkgLists",
        "DisableDownloadTimeout",
        "ParallelDownloads = " .. tostring(parallel_downloads),
        "DownloadUser = alpm",
        "SigLevel    = Required DatabaseOptional",
        "LocalFileSigLevel = Optional",
    }

    for repository_index = 1, #hardware_profile.repositories do
        local repository_entry = hardware_profile.repositories[repository_index]
        table.insert(output_lines, "")
        table.insert(output_lines, "[" .. repository_entry.name .. "]")
        table.insert(output_lines, "Include = " .. repository_entry.include)
    end

    for repository_index = 1, #STANDARD_ARCH_REPOSITORIES do
        local repository_entry = STANDARD_ARCH_REPOSITORIES[repository_index]
        if repository_entry.name ~= "multilib" or enable_multilib then
            table.insert(output_lines, "")
            table.insert(output_lines, "[" .. repository_entry.name .. "]")
            table.insert(output_lines, "Include = " .. repository_entry.include)
        end
    end

    return table.concat(output_lines, "\n") .. "\n"
end


function hardware_module.build_config(options_table)
    local effective_options = options_table or {}
    local hardware_profile = hardware_module.detect(effective_options)
    local pacman_packages = copy_string_array(hardware_profile.mirrorlist_packages)
    if hardware_profile.microcode_package ~= nil then
        table.insert(pacman_packages, hardware_profile.microcode_package)
    end

    local pacman_conf_content = hardware_module.render_pacman_conf(hardware_profile, {
        parallel_downloads = effective_options.parallel_downloads,
        enable_multilib = effective_options.enable_multilib,
    })

    return {
        packages = {
            pacman = pacman_packages,
        },
        files = {
            ["/etc/pacman.conf"] = {
                content = pacman_conf_content,
                mode = "0644",
                on_change = { "pacman -Sy" },
            },
        },
    }
end


return hardware_module
