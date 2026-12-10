use super::common::{Args, CliError, execute, status_code};
use clap::Parser;
use std::{ffi::OsString, process::ExitCode};

/// Parse arguments, perform one command, and return its process exit code.
pub async fn run_cli<I, T>(args: I) -> ExitCode
where
    I: IntoIterator<Item = T>,
    T: Into<OsString> + Clone,
{
    let args = match Args::try_parse_from(args) {
        Ok(args) => args,
        Err(error) => {
            let code = error.exit_code();
            let _ = error.print();
            return ExitCode::from(if code == 0 { 0 } else { 2 });
        }
    };
    match execute(&args).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(CliError::Invalid(message)) => {
            eprintln!("{message}");
            ExitCode::from(2)
        }
        Err(CliError::Client(error)) => {
            let code = status_code(&error, args.fail_on_304);
            if code != 0 {
                eprintln!("{error}");
            }
            ExitCode::from(code)
        }
    }
}
