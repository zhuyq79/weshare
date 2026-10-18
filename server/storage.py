from __future__ import annotations

import hashlib
import mimetypes
import os
import shutil
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional

import aiofiles
from fastapi import UploadFile

from server.acl import PathAccessError, ResolvedPath, resolve_path
from server.config import get_settings
from server.models import User
from server.names import is_hidden_entry, sanitize_filename

IMAGE_EXT = {".jpg", ".jpeg", ".png", ".gif", ".webp", ".heic", ".heif", ".bmp", ".avif"}
VIDEO_EXT = {".mov", ".mp4", ".m4v", ".avi", ".mkv", ".webm"}

# Types Python's mimetypes table may not know on every platform.
_EXTRA_MIME = {
    ".heic": "image/heic",
    ".heif": "image/heif",
    ".avif": "image/avif",
    ".webp": "image/webp",
    ".mov": "video/quicktime",
    ".m4v": "video/x-m4v",
    ".mkv": "video/x-matroska",
    ".webm": "video/webm",
}
for _ext, _mime in _EXTRA_MIME.items():
    mimetypes.add_type(_mime, _ext)


def guess_mime(name: str) -> Optional[str]:
    ext = Path(name).suffix.lower()
    if ext in _EXTRA_MIME:
        return _EXTRA_MIME[ext]
    mime, _ = mimetypes.guess_type(name)
    return mime


