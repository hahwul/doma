"""Exercise the actual picker on a controlling terminal, with stdout separate."""

import fcntl
import os
from pathlib import Path
import pty
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time


def controlling_terminal():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def pick(args, env, keys, expected_code, expected_output):
    master, slave = pty.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 110, 0, 0))
        before = termios.tcgetattr(slave)
        with subprocess.Popen(
            [sys.argv[1], *args], env=env, stdin=slave, stdout=subprocess.PIPE,
            stderr=slave, preexec_fn=controlling_terminal,
        ) as proc:
            try:
                screen = bytearray()
                deadline = time.monotonic() + 10
                while b"alpha" not in screen:
                    if time.monotonic() >= deadline or proc.poll() is not None:
                        raise AssertionError(f"picker did not render: {screen[-512:]!r}")
                    if select.select([master], [], [], 0.1)[0]:
                        screen.extend(os.read(master, 8192))
                os.write(master, keys)
                stdout, _ = proc.communicate(timeout=10)
                assert (proc.returncode, stdout) == (expected_code, expected_output), (
                    args, proc.returncode, stdout
                )
                assert termios.tcgetattr(slave) == before, "terminal settings changed"
            finally:
                if proc.poll() is None:
                    proc.kill()
    finally:
        os.close(master)
        os.close(slave)


with tempfile.TemporaryDirectory() as directory:
    home = Path(directory).resolve()
    env = {k: v for k, v in os.environ.items() if not k.startswith("DOMA_")}
    env.update(DOMA_HOME=str(home), TERM="xterm-256color")
    for name in ("alpha", "beta"):
        path = home / name
        path.mkdir()
        subprocess.run([sys.argv[1], "add", str(path), "-t", "work"],
                       env=env, check=True, capture_output=True, timeout=10)
    pick(["tui"], env, b"\x1b", 130, b"")
    pick(["list", "--pick", "--builtin", "-t", "work"], env, b"\x03", 130, b"")
    pick(["tui"], env, b"\r", 0, os.fsencode(home / "alpha") + b"\n")
