from __future__ import annotations

import hashlib
import secrets
from datetime import datetime, timedelta, timezone
from typing import Optional, Tuple

import bcrypt
from fastapi import Depends, HTTPException, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from jose import JWTError, jwt

from server.config import get_settings
from server.database import db_cursor
from server.models import User
from server.secrets import get_jwt_secret

_bearer = HTTPBearer(auto_error=False)

# bcrypt silently truncates at 72 bytes; reject longer input up front so two
# different passwords can never verify against the same hash.
_BCRYPT_MAX_BYTES = 72


def verify_password(plain: str, hashed: str) -> bool:
    try:
        return bcrypt.checkpw(plain.encode("utf-8"), hashed.encode("utf-8"))
    except ValueError:
        return False


def hash_password(password: str) -> str:
    raw = password.encode("utf-8")
    if len(raw) > _BCRYPT_MAX_BYTES:
        raise HTTPException(400, "Password too long (max 72 bytes)")
    return bcrypt.hashpw(raw, bcrypt.gensalt()).decode("ascii")


def access_token_ttl_seconds() -> int:
    return get_settings().jwt_expire_minutes * 60


def create_access_token(user_id: int, username: str, is_admin: bool) -> str:
    settings = get_settings()
    expire = datetime.now(timezone.utc) + timedelta(minutes=settings.jwt_expire_minutes)
    payload = {
        "sub": str(user_id),
        "username": username,
        "admin": is_admin,
        "exp": expire,
    }
    return jwt.encode(payload, get_jwt_secret(), algorithm=settings.jwt_algorithm)


def decode_token(token: str) -> dict:
    settings = get_settings()
    try:
        return jwt.decode(
            token, get_jwt_secret(), algorithms=[settings.jwt_algorithm]
        )
    except JWTError as e:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired token",
        ) from e


# --- Refresh tokens ---------------------------------------------------------
#
# Opaque random tokens; only a SHA-256 of the token is stored so a leaked DB
# cannot be replayed. Each use rotates the token (old one is revoked).


def _hash_refresh(token: str) -> str:
    return hashlib.sha256(token.encode("ascii")).hexdigest()


def issue_refresh_token(user_id: int) -> str:
    settings = get_settings()
    token = secrets.token_urlsafe(48)
    expires = datetime.now(timezone.utc) + timedelta(
        days=settings.refresh_token_expire_days
    )
    with db_cursor() as cur:
        cur.execute(
            "INSERT INTO refresh_tokens (token_hash, user_id, expires_at) VALUES (?, ?, ?)",
            (_hash_refresh(token), user_id, expires.isoformat()),
        )
    return token


def rotate_refresh_token(token: str) -> Tuple[User, str]:
    """Validate ``token``, revoke it, and return (user, new_token)."""
    h = _hash_refresh(token)
    now = datetime.now(timezone.utc)
    with db_cursor() as cur:
        cur.execute(
            "SELECT user_id, expires_at, revoked FROM refresh_tokens WHERE token_hash = ?",
            (h,),
        )
        row = cur.fetchone()
        if row is None or row["revoked"]:
            raise HTTPException(401, "Invalid refresh token")
        if datetime.fromisoformat(row["expires_at"]) <= now:
            raise HTTPException(401, "Refresh token expired")
        cur.execute("UPDATE refresh_tokens SET revoked = 1 WHERE token_hash = ?", (h,))
        user_id = row["user_id"]

    user = get_user_by_id(user_id)
    if user is None:
        raise HTTPException(401, "User not found")
    return user, issue_refresh_token(user.id)


def revoke_refresh_token(token: str) -> None:
    with db_cursor() as cur:
        cur.execute(
            "UPDATE refresh_tokens SET revoked = 1 WHERE token_hash = ?",
            (_hash_refresh(token),),
        )


def purge_refresh_tokens() -> int:
    """Delete revoked or expired refresh tokens. Returns rows removed."""
    now = datetime.now(timezone.utc).isoformat()
    with db_cursor() as cur:
        cur.execute(
            "DELETE FROM refresh_tokens WHERE revoked = 1 OR expires_at <= ?", (now,)
        )
        return cur.rowcount


# --- Users ------------------------------------------------------------------


def get_user_by_id(user_id: int) -> Optional[User]:
    with db_cursor() as cur:
        cur.execute("SELECT * FROM users WHERE id = ?", (user_id,))
        row = cur.fetchone()
        return User.from_row(row) if row else None


def get_user_by_username(username: str) -> Optional[User]:
    with db_cursor() as cur:
        cur.execute(
            "SELECT * FROM users WHERE username = ? COLLATE NOCASE", (username,)
        )
        row = cur.fetchone()
        return User.from_row(row) if row else None


def authenticate_user(username: str, password: str) -> Optional[User]:
    user = get_user_by_username(username)
    if not user or not verify_password(password, user.password_hash):
        return None
    return user


def get_current_user(
    creds: Optional[HTTPAuthorizationCredentials] = Depends(_bearer),
) -> User:
    if creds is None or creds.scheme.lower() != "bearer":
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Not authenticated",
        )
    payload = decode_token(creds.credentials)
    user_id = int(payload["sub"])
    user = get_user_by_id(user_id)
    if user is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="User not found",
        )
    return user


def require_admin(user: User = Depends(get_current_user)) -> User:
    if not user.is_admin:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Admin required")
    return user
