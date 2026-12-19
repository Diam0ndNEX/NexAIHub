"""Top processes + GPU users (M21 phase 3).

What is eating the laptop right now: the top processes by RAM and
CPU, and what holds the GPU (nvidia-smi), with an "End process"
button behind a confirmation (the app confirms; the bridge runs
taskkill).

Windows only for the real numbers — the test suite and other OSes
get ``supported: false`` and empty lists. Results are cached for a
few seconds so polling does not hammer PowerShell.
"""

from __future__ import annotations

import csv
import io
import os
import subprocess
import time

_CACHE_TTL_S = 5.0
_CREATE_NO_WINDOW = 0x08000000

# Two passes one second apart: CPU% is the delta of the process's
# total CPU seconds over the wall-clock gap, normalised per core.
_PS_SCRIPT = r"""
$first = @{}
Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
    $first[$_.Id] = $_.CPU
}
Start-Sleep -Seconds 1
$cores = [Environment]::ProcessorCount
Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
    $cpu = $_.CPU
    $prev = $first[$_.Id]
    $pct = if ($null -ne $prev -and $null -ne $cpu) {
        [math]::Round((($cpu - $prev) / 1.0 / $cores) * 100, 1)
    } else { 0 }
    [pscustomobject]@{
        id      = $_.Id
        name    = $_.Name
        ram_mb  = [math]::Round($_.WS / 1MB, 1)
        cpu_pct = $pct
    }
} | Sort-Object ram_mb -Descending | Select-Object -First 30 |
    ConvertTo-Csv -NoTypeInformation
"""


def _run(argv: list, timeout: float) -> str:
    kwargs: dict = {"capture_output": True, "text": True, "timeout": timeout}
    if os.name == "nt":
        kwargs["creationflags"] = _CREATE_NO_WINDOW
    out = subprocess.run(argv, **kwargs)
    return out.stdout or ""


def parse_process_csv(text: str) -> list:
    """Parse the ConvertTo-Csv output into public process entries."""
    processes = []
    try:
        reader = csv.DictReader(io.StringIO(text))
        for row in reader:
            try:
                processes.append({
                    "pid": int(row["id"]),
                    "name": str(row.get("name") or "")[:80],
                    "ram_mb": float(row["ram_mb"]),
                    "cpu_pct": float(row.get("cpu_pct") or 0.0),
                })
            except (KeyError, TypeError, ValueError):
                continue
    except csv.Error:
        return []
    return processes


def parse_gpu_csv(text: str) -> list:
    """Parse nvidia-smi --query-compute-apps CSV output."""
    gpu = []
    for line in text.splitlines():
        parts = [part.strip() for part in line.split(",")]
        if len(parts) < 3:
            continue
        try:
            gpu.append({"pid": int(parts[0]),
                        "name": parts[1][:80],
                        "vram_mb": float(parts[2])})
        except ValueError:
            continue
    return gpu


class ProcessMonitor:
    """Cached top-processes + GPU readers and the end-process action."""

    def __init__(self, printer=None) -> None:
        self._print = printer or (lambda line: None)
        self._cache: tuple[float, dict] | None = None

    def top(self, limit: int = 15) -> dict:
        limit = max(1, min(50, int(limit)))
        now = time.time()
        if self._cache is not None and now - self._cache[0] < _CACHE_TTL_S:
            result = dict(self._cache[1])
            result["processes"] = result["processes"][:limit]
            return result
        result = {"processes": [], "gpu": [], "supported": os.name == "nt"}
        if os.name == "nt":
            try:
                text = _run(["powershell", "-NoProfile", "-Command",
                             _PS_SCRIPT], timeout=15.0)
                result["processes"] = parse_process_csv(text)[:limit]
            except (OSError, subprocess.SubprocessError) as exc:
                self._print("[processes] powershell failed: %s" % exc)
            try:
                gpu_text = _run(["nvidia-smi", "--query-compute-apps",
                                 "pid,process_name,used_memory",
                                 "--format=csv,noheader,nounits"],
                                timeout=8.0)
                result["gpu"] = parse_gpu_csv(gpu_text)
            except (OSError, subprocess.SubprocessError):
                result["gpu"] = []   # no NVIDIA tooling: not an error
        self._cache = (now, result)
        result["processes"] = result["processes"][:limit]
        return result

    def end(self, pid) -> dict:
        """End one process (the app confirms first). Windows: taskkill."""
        if os.name != "nt":
            return {"ok": False,
                    "message": "ending processes is Windows-only"}
        try:
            pid = int(pid)
        except (TypeError, ValueError):
            return {"ok": False, "message": "pid must be a number"}
        if pid <= 0 or pid > 2 ** 31 - 1:
            return {"ok": False, "message": "pid out of range"}
        try:
            out = subprocess.run(
                ["taskkill", "/PID", str(pid), "/T", "/F"],
                capture_output=True, text=True, timeout=15.0,
                creationflags=_CREATE_NO_WINDOW)
        except (OSError, subprocess.SubprocessError) as exc:
            return {"ok": False, "message": "taskkill failed: %s" % exc}
        ok = out.returncode == 0
        self._cache = None   # the list changed
        self._print("[processes] end pid %d -> %s"
                    % (pid, "ok" if ok else "failed"))
        return {"ok": ok, "pid": pid,
                "message": (("ended process %d" % pid) if ok
                            else ("could not end process %d: %s"
                                  % (pid, (out.stderr or out.stdout
                                           or "").strip()[:200])))}