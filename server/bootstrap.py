"""First-start setup.

:func:`bootstrap_install` turns an empty folder next to ``weshare.exe`` into a
working install: it writes ``config.yaml`` with a random admin password,
creates ``data/`` and ``certs/``, generates the session secret and the TLS
certificate, initialises the database and creates the first admin user. All
steps are idempotent, so it is safe to run on every start.
"""

from __future__ import annotations

import logging
import secrets
import string
from pathlib import Path
from typing import Optional

import yaml

from server.auth import hash_password
from server.config import Settings, get_settings, read_config_file, reload_settings
from server.database import db_cursor, init_db
from server.paths import config_path, home_dir
from server.secrets import load_or_create_jwt_secret

log = logging.getLogger("weshare.bootstrap")

# Written next to config.yaml on first start so the admin GUI can show the
# generated password once. Deleted when the user dismisses the banner.
FIRST_RUN_MARKER = "data/first-run.json"

_PASSWORD_ALPHABET = string.ascii_letters + string.digits
_CONFIG_HEADER = """\
# WeShare server configuration.
# Generated automatically on first start; edit and restart the server to apply.
# Relative paths are inside the folder that contains this file.
"""


def generate_password(length: int = 12) -> str:
    return "".join(secrets.choice(_PASSWORD_ALPHABET) for _ in range(length))


def _default_config_values() -> dict:
    s = Settings()
    return {
        "host": s.host,
        "port": s.port,
        "use_https": True,
        "data_root": s.data_root,
        "bootstrap_admin_username": s.bootstrap_admin_username,
        "bootstrap_admin_password": generate_password(),
        "allow_public_registration": False,
        "jwt_expire_minutes": s.jwt_expire_minutes,
        "refresh_token_expire_days": s.refresh_token_expire_days,
        "chunk_size_mb": s.chunk_size_mb,
        "mobile_chunk_size_mb": s.mobile_chunk_size_mb,
        "max_parallel_parts": s.max_parallel_parts,
        "upload_session_expire_hours": s.upload_session_expire_hours,
        "thumbnail_sizes": list(s.thumbnail_sizes),
        "bonjour_enabled": True,
        "ip_allowlist": [],
        "cors_origins": ["*"],
    }


def write_default_config(path: Optional[Path] = None) -> dict:
    """Create ``config.yaml`` with generated values. Returns the values."""
    path = path or config_path()
    values = _default_config_values()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".yaml.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(_CONFIG_HEADER)
        yaml.safe_dump(values, f, sort_keys=False, default_flow_style=False, allow_unicode=True)
    tmp.replace(path)
    return values


def ensure_config() -> bool:
    """Write config.yaml if missing. Returns True when it was just created."""
    path = config_path()
    if path.exists():
        return False
    values = write_default_config(path)
    reload_settings()
    marker = home_dir() / FIRST_RUN_MARKER
    marker.parent.mkdir(parents=True, exist_ok=True)
    marker.write_text(
        yaml.safe_dump(
            {
                "admin_username": values["bootstrap_admin_username"],
                "admin_password": values["bootstrap_admin_password"],
            }
        ),
        encoding="utf-8",
    )
    log.warning(
        "First start: created %s. Admin login is '%s' / '%s' (also saved in the file).",
        path, values["bootstrap_admin_username"], values["bootstrap_admin_password"],
    )
    return True


def first_run_credentials() -> Optional[dict]:
    """Generated admin credentials, until :func:`clear_first_run` is called."""
    marker = home_dir() / FIRST_RUN_MARKER
    if not marker.is_file():
        return None
    try:
        data = yaml.safe_load(marker.read_text(encoding="utf-8")) or {}
        return data if "admin_password" in data else None
    except Exception:
        return None


def clear_first_run() -> None:
    (home_dir() / FIRST_RUN_MARKER).unlink(missing_ok=True)


def ensure_data_root() -> Path:
    settings = get_settings()
    root = settings.data_root_path
    root.mkdir(parents=True, exist_ok=True)
    settings.db_path.parent.mkdir(parents=True, exist_ok=True)
    settings.tls_cert_path.parent.mkdir(parents=True, exist_ok=True)
    return root


def bootstrap_admin() -> None:
    settings = get_settings()
    ensure_data_root()
    init_db()

    with db_cursor() as cur:
        cur.execute("SELECT COUNT(*) AS c FROM users")
        count = cur.fetchone()["c"]
        if count > 0:
            return

        cur.execute(
            """
            INSERT INTO users (username, password_hash, is_admin)
            VALUES (?, ?, 1)
            """,
            (
                settings.bootstrap_admin_username,
                hash_password(settings.bootstrap_admin_password),
            ),
        )
        admin_id = cur.lastrowid

        # Default grant: admin full access to entire data root at "/"
        cur.execute(
            """
            INSERT INTO folder_grants (user_id, logical_path, physical_path, can_read, can_write)
            VALUES (?, '/', ?, 1, 1)
            """,
            (admin_id, str(settings.data_root_path)),
        )
    log.info("created admin user '%s'", settings.bootstrap_admin_username)


def bootstrap_install() -> Settings:
    """Make the home directory a complete install. Safe to call repeatedly."""
    created = ensure_config()
    settings = get_settings()
    ensure_data_root()
    load_or_create_jwt_secret(settings.jwt_secret_path)
    if settings.use_https:
        from server.tls import ensure_server_cert

        ensure_server_cert(settings)
    bootstrap_admin()
    if created:
        log.info("install bootstrapped at %s", home_dir())
    return settings
