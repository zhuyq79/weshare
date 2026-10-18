"""Filename validation that is safe on Windows (NTFS) as well as POSIX.

The server stores files on a Windows host, so a name that is perfectly legal
on iOS/macOS (``photo:1.jpg``, ``CON.txt``, ``name.``) can fail or, worse,
create an NTFS alternate data stream. Everything that goes on disk passes
through :func:`sanitize_filename` first.
"""

from __future__ import annotations

import re
import unicodedata

from server.acl import RESERVED_DIRS, PathAccessError

MAX_NAME_LEN = 200

_ILLEGAL_CHARS = re.compile(r'[<>:"/\\|?*\x00-\x1f\x7f]')
_RESERVED_NAMES = {
    "CON", "PRN", "AUX", "NUL",
    *(f"COM{i}" for i in range(1, 10)),
    *(f"LPT{i}" for i in range(1, 10)),
}


def sanitize_filename(name: str) -> str:
    """Return ``name`` if it is a safe single path component, else raise 400.

    Only the final component is considered: any directory part is rejected
    rather than stripped so a client bug surfaces instead of silently
    uploading into the wrong place.
    """
    if name is None:
        raise PathAccessError("Filename is required", 400)
    name = unicodedata.normalize("NFC", name).strip()
    if not name or name in (".", ".."):
        raise PathAccessError("Invalid filename", 400)
    if "/" in name or "\\" in name:
        raise PathAccessError("Filename must not contain path separators", 400)
    if _ILLEGAL_CHARS.search(name):
        raise PathAccessError(
            'Filename contains characters not allowed on Windows (<>:"/\\|?*)', 400
        )
    if name[-1] in (".", " "):
        raise PathAccessError("Filename must not end with a dot or space", 400)
    stem = name.split(".", 1)[0].upper()
    if stem in _RESERVED_NAMES:
        raise PathAccessError(f"'{name}' is a reserved name on Windows", 400)
    if len(name.encode("utf-8")) > MAX_NAME_LEN * 2 or len(name) > MAX_NAME_LEN:
        raise PathAccessError(f"Filename longer than {MAX_NAME_LEN} characters", 400)
    if name in RESERVED_DIRS:
        raise PathAccessError("Reserved name", 400)
    return name


def is_hidden_entry(name: str) -> bool:
    return name in RESERVED_DIRS
