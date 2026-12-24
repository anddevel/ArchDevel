use std::env;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::lua_host::{build_lua_runtime_with_lib_dir, run_cli_with_lib_dir};

const TEMP_DIR_PREFIX: &str = "archdevel-minicore-test-";
static TEST_DIR_COUNTER: AtomicU64 = AtomicU64::new(0);

struct TempDirectory {
    directory_path: PathBuf,
}

impl TempDirectory {
    fn create(label: &str) -> Self {
        let sequence_number = TEST_DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
        let directory_path = env::temp_dir().join(format!("{TEMP_DIR_PREFIX}{label}-{}-{sequence_number}", std::process::id()));
        fs::create_dir_all(&directory_path).expect("create temp test dir");
        Self { directory_path }
    }
}

impl Drop for TempDirectory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory_path);
    }
}


#[test]
fn cli_version_help_and_unknown_command() {
    let version_code = run_cli_with_lib_dir("archdevel", &["version".into()], None).unwrap();
    let help_code = run_cli_with_lib_dir("archdevel", &["help".into()], None).unwrap();
    let unknown_code = run_cli_with_lib_dir("archdevel", &["nope".into()], None).unwrap();
    assert_eq!(version_code, 0);
    assert_eq!(help_code, 0);
    assert_eq!(unknown_code, 1);
}


#[test]
fn args_parser_handles_flags_values_and_passthrough() {
    let lua_state = build_lua_runtime_with_lib_dir("archdevel", &[], None).unwrap();
    let script = r#"
        local args = require("archdevel.args")
        local parsed, err = args.parse(
            { "apply", "--verbose", "--mode=strict", "-t", "one", "-t", "two", "--", "--raw-flag", "tail" },
            { verbose = "bool", mode = "string", t = "list" }
        )
        assert(err == nil, err)
        assert(parsed.positionals[1] == "apply")
        assert(parsed.flags.verbose == true)
        assert(parsed.flags.mode == "strict")
        assert(parsed.flags.t[1] == "one" and parsed.flags.t[2] == "two")
        assert(parsed.passthrough[1] == "--raw-flag" and parsed.passthrough[2] == "tail")
        local bad, bad_err = args.parse({ "--unknown" }, {})
        assert(bad == nil and bad_err:find("unknown flag"))
        return true
    "#;
    assert!(lua_state.load(script).eval::<bool>().unwrap());
}


#[test]
fn stdlib_disk_override_and_core_builtin_wrapping() {
    let temp_dir = TempDirectory::create("override");
    let override_module_dir = temp_dir.directory_path.join("archdevel");
    fs::create_dir_all(&override_module_dir).unwrap();
    fs::write(
        override_module_dir.join("args.lua"),
        r#"
            local base = core.builtin("archdevel.args")
            local wrapped = { overridden = true, parse = base.parse }
            return wrapped
        "#,
    )
    .unwrap();

    let lib_dir_text = temp_dir.directory_path.to_string_lossy().into_owned();
    let lua_state = build_lua_runtime_with_lib_dir("archdevel", &[], Some(&lib_dir_text)).unwrap();
    let script = r#"
        local wrapped = require("archdevel.args")
        local builtin = core.builtin("archdevel.args")
        assert(wrapped.overridden == true)
        assert(builtin.overridden == nil)
        assert(type(wrapped.parse) == "function")
        return true
    "#;
    assert!(lua_state.load(script).eval::<bool>().unwrap());
}


