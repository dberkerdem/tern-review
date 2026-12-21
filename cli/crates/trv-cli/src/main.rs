fn main() {
    let code = trv_cli::main_with_args(std::env::args_os().collect());
    #[allow(clippy::disallowed_methods)]
    std::process::exit(code.code());
}
