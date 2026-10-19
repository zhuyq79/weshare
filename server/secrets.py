"""Server-managed signing secret for access tokens.

The JWT secret is never configured by hand. On first start the server
generates 64 random bytes, writes them to ``data/jwt_secret`` readable only
by the account running the server, and reuses that file on every later
start so restarts do not sign anyone out. Deleting the file (or calling
:func:`rotate_jwt_secret`) is the deliberate "sign everyone out" action.
"""

from __future__ import annotations

import logging
import os
import secrets as _secrets
import subprocess
import sys
import threading
from pathlib import Path
from typing import Optional

log = logging.getLogger("weshare.secrets")

MIN_SECRET_LEN = 32
_cached: Optional[str] = None
_cached_path: Optional[Path] = None
_lock = threading.Lock()


def _restrict_permissions(path: Path) -> None:
    """Best effort: make the file readable only by the current user."""
    try:
        if sys.platform == "win32":
            user = os.environ.get("USERNAME") or os.getlogin()
            # Remove inherited ACEs, then grant the current user and SYSTEM.
            subprocess.run(
                ["icacls", str(path), "/inheritance:r",
                 "/grant:r", f"{user}:(R,W)", "/grant:r", "SYSTEM:(F)"],
                check=True, capture_output=True, timeout=15,
            )
        else:
            os.chmod(path, 0o600)
    except Exception as exc:  # pragma: no cover - platform dependent
        log.warning("could not restrict permissions on %s: %s", path, exc)


def _generate() -> str:
    return _secrets.token_urlsafe(64)


def _write_atomic(path: Path, value: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="ascii") as f:
            f.write(value)
    except Exception:
        tmp.unlink(missing_ok=True)
        raise
    os.replace(tmp, path)
    _restrict_permissions(path)


def load_or_create_jwt_secret(path: Path) -> str:
    """Return the secret stored at ``path``, creating it if missing/invalid."""
    global _cached, _cached_path
    with _lock:
        if _cached is not None and _cached_path == path:
            return _cached
        value = ""
        if path.is_file():
            try:
                value = path.read_text(encoding="ascii").strip()
            except (OSError, UnicodeDecodeError) as exc:
                log.warning("unreadable secret file %s (%s); regenerating", path, exc)
                value = ""
        if len(value) < MIN_SECRET_LEN:
            if path.exists():
                log.warning("secret file %s is too short; regenerating", path)
            value = _generate()
            _write_atomic(path, value)
            log.info("generated new session secret at %s", path)
        _cached, _cached_path = value, path
        return value


def get_jwt_secret() -> str:
    from server.config import get_settings

    return load_or_create_jwt_secret(get_settings().jwt_secret_path)


def rotate_jwt_secret(path: Path) -> None:
    """Replace the secret. Every existing access token becomes invalid."""
    global _cached, _cached_path
    with _lock:
        _write_atomic(path, _generate())
        _cached, _cached_path = None, None
        log.info("session secret rotated at %s", path)


def reset_cache_for_tests() -> None:
    global _cached, _cached_path
    with _lock:
        _cached, _cached_path = None, None
