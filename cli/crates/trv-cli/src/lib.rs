//! The `trv` clap tree, dispatch, and output. `main.rs` only maps the result
//! to an exit code.

mod nouns;
mod output;
mod schema;

use std::io::{IsTerminal, Read};
use std::path::PathBuf;

use clap::{CommandFactory, Parser, Subcommand};
use trv_config::{Config, DataDir, process_env, resolve_data};
use trv_contract::{Actor, ExitCode, Result, TrvError};
use trv_core::Ctx;

pub use nouns::*;

#[derive(Parser, Debug)]
#[command(
    name = "trv",
    version,
    about = "tern-review: review documents and code with agents, from the command line or Tern",
    long_about = "tern-review: review documents and code with agents.\n\nRun `trv schema` for the full machine-readable contract (commands, payloads, enums, settings, exit codes).",
    propagate_version = true,
    disable_help_subcommand = true
)]
pub struct Cli {
    /// Print JSON (default when stdout is not a terminal).
    #[arg(long, global = true, conflicts_with = "text")]
    pub json: bool,
    /// Print text (default on a terminal).
    #[arg(long, global = true)]
    pub text: bool,
    /// Who is acting. Reviewer-only verbs exit 77 for agents.
    #[arg(long = "as", global = true, env = "TRV_AS", value_enum, default_value = "agent", value_name = "WHO")]
    pub actor: Actor,
    /// Central data folder (env TRV_DATA).
    #[arg(long, global = true, value_name = "DIR")]
    pub data: Option<PathBuf>,
    /// Config file (env TRV_CONFIG).
    #[arg(long, global = true, value_name = "FILE")]
    pub config: Option<PathBuf>,
    /// No output on success; the exit code tells.
    #[arg(long, global = true)]
    pub quiet: bool,
    #[command(subcommand)]
    pub noun: Noun,
}

#[derive(Subcommand, Debug)]
pub enum Noun {
    /// Reviews in the central database.
    #[command(alias = "r")]
    Review {
        #[command(subcommand)]
        verb: ReviewVerb,
    },
    /// Threads and their messages.
    #[command(alias = "t")]
    Thread {
        #[command(subcommand)]
        verb: ThreadVerb,
    },
    /// The reviewer's unsent messages.
    Draft {
        #[command(subcommand)]
        verb: DraftVerb,
    },
    /// Send drafts to the agent.
    Round {
        #[command(subcommand)]
        verb: RoundVerb,
    },
    /// Viewed marks of files.
    Viewed {
        #[command(subcommand)]
        verb: ViewedVerb,
    },
    /// Settings in the config file.
    Config {
        #[command(subcommand)]
        verb: ConfigVerb,
    },
    /// Remove old approved/closed reviews and old orphaned reviews (reviewer only).
    Prune(PruneArgs),
    /// Resolve local paths to their real paths (missing paths are returned unchanged).
    Path {
        #[arg(required = true, value_name = "PATH")]
        paths: Vec<PathBuf>,
    },
    /// The agent skill.
    Skill {
        #[command(subcommand)]
        verb: SkillVerb,
    },
    /// Print the machine-readable contract (always JSON).
    Schema,
    /// Change stream for the Tern plugin: reads `watch rv_N --since N` / `unwatch rv_N` lines on stdin.
    Watch,
}

/// The clap tree, for tests and `trv schema`.
pub fn command() -> clap::Command {
    Cli::command()
}

/// Output format chosen for this run.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Format {
    Json,
    Text,
}

pub(crate) struct Run {
    pub cli_actor: Actor,
    pub data_flag: Option<PathBuf>,
    pub config_flag: Option<PathBuf>,
    pub cwd: PathBuf,
}

impl Run {
    pub fn data(&self) -> Result<DataDir> {
        resolve_data(self.data_flag.as_deref(), &process_env)
    }

    pub fn config_with(&self, flags: &[(&str, String)]) -> Result<Config> {
        Config::load(self.data()?, self.config_flag.as_deref(), &process_env, flags)
    }

    pub fn ctx(&self) -> Result<Ctx> {
        self.ctx_with(&[])
    }

    pub fn ctx_with(&self, flags: &[(&str, String)]) -> Result<Ctx> {
        Ctx::open(self.config_with(flags)?, self.cli_actor, self.cwd.clone())
    }
}

/// Reads `--body` / `--body-file` (`-` = stdin).
pub(crate) fn read_body(body: Option<String>, file: Option<PathBuf>) -> Result<String> {
    match (body, file) {
        (Some(b), None) => Ok(b),
        (None, Some(f)) => read_text_arg(&f, "--body-file"),
        _ => Err(TrvError::invalid("pass --body TEXT or --body-file PATH (- for stdin)")),
    }
}

pub(crate) fn read_text_arg(f: &std::path::Path, flag: &str) -> Result<String> {
    let bytes = if f.as_os_str() == "-" {
        let mut buf = Vec::new();
        std::io::stdin().read_to_end(&mut buf).map_err(|e| TrvError::internal(format!("cannot read stdin: {e}")))?;
        buf
    } else {
        std::fs::read(f).map_err(|e| TrvError::not_found(format!("{flag} {}: {e}", f.display())))?
    };
    String::from_utf8(bytes).map_err(|_| TrvError::invalid(format!("{flag} is not UTF-8 text")))
}

/// Parses argv, runs the command, prints the result. Returns the exit code.
pub fn main_with_args(args: Vec<std::ffi::OsString>) -> ExitCode {
    let wants_json = args.iter().any(|a| a == "--json");
    let wants_text = args.iter().any(|a| a == "--text");
    let tty_format = if std::io::stdout().is_terminal() { Format::Text } else { Format::Json };
    let early_format = if wants_json { Format::Json } else if wants_text { Format::Text } else { tty_format };

    let cli = match Cli::try_parse_from(&args) {
        Ok(c) => c,
        Err(e) => {
            use clap::error::ErrorKind as K;
            if matches!(e.kind(), K::DisplayHelp | K::DisplayVersion | K::DisplayHelpOnMissingArgumentOrSubcommand) {
                output::raw(&e.render().to_string());
                return if e.kind() == K::DisplayHelpOnMissingArgumentOrSubcommand { ExitCode::Invalid } else { ExitCode::Ok };
            }
            let msg = e.render().to_string();
            let first = msg.lines().next().unwrap_or("bad arguments").trim_start_matches("error: ").to_string();
            let err = TrvError::invalid(first).hint("Run `trv --help`, or `trv schema` for every command.");
            output::error(&err, early_format);
            return err.kind.exit_code();
        }
    };
    let format = if cli.json || matches!(cli.noun, Noun::Schema) {
        Format::Json
    } else if cli.text {
        Format::Text
    } else {
        tty_format
    };
    let quiet = cli.quiet;
    let cwd = match std::env::current_dir() {
        Ok(d) => d,
        Err(e) => {
            let err = TrvError::internal(format!("cannot read the current folder: {e}"));
            output::error(&err, format);
            return err.kind.exit_code();
        }
    };
    let run = Run { cli_actor: cli.actor, data_flag: cli.data.clone(), config_flag: cli.config.clone(), cwd };
    let mut notes = Vec::new();
    match nouns::dispatch(&run, cli.noun, format, &mut notes) {
        Ok(out) => {
            for n in &notes {
                eprintln!("note: {n}");
            }
            if !quiet {
                output::success(out, format);
            }
            ExitCode::Ok
        }
        Err(e) => {
            for n in &notes {
                eprintln!("note: {n}");
            }
            output::error(&e, format);
            e.kind.exit_code()
        }
    }
}
