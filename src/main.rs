mod fs;
mod lock;
mod lua_host;
mod process;
#[cfg(test)]
mod tests;

use std::env;
use std::process::ExitCode;


fn main() -> ExitCode {
    let raw_arguments: Vec<String> = env::args().collect();
    let program_name = raw_arguments.first().map(String::as_str).unwrap_or(env!("CARGO_PKG_NAME"));
    let cli_arguments = if raw_arguments.len() > 1 { &raw_arguments[1..] } else { &[] };

    match lua_host::run_cli(program_name, cli_arguments) {
        Ok(exit_code) => {
            let clamped_code = exit_code.clamp(0, u8::MAX as i32) as u8;
            ExitCode::from(clamped_code)
        }
        Err(runtime_error) => {
            eprintln!("error: {runtime_error:#}");
            ExitCode::FAILURE
        }
    }
}
