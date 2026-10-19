"""Single entry point for weshare.exe.

    weshare.exe            -> admin GUI (which starts the server as a child)
    weshare.exe --serve    -> headless server (used by the GUI and by the
                              Windows scheduled task for autostart)
"""

from __future__ import annotations

import multiprocessing
import sys


def main() -> None:
    multiprocessing.freeze_support()
    if "--serve" in sys.argv[1:]:
        from server.cli import main as serve

        serve([a for a in sys.argv[1:] if a != "--serve"])
        return

    from admin_app.main import main as gui

    gui()


if __name__ == "__main__":
    main()
