#[tokio::main]
async fn main() -> std::process::ExitCode {
    soko_client::cli::run_cli(std::env::args_os()).await
}
