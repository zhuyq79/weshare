from __future__ import annotations

import asyncio
import ipaddress
import logging
from contextlib import asynccontextmanager
from pathlib import Path

from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from fastapi.staticfiles import StaticFiles
from starlette.concurrency import run_in_threadpool

from server.admin_routes import router as admin_router
from server.auth import purge_refresh_tokens
from server.bootstrap import bootstrap_install
from server.config import get_settings, load_settings
from server.discovery import BonjourAdvertiser
from server.multipart import sweep_expired_sessions
from server.paths import home_dir, web_dir
from server.routes import API_VERSION
from server.routes import router as api_router
from server.tls import cert_fingerprint_sha256

log = logging.getLogger("weshare")

APP_VERSION = "1.1.0"


def _client_allowed(client_ip: str, allowlist: list) -> bool:
    if not allowlist:
        return True
    try:
        addr = ipaddress.ip_address(client_ip)
    except ValueError:
        return False
    for entry in allowlist:
        try:
            if "/" in entry:
                if addr in ipaddress.ip_network(entry, strict=False):
                    return True
            elif addr == ipaddress.ip_address(entry):
                return True
        except ValueError:
            continue
    return False


def _run_sweep() -> None:
    try:
        sweep_expired_sessions()
        purge_refresh_tokens()
    except Exception as exc:  # pragma: no cover - defensive
        log.warning("maintenance sweep failed: %s", exc)


async def _sweeper(interval_minutes: int) -> None:
    interval = max(1, interval_minutes) * 60
    while True:
        await asyncio.sleep(interval)
        await run_in_threadpool(_run_sweep)


@asynccontextmanager
async def lifespan(app: FastAPI):
    settings = bootstrap_install()
    log.info("home directory: %s", home_dir())
    _run_sweep()

    fp = cert_fingerprint_sha256(settings)
    if fp:
        log.info("TLS certificate SHA-256 fingerprint: %s", fp)
        print(f"TLS certificate SHA-256 fingerprint: {fp}")

    advertiser = BonjourAdvertiser(settings, api_version=API_VERSION, fingerprint=fp)
    await run_in_threadpool(advertiser.start)
    sweeper = asyncio.create_task(_sweeper(settings.cleanup_interval_minutes))
    try:
        yield
    finally:
        sweeper.cancel()
        try:
            await sweeper
        except (asyncio.CancelledError, Exception):
            pass
        await run_in_threadpool(advertiser.stop)


def create_app() -> FastAPI:
    load_settings()
    settings = get_settings()

    app = FastAPI(
        title="Home Fileshare",
        description="LAN photo/video file server with per-user folder ACLs",
        version=APP_VERSION,
        lifespan=lifespan,
    )

    app.add_middleware(
        CORSMiddleware,
        allow_origins=settings.cors_origins,
        allow_credentials=True,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    @app.middleware("http")
    async def ip_allowlist_middleware(request: Request, call_next):
        if settings.ip_allowlist and request.url.path.startswith("/api/"):
            client = request.client.host if request.client else ""
            if not _client_allowed(client, settings.ip_allowlist):
                return JSONResponse(
                    status_code=403,
                    content={"detail": "IP not allowed"},
                )
        return await call_next(request)

    # iOS Safari aggressively caches HTML/JS/CSS for PWAs. Force revalidation so
    # users always get the latest UI without needing a private tab.
    _NO_CACHE_PATHS = {"/", "/index.html", "/app.js", "/styles.css", "/manifest.json"}

    @app.middleware("http")
    async def no_cache_static_middleware(request: Request, call_next):
        response = await call_next(request)
        path = request.url.path
        if path in _NO_CACHE_PATHS or path.endswith((".html", ".js", ".css")):
            response.headers["Cache-Control"] = "no-cache, no-store, must-revalidate"
            response.headers["Pragma"] = "no-cache"
            response.headers["Expires"] = "0"
        return response

    app.include_router(api_router)
    app.include_router(admin_router, prefix="/api/v1")

    web = web_dir()
    if web.is_dir():
        app.mount("/", StaticFiles(directory=str(web), html=True), name="web")

    return app


app = create_app()


def main(argv=None):
    """Run the server; see :mod:`server.cli` for options."""
    from server.cli import main as cli_main

    cli_main(argv)


if __name__ == "__main__":
    main()
