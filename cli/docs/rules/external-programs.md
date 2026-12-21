# External programs never block

**Rule**: `git` and `tern` run only through `trv-core/src/exec.rs`: argv only, own process group (job object on Windows), killed after `limits.exec_timeout_ms`.

**Why**: A hung git (credential prompt, lock) must not hang the plugin.

**Enforced by**: `scripts/check-rules.sh` bans `Command::new` elsewhere.
