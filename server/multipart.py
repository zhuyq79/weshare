"""Resumable chunked uploads.

Flow: ``initiate_upload`` creates a session and a scratch directory under
``data_root/.uploads/<upload_id>``; clients ``PUT`` parts in any order (and in
parallel); ``complete_upload`` verifies every part is on disk, merges them,
optionally checks a SHA-256, and moves the result into place.

Concurrency notes
-----------------
Parts may arrive concurrently. The ``parts_received`` column is only a hint
for resume; the part files on disk are the source of truth at completion.
Updates to the column are done in a single ``BEGIN IMMEDIATE`` transaction
with no awaits in between so two concurrent writers cannot overwrite each
other's progress.
"""

from __future__ import annotations

import hashlib
import json
import logging
import math
import os
import shutil
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional

import aiofiles
from starlette.concurrency import run_in_threadpool

from server.acl import PathAccessError, resolve_path
from server.config import get_settings
from server.database import db_cursor
from server.models import UploadSession, User
from server.names import sanitize_filename
from server.storage import unique_dest_path

log = logging.getLogger("weshare.upload")

_UPLOADS_TMP = ".uploads"
_PART_FMT = "part_{:05d}"


def _tmp_dir() -> Path:
    settings = get_settings()
    d = settings.data_root_path / _UPLOADS_TMP
    d.mkdir(parents=True, exist_ok=True)
    return d


def _session_dir(upload_id: str) -> Path:
    return _tmp_dir() / upload_id


def _part_path(session_dir: Path, n: int) -> Path:
    return session_dir / _PART_FMT.format(n)


def _is_mobile_user_agent(user_agent: str) -> bool:
    ua = user_agent.lower()
    return any(token in ua for token in ("iphone", "ipad", "ipod", "android", "mobile"))


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _iso_z(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).replace(microsecond=0).isoformat().replace(
        "+00:00", "Z"
    )


def choose_chunk_size(requested: Optional[int], *, mobile: bool) -> int:
    """Clamp a client-requested chunk size, or fall back to UA-based defaults."""
    settings = get_settings()
    if requested is None:
        return settings.mobile_chunk_size_bytes if mobile else settings.chunk_size_bytes
    lo = settings.min_chunk_size_bytes
    hi = settings.chunk_size_bytes
    return max(lo, min(hi, int(requested)))


def _destination_dir(session: UploadSession, user: User):
    """Re-resolve the target directory (grants may have changed since initiate)."""
    parent_rel = str(Path(session.relative_path).parent)
    if parent_rel == ".":
        upload_dir = session.logical_path
    else:
        upload_dir = f"{session.logical_path.rstrip('/')}/{parent_rel}"
    return resolve_path(user, upload_dir, need_write=True)


def _logical_for(dir_resolved, filename: str) -> str:
    rel = f"{dir_resolved.relative_path}/{filename}".strip("/")
    logical = f"{dir_resolved.grant.logical_path.rstrip('/')}/{rel}".replace("//", "/")
    return logical if logical.startswith("/") else "/" + logical


def initiate_upload(
    user: User,
    logical_dir: str,
    relative_filename: str,
    total_size: int,
    *,
    requested_chunk_size: Optional[int] = None,
    mobile: bool = False,
    if_exists: str = "rename",
) -> Dict[str, Any]:
    settings = get_settings()
    dir_resolved = resolve_path(user, logical_dir, need_write=True)
    filename = sanitize_filename(relative_filename)

    if if_exists not in ("rename", "skip", "replace"):
        raise PathAccessError("if_exists must be rename, skip or replace", 400)

    chunk_size = choose_chunk_size(requested_chunk_size, mobile=mobile)
    total_parts = 0 if total_size <= 0 else max(1, math.ceil(total_size / chunk_size))
    expires = _now() + timedelta(hours=settings.upload_session_expire_hours)

    existing = dir_resolved.physical_path / filename
    if if_exists == "skip" and existing.exists():
        return {
            "upload_id": None,
            "chunk_size": chunk_size,
            "total_parts": total_parts,
            "unknown_size": total_parts == 0,
            "max_parallel_parts": settings.max_parallel_parts,
            "expires_at": _iso_z(expires),
            "skipped": True,
            "path": _logical_for(dir_resolved, filename),
        }

    rel = f"{dir_resolved.relative_path}/{filename}".strip("/")
    upload_id = str(uuid.uuid4())

    with db_cursor() as cur:
        cur.execute(
            """
            INSERT INTO upload_sessions
            (upload_id, user_id, logical_path, relative_path, filename, total_size,
             chunk_size, total_parts, parts_received, status, expires_at, if_exists)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, '[]', 'active', ?, ?)
            """,
            (
                upload_id,
                user.id,
                dir_resolved.grant.logical_path,
                rel,
                filename,
                total_size,
                chunk_size,
                total_parts,
                expires.isoformat(),
                if_exists,
            ),
        )

    _session_dir(upload_id).mkdir(parents=True, exist_ok=True)

    return {
        "upload_id": upload_id,
        "chunk_size": chunk_size,
        "total_parts": total_parts,
        "unknown_size": total_parts == 0,
        "max_parallel_parts": settings.max_parallel_parts,
        "expires_at": _iso_z(expires),
        "skipped": False,
        "path": None,
    }


