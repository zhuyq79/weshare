"""Command line for the headless server.

    weshare.exe --serve [--home DIR] [--port N] [--host ADDR]
    python -m server     [--home DIR] [--port N] [--host ADDR]

``--home`` overrides where config.yaml/data/certs live (default: next to
the executable, or ``WESHARE_HOME``). On first start the home folder is
bootstrapped automatically; no manual setup is needed.
"""

from __future__ import annotations

import argparse
import logging
import sys
from pathlib import Path
from typing import List, Optional


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="weshare", description="WeShare LAN photo server")
    p.add_argument("--serve", action="store_true", help="run the server (default for python -m server)")
    p.add_argument("--home", type=Path, default=None, help="folder for config.yaml, data/ and certs/")
    p.add_argument("--port", type=int, default=None, help="override port from config.yaml")
    p.add_argument("--host", default=None, help="override host from config.yaml")
    p.add_argument("--log-level", default="info", choices=["debug", "info", "warning", "error"])
    return p


def parse_args(argv: Optional[List[str]] = None) -> argparse.Namespace:
    return build_parser().parse_args(argv)


def main(argv: Optional[List[str]] = None) -> None:
    args = parse_args(argv)
    logging.basicConfig(
        level=getattr(logging, args.log_level.upper()),
        format="%(levelname)s %(name)s: %(message)s",
        stream=sys.stdout,
    )

    from server.paths import set_home

    if args.home:
        set_home(args.home)

    from server.bootstrap import bootstrap_install
    from server.config import get_settings, set_settings
    from server.paths import home_dir
    from server.tls import ensure_server_cert

    # Bootstrap before uvicorn so a fresh folder gets config/cert/db first.
    bootstrap_install()
    s = get_settings()
    overrides = {}
    if args.host:
        overrides["host"] = args.host
    if args.port:
        overrides["port"] = args.port
    if overrides:
        # Keep Bonjour, server-info and logs consistent with the real bind.
        s = set_settings(s.model_copy(update=overrides))
    host, port = s.host, s.port

    import uvicorn

    kwargs = dict(host=host, port=port, reload=False, timeout_keep_alive=600, log_level=args.log_level)
    ssl_files = ensure_server_cert(s)
    if ssl_files:
        cert_file, key_file = ssl_files
        kwargs["ssl_certfile"] = cert_file
        kwargs["ssl_keyfile"] = key_file
        print(f"WeShare home: {home_dir()}")
        print(f"HTTPS enabled on https://{host}:{port}")
    else:
        print(f"WeShare home: {home_dir()}")
        print(f"HTTP on http://{host}:{port} (use_https is off)")
    sys.stdout.flush()

    from server.main import app

    uvicorn.run(app, **kwargs)


if __name__ == "__main__":
    main()
