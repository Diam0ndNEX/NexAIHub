"""Network addresses: LAN IPv4s + Tailscale (CLI). Failures are ignored (return [])."""

from __future__ import annotations

import json
import os
import socket
import subprocess
import threading

_CREATE_NO_WINDOW = 0x08000000


def _run_cli(args: list, timeout: float = 3.0) -> str:
    try:
        kwargs: dict = {"capture_output": True, "text": True, "timeout": timeout}
        if os.name == "nt":
            kwargs["creationflags"] = _CREATE_NO_WINDOW
        out = subprocess.run(args, **kwargs)
        if out.returncode == 0:
            return (out.stdout or "").strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return ""


def lan_ips() -> list:
    """LAN IPv4 addresses: getaddrinfo trick + UDP-connect trick (no packet sent)."""
    ips: list = []
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127.") and ip not in ips:
                ips.append(ip)
    except OSError:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(0.5)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        if not ip.startswith("127.") and ip not in ips:
            ips.insert(0, ip)
    except OSError:
        pass
    return ips


def tailscale_ip() -> str | None:
    out = _run_cli(["tailscale", "ip", "-4"])
    for line in out.splitlines():
        line = line.strip()
        if line and line[0].isdigit():
            return line
    return None


def tailscale_dns() -> str | None:
    out = _run_cli(["tailscale", "status", "--json"], timeout=5.0)
    if not out:
        return None
    try:
        data = json.loads(out)
        name = (data.get("Self") or {}).get("DNSName") or ""
        return name.rstrip(".") or None
    except (json.JSONDecodeError, AttributeError):
        return None


class NetInfo:
    """Resolves addresses once at startup, then refreshes every 5 minutes."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._lan: list = []
        self._ts_ip: str | None = None
        self._ts_dns: str | None = None
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def refresh(self) -> None:
        lan = lan_ips()
        ts_ip = tailscale_ip()
        ts_dns = tailscale_dns()
        with self._lock:
            self._lan, self._ts_ip, self._ts_dns = lan, ts_ip, ts_dns

    def start(self) -> None:
        self.refresh()
        self._thread = threading.Thread(target=self._loop, name="nex-netinfo", daemon=True)
        self._thread.start()

    def _loop(self) -> None:
        while not self._stop.wait(300):
            self.refresh()

    def stop(self) -> None:
        self._stop.set()

    @property
    def lan(self) -> list:
        with self._lock:
            return list(self._lan)

    @property
    def ts_ip(self) -> str | None:
        with self._lock:
            return self._ts_ip

    @property
    def ts_dns(self) -> str | None:
        with self._lock:
            return self._ts_dns

    def addresses(self) -> list:
        """Address list for /v1/pair, in order: lan, tailscale,
        tailscale_dns. Hosts are deduplicated: getaddrinfo can return
        the tailnet IP among the hostname's addresses, which used to
        put the same endpoint in the list twice — the app then probed
        it twice and the duplicate showed up in the saved connection."""
        result: list = []
        seen: set = set()
        candidates = ([{"kind": "lan", "host": ip} for ip in self.lan]
                      + ([{"kind": "tailscale", "host": self.ts_ip}]
                         if self.ts_ip else [])
                      + ([{"kind": "tailscale_dns", "host": self.ts_dns}]
                         if self.ts_dns else []))
        for item in candidates:
            host = item["host"]
            if host and host not in seen:
                seen.add(host)
                result.append(item)
        return result