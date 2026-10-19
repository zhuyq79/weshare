"""Where the server keeps its files.

Two locations matter:

* **home**: writable directory holding ``config.yaml``, ``data/`` (database,
  secret, uploaded files by default) and ``certs/``. Resolution order:
  ``WESHARE_HOME`` environment variable, else the folder containing the
  frozen ``weshare.exe``, else the repository root when running from source.
  Everything the user owns lives here, so copying the folder moves the
  install.
* **bundle**: read-only assets shipped with the program (``web/``,
  ``config.example.yaml``). Inside a PyInstaller one-file build that is the
  temporary extraction directory (``sys._MEIPASS``).
"""

from __future__ import annotations

import os
import sys
from pathlib import Path
from typing import Optional

_REPO_ROOT = Path(__file__).resolve().parent.parent
_home_override: Optional[Path] = None


def is_frozen() -> bool:
    return bool(getattr(sys, "frozen", False))


def set_home(path: Optional[Path]) -> None:
    """Override the home directory (CLI ``--home`` and tests)."""
    global _home_override
    _home_override = Path(path).resolve() if path else None


def home_dir() -> Path:
    if _home_override is not None:
        return _home_override
    env = os.environ.get("WESHARE_HOME")
    if env:
        return Path(env).expanduser().resolve()
    if is_frozen():
        return Path(sys.executable).resolve().parent
    return _REPO_ROOT


def bundle_dir() -> Path:
    meipass = getattr(sys, "_MEIPASS", None)
    if meipass:
        return Path(meipass)
    return _REPO_ROOT


def config_path() -> Path:
    return home_dir() / "config.yaml"


def example_config_path() -> Path:
    return bundle_dir() / "config.example.yaml"


def web_dir() -> Path:
    return bundle_dir() / "web"


def resolve_in_home(value: str) -> Path:
    """Absolute path for a config value, relative ones anchored at home."""
    p = Path(value).expanduser()
    if not p.is_absolute():
        p = home_dir() / p
    return p.resolve()