#[test]
fn fs_atomic_write_validate_symlink_stat_walk_and_remove() {
    let temp_dir = TempDirectory::create("fs");
    let root_text = temp_dir.directory_path.to_string_lossy().into_owned();
    let lua_state = build_lua_runtime_with_lib_dir("archdevel", &[], None).unwrap();
    lua_state.globals().set("ROOT", root_text).unwrap();

    let script = r#"
        local target = ROOT .. "/nested/data.bin"
        local binary = string.char(0, 1, 2, 255)
        assert(core.write_atomic(target, binary, { mode = "0600" }))
        assert(core.read(target) == binary)
        local st = core.stat(target)
        assert(st.kind == "file" and st.mode == tonumber("600", 8) and st.size == 4)

        assert(core.write_atomic(target, "updated"))
        assert(core.stat(target).mode == tonumber("600", 8))

        local ok, err = core.write_atomic(target, "bad", { validate_cmd = { "sh", "-c", "exit 7" } })
        assert(ok == nil and err ~= nil)
        assert(core.read(target) == "updated")

        assert(core.write_atomic(target, "good", { validate_cmd = { "test", "-f", "{path}" } }))
        assert(core.read(target) == "good")

        local link = ROOT .. "/nested/link"
        assert(core.symlink_atomic(target, link))
        local lst = core.stat(link)
        assert(lst.kind == "symlink" and lst.target == target)

        local resolved, resolve_err = core.realpath(link)
        assert(resolve_err == nil and resolved == core.realpath(target))
        local missing_real, missing_real_err = core.realpath(ROOT .. "/does-not-exist")
        assert(missing_real == nil and missing_real_err ~= nil)

        assert(core.remove(link))
        assert(core.stat(link) == nil)
        assert(core.remove(ROOT .. "/missing") == true)
        return true
    "#;
    assert!(lua_state.load(script).eval::<bool>().unwrap());

    let walk_dir = temp_dir.directory_path.join("walk");
    fs::create_dir_all(walk_dir.join("sub")).unwrap();
    fs::write(walk_dir.join("b.txt"), "b").unwrap();
    fs::write(walk_dir.join("sub/a.txt"), "a").unwrap();
    symlink(&walk_dir, walk_dir.join("loop")).unwrap();
    lua_state.globals().set("WALK", walk_dir.to_string_lossy().into_owned()).unwrap();
    let walk_script = r#"
        local entries, err = core.walk(WALK)
        assert(err == nil, err)
        assert(#entries == 3)
        assert(entries[1].relative == "b.txt" and entries[1].kind == "file")
        assert(entries[2].relative == "loop" and entries[2].kind == "symlink")
        assert(entries[3].relative == "sub/a.txt" and entries[3].kind == "file")
        return true
    "#;
    assert!(lua_state.load(walk_script).eval::<bool>().unwrap());
}


#[test]
fn process_exec_capture_stdin_env_and_user_info() {
    let temp_dir = TempDirectory::create("proc");
    let lua_state = build_lua_runtime_with_lib_dir("archdevel", &[], None).unwrap();
    lua_state.globals().set("CWD", temp_dir.directory_path.to_string_lossy().into_owned()).unwrap();
    let script = r#"
        local res = core.exec({ "sh", "-c", "printf '%s:%s' \"$FOO\" \"$(pwd)\"; cat" }, {
            cwd = CWD,
            env = { FOO = "bar" },
            stdin = "|in",
        })
        assert(res.code == 0 and res.stdout == "bar:" .. CWD .. "|in")

        local nonzero = core.exec({ "sh", "-c", "echo err >&2; exit 42" })
        assert(nonzero.code == 42 and nonzero.stderr == "err\n")

        local missing, err = core.exec({ "definitely-no-such-binary-archdevel" })
        assert(missing == nil and err ~= nil)

        assert(type(core.is_root()) == "boolean")
        local root = core.user_info("root")
        assert(root ~= nil and root.uid == 0 and root.name == "root")
        assert(core.user_info("no_such_user_archdevel_xyz") == nil)
        return true
    "#;
    assert!(lua_state.load(script).eval::<bool>().unwrap());
}


#[test]
fn json_roundtrip_and_invalid_json() {
    let lua_state = build_lua_runtime_with_lib_dir("archdevel", &[], None).unwrap();
    let script = r#"
        local encoded, enc_err = core.to_json({ key = "value", count = 3 })
        assert(enc_err == nil, enc_err)
        local decoded, dec_err = core.from_json(encoded)
        assert(dec_err == nil, dec_err)
        assert(decoded.key == "value" and decoded.count == 3)
        local bad, bad_err = core.from_json("{not valid json")
        assert(bad == nil and bad_err ~= nil)
        return true
    "#;
    assert!(lua_state.load(script).eval::<bool>().unwrap());
}


#[test]
fn lock_contention_stale_recovery_and_unlock_on_lua_error() {
    let temp_dir = TempDirectory::create("lock");
    let lock_path = temp_dir.directory_path.join("engine.lock");
    let lua_state = build_lua_runtime_with_lib_dir("archdevel", &[], None).unwrap();
    lua_state.globals().set("LOCK", lock_path.to_string_lossy().into_owned()).unwrap();

    fs::write(&lock_path, "99999999\n").unwrap();
    let script = r#"
        local inner_ok, inner_err
        local value = core.with_lock(LOCK, function()
            inner_ok, inner_err = core.with_lock(LOCK, function() return 1 end)
            return 99
        end)
        assert(value == 99)
        assert(inner_ok == nil and inner_err:find("lock already held"))
        assert(core.stat(LOCK) == nil)

        local ok, boom = pcall(function()
            core.with_lock(LOCK, function() error("boom") end)
        end)
        assert(not ok and tostring(boom):find("boom"))
        assert(core.stat(LOCK) == nil)
        return true
    "#;
    assert!(lua_state.load(script).eval::<bool>().unwrap());
}


#[test]
fn c_module_loading_enabled_and_debug_omitted() {
    let lua_state = build_lua_runtime_with_lib_dir("archdevel", &[], None).unwrap();
    let script = r#"
        assert(type(package.loadlib) == "function")
        assert(debug == nil)
        return true
    "#;
    assert!(lua_state.load(script).eval::<bool>().unwrap());
}


#[test]
fn stdlib_lua_test_suite_passes() {
    let runner_path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/stdlib/run.lua");
    let runner_argument = runner_path.to_string_lossy().into_owned();
    let exit_code = run_cli_with_lib_dir("archdevel", &["eval".into(), runner_argument], None).unwrap();
    assert_eq!(exit_code, 0);
}