def get_session(upload_id: str, user_id: int) -> UploadSession:
    with db_cursor() as cur:
        cur.execute(
            "SELECT * FROM upload_sessions WHERE upload_id = ? AND user_id = ?",
            (upload_id, user_id),
        )
        row = cur.fetchone()
    if not row:
        raise PathAccessError("Upload session not found", 404)
    session = UploadSession.from_row(row)
    if session.status != "active":
        raise PathAccessError(f"Upload session is {session.status}", 410)
    if session.expires_at <= _now():
        _expire_session(session.upload_id)
        raise PathAccessError("Upload session expired", 410)
    return session


def get_session_status(upload_id: str, user: User) -> Dict[str, Any]:
    session = get_session(upload_id, user.id)
    on_disk = _parts_on_disk(_session_dir(upload_id))
    return {
        "upload_id": session.upload_id,
        "filename": session.filename,
        "total_size": session.total_size,
        "chunk_size": session.chunk_size,
        "total_parts": session.total_parts,
        "parts_received": sorted(on_disk),
        "status": session.status,
        "expires_at": _iso_z(session.expires_at),
    }


def _parts_on_disk(session_dir: Path) -> List[int]:
    if not session_dir.is_dir():
        return []
    out: List[int] = []
    with os.scandir(session_dir) as it:
        for e in it:
            if e.name.startswith("part_") and not e.name.endswith(".tmp"):
                try:
                    out.append(int(e.name[5:]))
                except ValueError:
                    continue
    return out


def _expected_part_len(session: UploadSession, part_number: int) -> int:
    if part_number < session.total_parts:
        return session.chunk_size
    return session.total_size - (session.total_parts - 1) * session.chunk_size


def _record_part(upload_id: str, part_number: int) -> List[int]:
    """Atomically add ``part_number`` to parts_received; return the new list."""
    with db_cursor() as cur:
        cur.execute("BEGIN IMMEDIATE")
        cur.execute(
            "SELECT parts_received FROM upload_sessions WHERE upload_id = ?",
            (upload_id,),
        )
        row = cur.fetchone()
        parts = set(json.loads(row["parts_received"])) if row else set()
        parts.add(part_number)
        result = sorted(parts)
        cur.execute(
            "UPDATE upload_sessions SET parts_received = ? WHERE upload_id = ?",
            (json.dumps(result), upload_id),
        )
    return result


async def save_part(
    user: User,
    upload_id: str,
    part_number: int,
    data: bytes,
) -> Dict[str, Any]:
    session = get_session(upload_id, user.id)
    if part_number < 1:
        raise PathAccessError("Invalid part number", 400)

    if session.total_parts == 0:
        # Unknown total size: any non-empty part up to chunk_size is fine.
        if not data:
            raise PathAccessError("Empty part", 400)
        if len(data) > session.chunk_size:
            raise PathAccessError(f"Part too large: max {session.chunk_size} bytes", 400)
    else:
        if part_number > session.total_parts:
            raise PathAccessError(
                f"Invalid part number: session has {session.total_parts} parts", 400
            )
        expected = _expected_part_len(session, part_number)
        if len(data) != expected:
            raise PathAccessError(
                f"Part {part_number} size mismatch: expected {expected}, got {len(data)}",
                400,
            )

    session_dir = _session_dir(upload_id)
    session_dir.mkdir(parents=True, exist_ok=True)
    final = _part_path(session_dir, part_number)
    tmp = final.with_suffix(".tmp")

    # Write to a temp name and rename so a half-written part never counts.
    async with aiofiles.open(tmp, "wb") as f:
        await f.write(data)
    os.replace(tmp, final)

    parts = _record_part(upload_id, part_number)
    return {
        "part_number": part_number,
        "parts_received": parts,
        "complete": session.total_parts > 0 and len(parts) >= session.total_parts,
    }


def _merge_parts(session_dir: Path, total_parts: int, merged: Path) -> str:
    """Concatenate parts into ``merged`` and return the hex SHA-256. Blocking."""
    h = hashlib.sha256()
    with open(merged, "wb") as out:
        for n in range(1, total_parts + 1):
            with open(_part_path(session_dir, n), "rb") as inp:
                while True:
                    chunk = inp.read(4 * 1024 * 1024)
                    if not chunk:
                        break
                    h.update(chunk)
                    out.write(chunk)
    return h.hexdigest()


