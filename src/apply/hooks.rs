use anyhow::Result;

use crate::apply::privilege::run_shell_hook;


pub fn run_hooks(hook_commands: &[String]) -> Result<()> {
    for hook_command in hook_commands {
        println!("==> Running hook: {hook_command}");
        run_shell_hook(hook_command)?;
    }
    Ok(())
}
