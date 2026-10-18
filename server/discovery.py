"""Bonjour / mDNS advertisement so iOS and macOS clients can find the server.

Service type ``_weshare._tcp.local.``. TXT record carries the API version,
whether HTTPS is on, and the certificate fingerprint so a client can verify
the server it discovered is the one it paired with before sending a token.

Everything here is best effort: a failure to advertise is logged and the
server keeps running (users can still type the address manually).
"""

from __future__ import annotations

import logging
import socket
from typing import List, Optional

from server.config import Settings

log = logging.getLogger("weshare.bonjour")

SERVICE_TYPE = "_weshare._tcp.local."


def _local_ipv4s() -> List[str]:
    ips: set[str] = set()
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(("8.8.8.8", 80))
            ips.add(s.getsockname()[0])
        finally:
            s.close()
    except OSError:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127."):
                ips.add(ip)
    except OSError:
        pass
    return sorted(ips)


class BonjourAdvertiser:
    def __init__(self, settings: Settings, *, api_version: str, fingerprint: Optional[str]):
        self._settings = settings
        self._api_version = api_version
        self._fingerprint = fingerprint
        self._zc = None
        self._info = None

    def start(self) -> None:
        if not self._settings.bonjour_enabled:
            return
        try:
            from zeroconf import ServiceInfo, Zeroconf
        except ImportError:
            log.warning("zeroconf not installed; Bonjour discovery disabled")
            return

        ips = _local_ipv4s()
        if not ips:
            log.warning("no LAN IPv4 address found; Bonjour discovery disabled")
            return

        hostname = socket.gethostname().split(".")[0] or "weshare"
        name = self._settings.bonjour_name or f"{hostname} WeShare"
        props = {
            "api": self._api_version,
            "https": "1" if self._settings.use_https else "0",
            "path": "/api/v1",
        }
        if self._fingerprint:
            props["fp"] = self._fingerprint.replace(":", "").lower()

        try:
            self._info = ServiceInfo(
                SERVICE_TYPE,
                f"{name}.{SERVICE_TYPE}",
                addresses=[socket.inet_aton(ip) for ip in ips],
                port=self._settings.port,
                properties=props,
                server=f"{hostname}.local.",
            )
            self._zc = Zeroconf()
            self._zc.register_service(self._info)
            log.info("Bonjour: advertising '%s' on %s:%d", name, ", ".join(ips), self._settings.port)
        except Exception as exc:  # pragma: no cover - network dependent
            log.warning("Bonjour registration failed: %s", exc)
            self._zc = None
            self._info = None

    def stop(self) -> None:
        if self._zc is None:
            return
        try:
            if self._info is not None:
                self._zc.unregister_service(self._info)
            self._zc.close()
        except Exception as exc:  # pragma: no cover
            log.debug("Bonjour shutdown: %s", exc)
        finally:
            self._zc = None
            self._info = None
