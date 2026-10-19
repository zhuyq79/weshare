"""Read and write config.yaml for the file share server.

Validates by constructing :class:`server.config.Settings` from the data, but
preserves the dict round-trip so unrelated keys are not lost.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any, Dict, Optional

import yaml

from server.config import Settings, read_config_file, set_settings
from server.paths import config_path


def ensure_config_exists() -> Path:
    """Create config.yaml with generated defaults if it does not exist yet."""
    from server.bootstrap import ensure_config

    ensure_config()
    return config_path()


def load_raw() -> Dict[str, Any]:
    ensure_config_exists()
    return read_config_file(config_path())


def load_settings() -> Settings:
    """Load and validate settings via the server's :class:`Settings` model."""
    settings = Settings(**load_raw())
    set_settings(settings)
    return settings


def save_settings(values: Dict[str, Any]) -> Settings:
    """Validate ``values`` then write them back to ``config.yaml``.

    Unknown keys present in the existing file are preserved.
    """
    settings = Settings(**values)

    existing = load_raw()
    merged: Dict[str, Any] = dict(existing)
    merged.update(settings.model_dump())
    # The signing secret is server-managed (data/jwt_secret); drop the
    # legacy key so it no longer lingers in config.yaml.
    merged.pop("jwt_secret", None)

    path = config_path()
    tmp = path.with_suffix(".yaml.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        yaml.safe_dump(
            merged,
            f,
            sort_keys=False,
            default_flow_style=False,
            allow_unicode=True,
        )
    tmp.replace(path)
    set_settings(settings)
    return settings


def db_path_for(settings: Optional[Settings] = None) -> Path:
    """Return the absolute SQLite path for the given (or loaded) settings."""
    s = settings or load_settings()
    return s.db_path


# Backwards-compatible module attribute used by the GUI for display.
CONFIG_PATH = config_path()
