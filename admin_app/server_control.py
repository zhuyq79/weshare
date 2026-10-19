"""Run the file share server as a managed subprocess.

The admin app spawns the embedded server (``weshare.exe --serve`` when
frozen, ``python -m server`` from source) and pipes combined stdout/stderr
into an in-memory ring buffer that the UI tails.
"""

from __future__ import annotations

import os
import subprocess
import sys
import threading
from collections import deque
from typing import Callable, Deque, List, Optional

from admin_app.paths import install_root, is_frozen

REPO_ROOT = install_root()

LogCallback = Callable[[str], None]


def server_command() -> List[str]:
    """Command that runs the headless server with the same code as this app."""
    if is_frozen():
        return [sys.executable, "--serve"]
    return [sys.executable, "-m", "server"]


class ServerProcess:
    """Manages the lifecycle of a uvicorn subprocess."""

    LOG_LIMIT = 1000

    def __init__(self) -> None:
        self._proc: Optional[subprocess.Popen] = None
        self._reader: Optional[threading.Thread] = None
        self._buf: Deque[str] = deque(maxlen=self.LOG_LIMIT)
        self._lock = threading.Lock()
        self._on_log: Optional[LogCallback] = None
        self._on_exit: Optional[LogCallback] = None

    # ---- public API ----------------------------------------------------

    def is_running(self) -> bool:
        p = self._proc
        return p is not None and p.poll() is None

    def set_callbacks(
        self,
        on_log: Optional[LogCallback] = None,
        on_exit: Optional[LogCallback] = None,
    ) -> None:
        self._on_log = on_log
        self._on_exit = on_exit

    def get_logs(self) -> List[str]:
        with self._lock:
            return list(self._buf)

    def clear_logs(self) -> None:
        with self._lock:
            self._buf.clear()

    def start(self, host: str, port: int, settings=None) -> None:
        if self.is_running():
            return

        # The child bootstraps itself (config, cert, DB) and reads everything
        # else from config.yaml in the shared home directory.
        cmd = server_command() + [
            "--home", str(REPO_ROOT),
            "--host", host,
            "--port", str(port),
        ]

        env = os.environ.copy()
        env.setdefault("PYTHONUNBUFFERED", "1")
        env["WESHARE_HOME"] = str(REPO_ROOT)

        creationflags = 0
        if sys.platform == "win32":
            # Hide the spawned console window and make it killable as a group.
            creationflags = (
                subprocess.CREATE_NO_WINDOW  # type: ignore[attr-defined]
                | subprocess.CREATE_NEW_PROCESS_GROUP  # type: ignore[attr-defined]
            )

        self._buf.clear()
        self._append_log(f"$ {' '.join(cmd)}")

        self._proc = subprocess.Popen(
            cmd,
            cwd=str(REPO_ROOT),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL,
            env=env,
            creationflags=creationflags,
            bufsize=1,
            text=True,
            encoding="utf-8",
            errors="replace",
        )

        self._reader = threading.Thread(
            target=self._pump, name="uvicorn-log-reader", daemon=True
        )
        self._reader.start()

    def stop(self, timeout: float = 8.0) -> None:
        p = self._proc
        if p is None or p.poll() is not None:
            return

        try:
            if sys.platform == "win32":
                # Try graceful shutdown first via CTRL_BREAK to the group.
                try:
                    p.send_signal(subprocess.signal.CTRL_BREAK_EVENT)
                except Exception:
                    p.terminate()
            else:
                p.terminate()
            p.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            p.kill()
            try:
                p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass

    def restart(self, host: str, port: int, settings=None) -> None:
        self.stop()
        self.start(host, port, settings)

    # ---- internal ------------------------------------------------------

    def _append_log(self, line: str) -> None:
        with self._lock:
            self._buf.append(line)
        if self._on_log:
            try:
                self._on_log(line)
            except Exception:
                pass

    def _pump(self) -> None:
        p = self._proc
        if p is None or p.stdout is None:
            return
        try:
            for raw in p.stdout:
                self._append_log(raw.rstrip("\r\n"))
        except Exception as e:
            self._append_log(f"[log reader error] {e}")
        finally:
            code = p.wait()
            self._append_log(f"[server exited with code {code}]")
            if self._on_exit:
                try:
                    self._on_exit(f"exit {code}")
                except Exception:
                    pass
