#!/usr/bin/env python3
"""
Parent-death supervisor for Cadence's external helper processes (llama-server & whisper-cli).

Modes:
  Default (stdin pipe EOF mode, used by llama-server):
    Monitors an attached parent stdin Pipe() (child gets stdin=DEVNULL).
  --stdin-passthrough (used by whisper-cli -f -):
    Forwards stdin/stdout directly to the child and monitors parent PID liveness
    (os.getppid() change or kill(ppid, 0) failure) every 40 ms.

In both modes, upon parent death (normal shutdown, crash, or SIGKILL) or SIGTERM/SIGINT,
immediately terminates the child (SIGTERM -> 0.6s grace -> SIGKILL) so no helper is orphaned.
"""

import os
import signal
import subprocess
import sys
import threading
import time


def main() -> int:
    args = sys.argv[1:]
    stdin_passthrough = False
    if args and args[0] == "--stdin-passthrough":
        stdin_passthrough = True
        args = args[1:]

    if not args:
        sys.stderr.write("Usage: cadence_llama_supervisor.py [--stdin-passthrough] <executable> [args...]\n")
        return 2

    parent_pid = os.getppid()
    if stdin_passthrough:
        proc = subprocess.Popen(
            args,
            stdin=sys.stdin,
            stdout=sys.stdout,
            stderr=sys.stderr,
            close_fds=True,
        )
    else:
        proc = subprocess.Popen(
            args,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=sys.stderr,
            close_fds=True,
        )

    stop_lock = threading.Lock()
    stopping = False

    def terminate_child() -> None:
        nonlocal stopping
        # Hold stop_lock across the full terminate/wait/kill sequence so concurrent
        # SIGTERM and parent-death triggers never race. Grace timeout (0.6s) is strictly
        # shorter than Swift's 1.2s/1.5s supervisor SIGKILL timeout.
        with stop_lock:
            if stopping:
                return
            stopping = True
            if proc.poll() is None:
                try:
                    proc.terminate()
                except ProcessLookupError:
                    return
                try:
                    proc.wait(timeout=0.6)
                except subprocess.TimeoutExpired:
                    try:
                        proc.kill()
                    except ProcessLookupError:
                        pass
                    try:
                        proc.wait(timeout=0.3)
                    except subprocess.TimeoutExpired:
                        pass

    def handle_signal(_signum, _frame) -> None:
        terminate_child()
        os._exit(0)

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    if stdin_passthrough:
        def watch_parent_pid() -> None:
            while proc.poll() is None:
                if os.getppid() != parent_pid:
                    terminate_child()
                    os._exit(0)
                if parent_pid > 1:
                    try:
                        os.kill(parent_pid, 0)
                    except ProcessLookupError:
                        terminate_child()
                        os._exit(0)
                    except PermissionError:
                        pass
                time.sleep(0.04)

        threading.Thread(target=watch_parent_pid, daemon=True).start()
    else:
        def watch_stdin() -> None:
            try:
                while True:
                    chunk = sys.stdin.buffer.read(1)
                    if not chunk:
                        break
            except Exception:
                pass
            terminate_child()
            os._exit(0)

        threading.Thread(target=watch_stdin, daemon=True).start()

    code = proc.wait()
    return int(code)


if __name__ == "__main__":
    raise SystemExit(main())
