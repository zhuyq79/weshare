# -*- mode: python ; coding: utf-8 -*-
# PyInstaller spec for the single weshare executable (admin GUI + server).
#
# Build from the repo root on the target OS:
#     scripts\build_exe.ps1            (Windows; produces dist\weshare.exe)
#     pyinstaller build.spec           (any OS, for testing the bundle)
#
# The exe is self-contained: it bundles the web UI, the PowerShell helper
# scripts and the customtkinter theme assets. At runtime it writes
# config.yaml, data/ and certs/ next to itself (see server/paths.py).

import os
import sys
from pathlib import Path

from PyInstaller.utils.hooks import collect_submodules

ROOT = Path(SPECPATH).resolve()

datas = [
    (str(ROOT / "web"), "web"),
    (str(ROOT / "scripts"), "scripts"),
    (str(ROOT / "config.example.yaml"), "."),
]

try:
    import customtkinter

    datas.append((os.path.dirname(customtkinter.__file__), "customtkinter"))
except ImportError:
    pass

hiddenimports = (
    collect_submodules("uvicorn")
    + collect_submodules("zeroconf")
    + collect_submodules("pillow_heif")
    + [
        "bcrypt",
        "jose.backends.cryptography_backend",
        "multipart",
        "python_multipart",
        "server.cli",
        "server.secrets",
        "server.thumbnails",
        "server.discovery",
        "admin_app.main",
    ]
)

# Optional icon: converted from the web app icon when Pillow is available.
icon = None
try:
    from PIL import Image

    src = ROOT / "web" / "icon-192.png"
    if src.is_file():
        out = ROOT / "build" / ("weshare.ico" if sys.platform == "win32" else "weshare.icns")
        out.parent.mkdir(parents=True, exist_ok=True)
        img = Image.open(src).convert("RGBA").resize((256, 256))
        if sys.platform == "win32":
            img.save(out, sizes=[(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
            icon = str(out)
        elif sys.platform == "darwin":
            # PyInstaller accepts PNG on macOS and converts it itself.
            icon = str(src)
except Exception:
    icon = None

a = Analysis(
    [str(ROOT / "weshare.py")],
    pathex=[str(ROOT)],
    binaries=[],
    datas=datas,
    hiddenimports=hiddenimports,
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=["tkinter.test", "unittest", "pytest"],
    noarchive=False,
)

pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    a.binaries,
    a.datas,
    [],
    name="weshare",
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=False,
    runtime_tmpdir=None,
    console=False,          # GUI app; --serve child inherits the parent's pipes
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
    icon=icon,
)
