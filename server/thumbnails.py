"""On-demand JPEG thumbnails with an on-disk cache.

Cache key is derived from the physical path, mtime and size, so a replaced
file gets a fresh thumbnail automatically. Thumbnails live in
``data_root/.thumbs`` which is hidden from directory listings.

HEIC/HEIF (the iPhone default) is decoded through ``pillow-heif`` when it is
installed; otherwise those files return 415 and the client falls back to a
generic icon.
"""

from __future__ import annotations

import hashlib
import logging
import os
import threading
from pathlib import Path
from typing import Optional, Set

from server.acl import PathAccessError, resolve_path
from server.config import get_settings
from server.models import User
from server.storage import IMAGE_EXT

log = logging.getLogger("weshare.thumbs")

_THUMBS_DIR = ".thumbs"
_heif_registered = False
_heif_available: Optional[bool] = None

# Avoid two requests racing to generate the same thumbnail.
_inflight: Set[str] = set()
_inflight_lock = threading.Lock()
_inflight_cv = threading.Condition(_inflight_lock)


def _ensure_heif() -> bool:
    global _heif_registered, _heif_available
    if _heif_registered:
        return bool(_heif_available)
    _heif_registered = True
    try:
        from pillow_heif import register_heif_opener

        register_heif_opener()
        _heif_available = True
    except Exception as exc:  # pragma: no cover - depends on install
        log.warning("pillow-heif unavailable; HEIC thumbnails disabled: %s", exc)
        _heif_available = False
    return bool(_heif_available)


def supported_extensions() -> Set[str]:
    exts = set(IMAGE_EXT)
    if not _ensure_heif():
        exts -= {".heic", ".heif"}
    return exts


def _cache_dir() -> Path:
    d = get_settings().data_root_path / _THUMBS_DIR
    d.mkdir(parents=True, exist_ok=True)
    return d


def _cache_path(src: Path, st: os.stat_result, size: int) -> Path:
    key = f"{src}|{st.st_mtime_ns}|{st.st_size}|{size}".encode("utf-8", "surrogateescape")
    digest = hashlib.sha1(key).hexdigest()
    # Two-level fan-out keeps directory sizes sane on NTFS.
    return _cache_dir() / digest[:2] / f"{digest}.jpg"


def normalize_size(size: int) -> int:
    allowed = sorted(get_settings().thumbnail_sizes) or [256]
    for s in allowed:
        if size <= s:
            return s
    return allowed[-1]


def _render(src: Path, dest: Path, size: int) -> None:
    from PIL import Image, ImageOps

    settings = get_settings()
    _ensure_heif()
    with Image.open(src) as im:
        # Pillow decodes lazily; draft() lets JPEG decode at reduced scale.
        try:
            im.draft("RGB", (size * 2, size * 2))
        except Exception:
            pass
        im = ImageOps.exif_transpose(im)
        im.thumbnail((size, size), Image.Resampling.LANCZOS)
        if im.mode not in ("RGB", "L"):
            im = im.convert("RGB")
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_suffix(".tmp")
        im.save(tmp, "JPEG", quality=settings.thumbnail_quality, optimize=True)
        os.replace(tmp, dest)


def get_thumbnail(user: User, path: str, size: int) -> Path:
    """Return the cached thumbnail path for ``path``, rendering if needed.

    Blocking (PIL decode); call from a threadpool.
    """
    resolved = resolve_path(user, path, need_read=True)
    src = resolved.physical_path
    if not src.is_file():
        raise PathAccessError("File not found", 404)
    if src.suffix.lower() not in supported_extensions():
        raise PathAccessError("Thumbnails are only available for images", 415)

    size = normalize_size(size)
    st = src.stat()
    dest = _cache_path(src, st, size)
    if dest.is_file():
        return dest

    key = str(dest)
    with _inflight_cv:
        while key in _inflight:
            _inflight_cv.wait()
        if dest.is_file():
            return dest
        _inflight.add(key)
    try:
        _render(src, dest, size)
    except PathAccessError:
        raise
    except Exception as exc:
        log.info("thumbnail failed for %s: %s", src, exc)
        raise PathAccessError("Could not decode image", 422) from exc
    finally:
        with _inflight_cv:
            _inflight.discard(key)
            _inflight_cv.notify_all()
    return dest
