use std::{
    io::{self, Write},
    process::ExitCode,
};

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    if usque_policy::run().await.is_err() {
        let _ = writeln!(io::stdout(), "ERROR");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
