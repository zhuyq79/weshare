"""Resolve real on-disk paths for the install.

Everything is anchored at :func:`server.paths.home_dir`: the folder holding
``weshare.exe`` (or the repo root in development, or ``WESHARE_HOME``).
"""

from __future__ import annotations

from pathlib import Path

from server.config import Settings
from server.paths import home_dir, is_frozen, resolve_in_home  # noqa: F401

__all__ = ["install_root", "is_frozen", "resolved_db_path", "resolved_data_root"]


def install_root() -> Path:
    """Return the writable install directory (config.yaml, data/, certs/)."""
    return home_dir()


def resolved_db_path(settings: Settings) -> Path:
    return settings.db_path


def resolved_data_root(settings: Settings) -> Path:
    return settings.data_root_path
