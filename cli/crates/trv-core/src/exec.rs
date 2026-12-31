//! The only way `trv` runs other programs: argv only (never a shell), its own
//! process group (a job object on Windows), and a timeout that kills the group.

use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
#[cfg(unix)]
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::Duration;
#[cfg(windows)]
use std::time::Instant;

use process_wrap::std::*;
use trv_contract::{Result, TrvError};

#[derive(Debug)]
pub struct Output {
    pub success: bool,
    pub code: Option<i32>,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

impl Output {
    pub fn stdout_str(&self) -> String {
        String::from_utf8_lossy(&self.stdout).into_owned()
    }
    pub fn stderr_str(&self) -> String {
        String::from_utf8_lossy(&self.stderr).trim().to_string()
    }
}

pub fn run(program: &str, args: &[&str], cwd: Option<&Path>, stdin: Option<&[u8]>, timeout: Duration) -> Result<Output> {
    let mut cmd = Command::new(program);
    cmd.args(args)
        .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("LC_ALL", "C");
    if let Some(dir) = cwd {
        cmd.current_dir(dir);
    }
    let mut wrap = CommandWrap::from(cmd);
    #[cfg(unix)]
    wrap.wrap(ProcessGroup::leader());
    #[cfg(windows)]
    wrap.wrap(JobObject);
    let mut child = wrap.spawn().map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            TrvError::internal(format!("'{program}' was not found on PATH")).hint(format!("Install {program} or add it to PATH."))
        } else {
            TrvError::internal(format!("cannot run '{program}': {e}"))
        }
    })?;

    let writer = match (stdin, child.stdin().take()) {
        (Some(data), Some(mut pipe)) => {
            let data = data.to_vec();
            Some(thread::spawn(move || {
                let _ = pipe.write_all(&data);
            }))
        }
        _ => None,
    };
    let out_reader = child.stdout().take().map(|mut p| {
        thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = p.read_to_end(&mut buf);
            buf
        })
    });
    let err_reader = child.stderr().take().map(|mut p| {
        thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = p.read_to_end(&mut buf);
            buf
        })
    });

    #[cfg(unix)]
    let status = {
        let pid = child.id();
        let (tx, rx) = mpsc::channel();
        let waiter = thread::spawn(move || {
            let _ = tx.send(child.wait());
        });
        match rx.recv_timeout(timeout) {
            Ok(Ok(status)) => status,
            Ok(Err(e)) => {
                let _ = waiter.join();
                return Err(TrvError::internal(format!("waiting for '{program}': {e}")));
            }
            Err(RecvTimeoutError::Timeout) => {
                // Kill the process group, then let the waiter reap the leader and
                // every descendant, as `ChildWrapper::kill` does.
                if let Ok(pgid) = i32::try_from(pid) {
                    unsafe {
                        libc::kill(-pgid, libc::SIGKILL);
                    }
                }
                let _ = waiter.join();
                return Err(TrvError::busy(format!(
                    "'{program} {}' did not finish within {} ms",
                    args.first().copied().unwrap_or_default(),
                    timeout.as_millis()
                ))
                .hint("Raise the limit: `trv config set limits.exec_timeout_ms 30000`"));
            }
            Err(RecvTimeoutError::Disconnected) => {
                let _ = waiter.join();
                return Err(TrvError::internal(format!("waiting for '{program}': waiter stopped")));
            }
        }
    };
    #[cfg(windows)]
    let status = {
        let deadline = Instant::now() + timeout;
        let mut sleep = Duration::from_millis(1);
        loop {
            match child.try_wait() {
                Ok(Some(status)) => break status,
                Ok(None) if Instant::now() >= deadline => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(TrvError::busy(format!(
                        "'{program} {}' did not finish within {} ms",
                        args.first().copied().unwrap_or_default(),
                        timeout.as_millis()
                    ))
                    .hint("Raise the limit: `trv config set limits.exec_timeout_ms 30000`"));
                }
                Ok(None) => {
                    thread::sleep(sleep);
                    sleep = (sleep * 2).min(Duration::from_millis(20));
                }
                Err(e) => return Err(TrvError::internal(format!("waiting for '{program}': {e}"))),
            }
        }
    };
    if let Some(w) = writer {
        let _ = w.join();
    }
    let stdout = out_reader.map(|h| h.join().unwrap_or_default()).unwrap_or_default();
    let stderr = err_reader.map(|h| h.join().unwrap_or_default()).unwrap_or_default();
    Ok(Output { success: status.success(), code: status.code(), stdout, stderr })
}