async def complete_upload(
    user: User,
    upload_id: str,
    final_parts: Optional[int] = None,
    sha256: Optional[str] = None,
) -> Dict[str, Any]:
    session = get_session(upload_id, user.id)
    session_dir = _session_dir(upload_id)

    if session.total_parts == 0:
        if not final_parts or final_parts < 1:
            raise PathAccessError("final_parts required for unknown-size upload", 400)
        total_parts = final_parts
    else:
        total_parts = session.total_parts

    on_disk = set(_parts_on_disk(session_dir))
    missing = [n for n in range(1, total_parts + 1) if n not in on_disk]
    if missing:
        preview = ", ".join(str(n) for n in missing[:10])
        more = f" (+{len(missing) - 10} more)" if len(missing) > 10 else ""
        raise PathAccessError(
            f"Missing parts: have {len(on_disk)}, need {total_parts}; missing {preview}{more}",
            400,
        )

    dir_resolved = _destination_dir(session, user)
    dest_dir = dir_resolved.physical_path
    dest_dir.mkdir(parents=True, exist_ok=True)

    candidate = dest_dir / session.filename
    if session.if_exists == "skip" and candidate.exists():
        # The file appeared after initiate; honour "skip" and discard the upload.
        await run_in_threadpool(shutil.rmtree, session_dir, True)
        _set_status(upload_id, "completed")
        return {
            "path": _logical_for(dir_resolved, candidate.name),
            "size": candidate.stat().st_size,
            "name": candidate.name,
        }
    if session.if_exists == "replace":
        dest = unique_dest_path(dest_dir, session.filename, allow_existing=True)
    else:
        dest = unique_dest_path(dest_dir, session.filename)

    merged = session_dir / "merged.bin"
    digest = await run_in_threadpool(_merge_parts, session_dir, total_parts, merged)

    if sha256 and digest.lower() != sha256.lower():
        merged.unlink(missing_ok=True)
        raise PathAccessError(
            "Checksum mismatch: re-upload the affected parts and complete again", 400
        )

    # Same volume in the normal case, so this is an atomic rename.
    await run_in_threadpool(shutil.move, str(merged), str(dest))
    size = dest.stat().st_size
    await run_in_threadpool(shutil.rmtree, session_dir, True)
    _set_status(upload_id, "completed")

    return {
        "path": _logical_for(dir_resolved, dest.name),
        "size": size,
        "name": dest.name,
        "sha256": digest,
    }


def _set_status(upload_id: str, status: str) -> None:
    with db_cursor() as cur:
        cur.execute(
            "UPDATE upload_sessions SET status = ? WHERE upload_id = ?",
            (status, upload_id),
        )


def _expire_session(upload_id: str) -> None:
    _set_status(upload_id, "expired")
    shutil.rmtree(_session_dir(upload_id), ignore_errors=True)


def abort_upload(user: User, upload_id: str) -> None:
    with db_cursor() as cur:
        cur.execute(
            "SELECT status FROM upload_sessions WHERE upload_id = ? AND user_id = ?",
            (upload_id, user.id),
        )
        row = cur.fetchone()
    if not row:
        raise PathAccessError("Upload session not found", 404)
    if row["status"] == "active":
        _set_status(upload_id, "aborted")
    shutil.rmtree(_session_dir(upload_id), ignore_errors=True)


def sweep_expired_sessions() -> int:
    """Expire stale sessions and delete their scratch dirs. Returns count removed.

    Also removes orphan directories under ``.uploads`` that have no active
    session row (e.g. left over from a crash).
    """
    now_iso = _now().isoformat()
    removed = 0
    with db_cursor() as cur:
        cur.execute(
            "SELECT upload_id FROM upload_sessions WHERE status = 'active' AND expires_at <= ?",
            (now_iso,),
        )
        stale = [r["upload_id"] for r in cur.fetchall()]
        if stale:
            cur.executemany(
                "UPDATE upload_sessions SET status = 'expired' WHERE upload_id = ?",
                [(s,) for s in stale],
            )
        cur.execute("SELECT upload_id FROM upload_sessions WHERE status = 'active'")
        active = {r["upload_id"] for r in cur.fetchall()}
        # Finished/aborted rows older than the session TTL are just noise.
        cur.execute(
            "DELETE FROM upload_sessions WHERE status != 'active' AND expires_at <= ?",
            (now_iso,),
        )

    for upload_id in stale:
        shutil.rmtree(_session_dir(upload_id), ignore_errors=True)
        removed += 1

    tmp = _tmp_dir()
    stale_before = (
        _now() - timedelta(hours=get_settings().upload_session_expire_hours)
    ).timestamp()
    try:
        with os.scandir(tmp) as it:
            for e in it:
                if e.is_dir() and e.name not in active:
                    shutil.rmtree(e.path, ignore_errors=True)
                    removed += 1
                elif e.is_file() and e.stat().st_mtime < stale_before:
                    # Abandoned simple-upload scratch file (crash mid-stream).
                    try:
                        os.unlink(e.path)
                        removed += 1
                    except OSError:
                        pass
    except OSError as exc:
        log.warning("sweep: cannot scan %s: %s", tmp, exc)

    if removed:
        log.info("sweep: removed %d stale upload session(s)", removed)
    return removed
