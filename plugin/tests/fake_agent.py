#!/usr/bin/env python3
"""Scripted Tern agent for the symlink chat scenarios.

Logs START/PROMPT/PANE lines and answers waiting threads through trv.
"""
import json
import os
import re
import select
import signal
import subprocess
import sys
import termios
import time
import tty

LOG = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else "agent.log"
MODE = sys.argv[2] if len(sys.argv) > 2 else "agent"
DELAY = 0.0
if MODE.startswith("--delay="):
    DELAY = float(MODE.split("=", 1)[1])
    MODE = "agent"


def log(kind, **fields):
    parts = [kind, f"pid={os.getpid()}"]
    parts += [f"{k}={v}" for k, v in fields.items()]
    with open(LOG, "a") as f:
        f.write(" ".join(parts) + "\n")


def out(s):
    sys.stdout.write(s)
    sys.stdout.flush()


def report(state):
    out(f"\x1b]7501;state={state}\x07")


def prompt_marks():
    out("\x1b]133;A\x07>\x1b]133;B\x07")


def read_prompt(fd):
    buf = bytearray()
    in_paste = False
    while True:
        ready, _, _ = select.select([fd], [], [], 0.05)
        if not ready:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            return None
        i = 0
        while i < len(chunk):
            if chunk[i:i + 6] == b"\x1b[200~":
                in_paste = True
                i += 6
                continue
            if chunk[i:i + 6] == b"\x1b[201~":
                in_paste = False
                i += 6
                continue
            if chunk[i:i + 2] == b"\x1bE":
                buf.extend(b"\n")
                i += 2
                continue
            b = chunk[i:i + 1]
            if not in_paste and b in (b"\r", b"\n"):
                return bytes(buf)
            buf.extend(b)
            i += 1


def run_trv(args):
    env = os.environ.copy()
    return subprocess.run(
        ["trv", "--json", "--as", "agent"] + args,
        capture_output=True,
        text=True,
        timeout=15,
        env=env,
        cwd=os.getcwd(),
    )


def answer(text):
    log("PROMPT", text=repr(text))
    report("working")
    out("\r\nfake agent working\r\n")
    m = re.search(r"(rv_\d+)", text)
    if not m:
        report("done")
        return
    rv = m.group(1)
    try:
        r = run_trv(["thread", "list", rv, "--waiting"])
        threads = [t["id"] for t in json.loads(r.stdout).get("threads", [])] if r.returncode == 0 else []
        log("WAITING", rv=rv, threads=",".join(threads))
        combined = re.search(r"answer thread (c\d+) and every waiting thread", text)
        single = re.search(r"answer thread (c\d+)(?![^\n]*every waiting)", text)
        many = re.search(r"answer threads ([c\d,\s]+?) with", text)
        if combined:
            named = combined.group(1)
            reply_threads = [named] + [t for t in threads if t != named]
        else:
            if single:
                wanted = {single.group(1)}
            elif many:
                wanted = set(re.findall(r"c\d+", many.group(1)))
            else:
                wanted = None
            reply_threads = [t for t in threads if wanted is None or t in wanted]
        for t in reply_threads:
            r = run_trv(["thread", "reply", rv, t, "--outcome", "fixed", "--body", "fixed by fake agent"])
            log("REPLY", rv=rv, thread=t, rc=r.returncode)
    except Exception as e:
        log("ERROR", error=repr(e))
    report("done")
    out("\r\nfake agent answered\r\n")
    prompt_marks()


def check(kind):
    lines = open(LOG).read().splitlines()
    starts = []
    prompts = []
    for line in lines:
        if line.startswith("START "):
            starts.append(line)
        elif line.startswith("PROMPT "):
            prompts.append(line)
    def pid(line):
        m = re.search(r"pid=(\d+)", line)
        return m.group(1) if m else ""
    start_pids = [pid(s) for s in starts]
    prompt_pids = [pid(p) for p in prompts]
    ok = False
    if kind == "positive":
        ok = len(starts) == 1 and len(prompts) == 2 and prompt_pids == [start_pids[0]] * 2
    elif kind == "other":
        ok = len(starts) == 2 and len(prompts) == 1 and prompt_pids == [start_pids[1]] and prompt_pids[0] != start_pids[0]
    elif kind == "one":
        ok = len(prompts) == 1 and any(l.startswith("REPLY ") and " rc=0" in l for l in lines)
    elif kind in ("covered2", "covered3"):
        replies = {l.split("thread=")[1].split()[0] for l in lines if l.startswith("REPLY ") and " rc=0" in l and "thread=" in l}
        want = {"c1", "c2"} if kind == "covered2" else {"c1", "c2", "c3"}
        ok = len(prompts) == 1 and replies == want
    elif kind == "combined2":
        replies = {l.split("thread=")[1].split()[0] for l in lines if l.startswith("REPLY ") and " rc=0" in l and "thread=" in l}
        prompt = prompts[0] if len(prompts) == 1 else ""
        ok = len(prompts) == 1 and replies == {"c1", "c2"} and "answer thread c1 and every waiting thread" in prompt and "trv thread list" in prompt
    elif kind == "only-c2":
        replies = {l.split("thread=")[1].split()[0] for l in lines if l.startswith("REPLY ") and " rc=0" in l and "thread=" in l}
        prompt = prompts[0] if len(prompts) == 1 else ""
        ok = len(prompts) == 1 and replies == {"c2"} and "answer thread c2 and every waiting thread" in prompt
    print("PASS-42" if ok else f"FAIL starts={start_pids} prompts={prompt_pids}")
    return 0 if ok else 1


def main():
    if MODE == "check-positive":
        raise SystemExit(check("positive"))
    if MODE == "check-other":
        raise SystemExit(check("other"))
    if MODE == "check-one":
        raise SystemExit(check("one"))
    if MODE == "check-covered2":
        raise SystemExit(check("covered2"))
    if MODE == "check-covered3":
        raise SystemExit(check("covered3"))
    if MODE == "check-combined2":
        raise SystemExit(check("combined2"))
    if MODE == "check-only-c2":
        raise SystemExit(check("only-c2"))
    log("START", pane=os.environ.get("TERN_PANE", ""), cwd=os.getcwd(), pwd=os.environ.get("PWD", ""))
    if DELAY > 0:
        time.sleep(DELAY)
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    tty.setcbreak(fd)
    stopping = [False]

    def on_int(sig, frame):
        stopping[0] = True

    signal.signal(signal.SIGINT, on_int)
    try:
        out("\x1b[?2004h")
        out("\r\nfake agent ready\r\n")
        report("idle")
        prompt_marks()
        while True:
            text = read_prompt(fd)
            if text is None:
                log("EOF")
                break
            if stopping[0] and not text.strip():
                stopping[0] = False
                log("SIGINT")
                prompt_marks()
                continue
            stopping[0] = False
            if text.strip():
                answer(text.decode("utf-8", "replace"))
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
        log("EXIT")


if __name__ == "__main__":
    main()
