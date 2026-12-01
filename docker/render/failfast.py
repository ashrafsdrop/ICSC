#!/usr/bin/env python3
"""supervisord event listener: fail the container instead of serving half-dead.

supervisord restarts a crashed child a limited number of times. This listener
watches the event stream and, if a supervised service either exits
unexpectedly, dies before it has stayed up for `startsecs` (BACKOFF), or
exhausts its restart budget (FATAL), it writes /tmp/gateway-fatal and sends
SIGUSR1 to PID 1.

BACKOFF matters: supervisord only emits PROCESS_STATE_EXITED once a child has
reached RUNNING. A process that dies while it is still STARTING transitions to
BACKOFF instead, so without subscribing to that event a SIGKILL during startup
would be silently retried instead of failing the container.

The entrypoint (PID 1) then shuts the container down with exit code 70, so
Render treats the instance as failed and restarts/redeploys it. Without this, a
crash-looping CTFd would sit behind a healthy-looking nginx.

SIGUSR1 (not SIGTERM) is used deliberately: the entrypoint treats SIGTERM as a
clean operator shutdown and exits 0.

A *normal* shutdown is never reported here: supervisord emits
PROCESS_STATE_STOPPING/STOPPED when it stops children itself, and the
`expected` flag is 1 for those.
"""

from __future__ import annotations

import os
import signal
import sys

FATAL_MARKER = "/tmp/gateway-fatal"
IGNORED_PROGRAMS = {"failfast"}


def _send(payload: str) -> None:
    sys.stdout.write(payload)
    sys.stdout.flush()


def _read_event() -> tuple[dict[str, str], dict[str, str]] | None:
    header_line = sys.stdin.readline()
    if not header_line:
        return None
    header = {}
    for part in header_line.strip().split():
        if ":" in part:
            key, value = part.split(":", 1)
            header[key] = value
    try:
        length = int(header.get("len", "0"))
    except ValueError:
        length = 0
    body = sys.stdin.read(length)
    # Supervisor event payloads are a single line of space-separated
    # key:value pairs (processname:ctfd groupname:ctfd expected:0 ...).
    payload = {}
    for token in body.split():
        if ":" in token:
            key, value = token.split(":", 1)
            payload[key] = value
    return header, payload


def main() -> int:
    _send("READY\n")

    while True:
        event = _read_event()
        if event is None:
            break
        header, payload = event

        # Acknowledge the event so supervisord keeps feeding this listener.
        _send("RESULT 2\nOK")

        name = header.get("eventname", "")
        program = payload.get("processname", "?")
        group = payload.get("groupname", "?")
        expected = payload.get("expected", "0") == "1"

        if program in IGNORED_PROGRAMS:
            continue
        # BACKOFF is an unexpected death during STARTING (supervisord does not
        # emit EXITED until the child has reached RUNNING). FATAL is an
        # exhausted restart budget / spawn failure. Both are unrecoverable for
        # this deployment: Render should restart the whole instance.
        if name in ("PROCESS_STATE_FATAL", "PROCESS_STATE_BACKOFF") or (
            name == "PROCESS_STATE_EXITED" and not expected
        ):
            message = (
                f"supervised service '{group}:{program}' failed "
                f"({name}, expected={expected}, pid={payload.get('pid', '?')}); "
                "shutting the container down\n"
            )
            try:
                with open(FATAL_MARKER, "w", encoding="utf-8") as marker:
                    marker.write(message)
            except OSError:
                pass
            sys.stderr.write(f"[gateway] {message}")
            sys.stderr.flush()
            try:
                os.kill(1, signal.SIGUSR1)
            except OSError:
                pass
            return 0

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