def _iso_utc(ts: float) -> str:
    return (
        datetime.fromtimestamp(ts, tz=timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )


def _join_logical(logical_base: str, relative: str, name: str = "") -> str:
    rel = "/".join(p for p in (relative, name) if p).strip("/")
    logical = f"{logical_base.rstrip('/')}/{rel}".replace("//", "/")
    return logical if logical.startswith("/") else "/" + logical


def _entry_from_stat(
    name: str, is_dir: bool, st: os.stat_result, logical: str
) -> Dict[str, Any]:
    ext = Path(name).suffix.lower()
    if is_dir:
        entry_type = "directory"
    elif ext in IMAGE_EXT:
        entry_type = "image"
    elif ext in VIDEO_EXT:
        entry_type = "video"
    else:
        entry_type = "file"
    return {
        "name": name,
        "path": logical,
        "type": entry_type,
        "size": None if is_dir else st.st_size,
        "modified": _iso_utc(st.st_mtime),
        "mime_type": None if is_dir else guess_mime(name),
    }


def entry_for_path(resolved: ResolvedPath) -> Dict[str, Any]:
    p = resolved.physical_path
    try:
        st = p.stat()
    except FileNotFoundError:
        raise PathAccessError("Path not found", 404) from None
    return _entry_from_stat(p.name, p.is_dir(), st, resolved.logical_path)


def list_directory(user: User, path: str) -> Dict[str, Any]:
    resolved = resolve_path(user, path, need_read=True)
    target = resolved.physical_path

    if not target.exists():
        raise PathAccessError("Path not found", 404)
    if not target.is_dir():
        raise PathAccessError("Not a directory", 400)

    entries: List[Dict[str, Any]] = []
    try:
        with os.scandir(target) as it:
            for de in it:
                if is_hidden_entry(de.name):
                    continue
                try:
                    is_dir = de.is_dir()
                    st = de.stat()
                except OSError:
                    continue
                logical = _join_logical(
                    resolved.grant.logical_path, resolved.relative_path, de.name
                )
                entries.append(_entry_from_stat(de.name, is_dir, st, logical))
    except OSError as e:
        raise PathAccessError(str(e), 500) from e

    entries.sort(key=lambda e: (e["type"] != "directory", e["name"].lower()))

    return {
        "path": resolved.logical_path,
        "entries": entries,
        "can_write": resolved.grant.can_write,
    }


def unique_dest_path(directory: Path, filename: str, *, allow_existing: bool = False) -> Path:
    """Pick a destination inside ``directory``.

    Default behaviour renames on collision (``image (1).jpg``) because iPhones
    reuse names. With ``allow_existing`` the exact path is returned even if it
    exists (used by ``if_exists=replace``).
    """
    base = directory.resolve()
    dest = (base / filename).resolve()
    try:
        dest.relative_to(base)
    except ValueError:
        raise PathAccessError("Invalid filename", 400) from None
    if allow_existing or not dest.exists():
        return dest
    stem = Path(filename).stem
    suffix = Path(filename).suffix
    for n in range(1, 10_000):
        candidate = (base / f"{stem} ({n}){suffix}").resolve()
        if not candidate.exists():
            return candidate
    raise PathAccessError("Too many files with the same name", 400)


def get_download_path(user: User, path: str) -> ResolvedPath:
    resolved = resolve_path(user, path, need_read=True)
    if not resolved.physical_path.is_file():
        raise PathAccessError("File not found", 404)
    return resolved


def stat_path(user: User, path: str, *, with_hash: bool = False) -> Dict[str, Any]:
    resolved = resolve_path(user, path, need_read=True)
    entry = entry_for_path(resolved)
    if with_hash and entry["type"] != "directory":
        entry["sha256"] = sha256_file(resolved.physical_path)
    else:
        entry["sha256"] = None
    return entry


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(4 * 1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


async def save_upload(
    user: User,
    path: str,
    file: UploadFile,
) -> Dict[str, Any]:
    """Simple single-request upload to logical directory path."""
    dir_resolved = resolve_path(user, path, need_write=True)
    if not dir_resolved.physical_path.exists():
        dir_resolved.physical_path.mkdir(parents=True, exist_ok=True)
    if not dir_resolved.physical_path.is_dir():
        raise PathAccessError("Target is not a directory", 400)

    filename = sanitize_filename(Path(file.filename or "upload").name)
    dest = unique_dest_path(dir_resolved.physical_path, filename)

    # Stream into the hidden scratch dir, then move into place so a listing
    # never shows a partially written file.
    scratch = get_settings().data_root_path / ".uploads"
    scratch.mkdir(parents=True, exist_ok=True)
    tmp = scratch / f"simple-{uuid.uuid4()}"

    try:
        async with aiofiles.open(tmp, "wb") as out:
            while True:
                chunk = await file.read(1024 * 1024)
                if not chunk:
                    break
                await out.write(chunk)
        size = tmp.stat().st_size
        if size == 0:
            raise PathAccessError("Uploaded file is empty (0 bytes)", 400)
        shutil.move(str(tmp), str(dest))
    finally:
        tmp.unlink(missing_ok=True)

    return {
        "path": _join_logical(
            dir_resolved.grant.logical_path, dir_resolved.relative_path, dest.name
        ),
        "size": size,
        "name": dest.name,
    }


def delete_path(user: User, path: str) -> None:
    resolved = resolve_path(user, path, need_write=True)
    target = resolved.physical_path
    if not target.exists():
        raise PathAccessError("Path not found", 404)
    if target == Path(resolved.grant.physical_path).resolve():
        raise PathAccessError("Cannot delete the root of a share", 400)
    if target.is_dir():
        shutil.rmtree(target)
    else:
        target.unlink()


def mkdir(user: User, path: str) -> Dict[str, Any]:
    resolved = resolve_path(user, path, need_write=True)
    target = resolved.physical_path
    sanitize_filename(target.name)
    created = not target.exists()
    target.mkdir(parents=True, exist_ok=True)
    return {"path": resolved.logical_path, "created": created}


def move_path(user: User, src: str, dst: str) -> Dict[str, Any]:
    """Rename or move a file/folder. ``dst`` is the full new logical path."""
    s = resolve_path(user, src, need_write=True)
    d = resolve_path(user, dst, need_write=True)
    if not s.physical_path.exists():
        raise PathAccessError("Source not found", 404)
    if s.physical_path == Path(s.grant.physical_path).resolve():
        raise PathAccessError("Cannot move the root of a share", 400)
    sanitize_filename(d.physical_path.name)
    if d.physical_path.exists():
        raise PathAccessError("Destination already exists", 409)
    if not d.physical_path.parent.is_dir():
        raise PathAccessError("Destination folder does not exist", 404)
    try:
        d.physical_path.relative_to(s.physical_path)
        raise PathAccessError("Cannot move a folder into itself", 400)
    except ValueError:
        pass
    shutil.move(str(s.physical_path), str(d.physical_path))
    return {"path": d.logical_path, "name": d.physical_path.name}
