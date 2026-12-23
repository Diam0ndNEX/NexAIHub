"""System sampler: GPU (nvidia-smi), CPU, RAM, battery. Windows via ctypes, degrades to null."""

from __future__ import annotations

import ctypes
import json
import os
import shutil
import subprocess
import threading
import time
from collections import deque

_SAMPLE_INTERVAL = 2.0          # seconds between samples
_HISTORY_SECONDS = 30 * 60      # fine ring buffer: 30 minutes
_MAX_SAMPLES = int(_HISTORY_SECONDS / _SAMPLE_INTERVAL)  # 900
# M21 phase 2: 24 hours of history for the Stats zoom. Keeping every
# 2 s sample for a day would be 43k entries, so a COARSE sample is
# kept every _COARSE_EVERY fine ones (30 s) for a full day (2880).
_COARSE_EVERY = 15
_COARSE_SECONDS = 24 * 3600
_COARSE_MAX = _COARSE_SECONDS // int(_SAMPLE_INTERVAL * _COARSE_EVERY)
_SAVE_EVERY_S = 300.0           # the 24 h graph survives a restart
_CREATE_NO_WINDOW = 0x08000000

_SMI_FIELDS = ("name,utilization.gpu,memory.used,memory.total,"
               "temperature.gpu,power.draw")
# Not every driver knows these, and one unknown name fails the whole call.
_SMI_MORE = ",clocks.sm,clocks_throttle_reasons.active"


def slowed_by(reasons: str) -> str | None:
    """What holds the GPU back, from nvidia-smi's bit field: "heat",
    "power" (its power limit, normal under full load) or None."""
    try:
        bits = int(reasons.strip(), 16)
    except ValueError:
        return None
    if bits & (0x20 | 0x40):
        return "heat"
    return "power" if bits & (0x04 | 0x80) else None


class _IfRow(ctypes.Structure):
    """MIB_IF_ROW2, one network adapter."""
    _fields_ = [("luid", ctypes.c_uint64), ("index", ctypes.c_uint32),
                ("guid", ctypes.c_byte * 16), ("alias", ctypes.c_uint16 * 257),
                ("description", ctypes.c_uint16 * 257),
                ("address_length", ctypes.c_uint32),
                ("address", ctypes.c_byte * 32),
                ("permanent", ctypes.c_byte * 32), ("mtu", ctypes.c_uint32),
                ("type", ctypes.c_uint32), ("tunnel", ctypes.c_uint32),
                ("media", ctypes.c_uint32), ("medium", ctypes.c_uint32),
                ("access", ctypes.c_uint32), ("direction", ctypes.c_uint32),
                ("flags", ctypes.c_uint8), ("oper", ctypes.c_uint32),
                ("admin", ctypes.c_uint32), ("connected", ctypes.c_uint32),
                ("network", ctypes.c_byte * 16),
                ("connection", ctypes.c_uint32),
                ("send_speed", ctypes.c_uint64),
                ("receive_speed", ctypes.c_uint64),
                ("received", ctypes.c_uint64),
                ("in_more", ctypes.c_uint64 * 8),
                ("sent", ctypes.c_uint64), ("out_more", ctypes.c_uint64 * 8)]


def network_bytes() -> tuple[int, int] | None:
    """Bytes received and sent since the start, over the real adapters."""
    if os.name != "nt":
        try:
            received = sent = 0
            with open("/proc/net/dev", encoding="ascii") as handle:
                for line in handle.readlines()[2:]:
                    name, _, numbers = line.partition(":")
                    if name.strip() != "lo":
                        received += int(numbers.split()[0])
                        sent += int(numbers.split()[8])
            return received, sent
        except (OSError, ValueError, IndexError):
            return None
    api = ctypes.WinDLL("iphlpapi")
    api.FreeMibTable.argtypes = [ctypes.c_void_p]
    api.FreeMibTable.restype = None
    table = ctypes.c_void_p()
    if api.GetIfTable2(ctypes.byref(table)) != 0 or not table.value:
        return None
    try:
        count = ctypes.c_uint32.from_address(table.value).value
        rows = (_IfRow * count).from_address(table.value + 8)
        # Up, Ethernet or Wi-Fi, and not a filter that repeats another one.
        up = [(row.flags & 1, row.received, row.sent) for row in rows
              if row.oper == 1 and row.type in (6, 71) and not row.flags & 2]
        # Virtual adapters (VPN, virtual machines) send through a real one.
        up = [row for row in up if row[0]] or up
        return sum(row[1] for row in up), sum(row[2] for row in up)
    finally:
        api.FreeMibTable(table)


def disk_usage() -> dict | None:
    """Free and total space of the system drive."""
    try:
        path = (os.environ.get("SystemDrive", "C:") + "\\"
                if os.name == "nt" else "/")
        usage = shutil.disk_usage(path)
        return {"free_gb": round(usage.free / 1024 ** 3, 1),
                "total_gb": round(usage.total / 1024 ** 3, 1)}
    except OSError:
        return None


# Windows' own energy meters, in milliwatts. No driver and no admin rights;
# laptops without them simply have none of these. The package is the whole
# processor chip, including its built-in graphics.
_CPU_POWER_PATHS = (r"\Energy Meter(RAPL_Package0_PKG)\Power",
                    r"\Energy Meter(Socket Power)\Power",
                    r"\Energy Meter(Apu Power)\Power")
_RETRY_S = 300.0


class PdhCounter:
    """Reads the first of ``paths`` this Windows has. The English names work
    on every display language. ``read`` gives None when there is nothing."""

    def __init__(self, paths, rate: bool = False) -> None:
        self._paths = paths
        self._rate = rate   # needs two readings, the first one is no error
        self._query = None
        self._counter = None
        self._retry_at = 0.0

    def _open(self) -> bool:
        if self._counter is not None:
            return True
        if os.name != "nt" or time.monotonic() < self._retry_at:
            return False
        self._retry_at = time.monotonic() + _RETRY_S
        pdh = ctypes.WinDLL("pdh")
        handle, word = ctypes.c_void_p, ctypes.c_ulong
        size = ctypes.c_size_t
        pdh.PdhOpenQueryW.argtypes = [ctypes.c_wchar_p, size,
                                      ctypes.POINTER(handle)]
        pdh.PdhAddEnglishCounterW.argtypes = [handle, ctypes.c_wchar_p, size,
                                              ctypes.POINTER(handle)]
        pdh.PdhCollectQueryData.argtypes = [handle]
        pdh.PdhCloseQuery.argtypes = [handle]
        pdh.PdhGetFormattedCounterValue.argtypes = [
            handle, word, ctypes.POINTER(word), ctypes.c_void_p]
        query = handle()
        if pdh.PdhOpenQueryW(None, 0, ctypes.byref(query)) != 0:
            return False
        for path in self._paths:
            counter = handle()
            # Adding a counter that does not exist can still succeed, so it
            # only counts when a first reading works.
            if (pdh.PdhAddEnglishCounterW(query, path, 0,
                                          ctypes.byref(counter)) == 0
                    and pdh.PdhCollectQueryData(query) == 0):
                self._pdh, self._query, self._counter = pdh, query, counter
                return True
        pdh.PdhCloseQuery(query)
        return False

    def read(self) -> float | None:
        class Value(ctypes.Structure):
            _fields_ = [("status", ctypes.c_ulong),
                        ("number", ctypes.c_double)]

        try:
            if not self._open() or self._pdh.PdhCollectQueryData(self._query):
                return None
            value = Value()
            # 0x200 = PDH_FMT_DOUBLE; status 0 and 1 are valid readings.
            if (self._pdh.PdhGetFormattedCounterValue(
                    self._counter, 0x200, None, ctypes.byref(value)) != 0
                    or value.status > 1 or (self._rate and value.number < 0)):
                return None
            return value.number
        except (OSError, AttributeError):
            return None


class _SystemSample:
    """Collects one sample; unknown values stay None."""

    def __init__(self) -> None:
        self._prev_cpu: tuple[float, float, float] | None = None
        self._cpu_meter = PdhCounter(_CPU_POWER_PATHS)
        disk = r"\PhysicalDisk(_Total)\Disk %s Bytes/sec"
        self._disk_read = PdhCounter([disk % "Read"], rate=True)
        self._disk_write = PdhCounter([disk % "Write"], rate=True)
        self._net: tuple[float, int, int] | None = None
        self._smi_more = True

    def _cpu_power_w(self) -> float | None:
        milliwatts = self._cpu_meter.read()
        # A chip that is on never uses nothing: 0 means "not measured".
        if milliwatts is None or not 0 < milliwatts < 1_000_000:
            return None
        return round(milliwatts / 1000.0, 1)

    def _traffic(self) -> dict | None:
        """Network speed since the last sample, in bytes per second."""
        try:
            now = network_bytes()
        except (OSError, AttributeError, ValueError):
            now = None
        if now is None:
            self._net = None
            return None
        last, self._net = self._net, (time.monotonic(), *now)
        if last is None:
            return None
        seconds = self._net[0] - last[0]
        down, up = now[0] - last[1], now[1] - last[2]
        # Less than before: an adapter was unplugged.
        if seconds <= 0 or down < 0 or up < 0:
            return None
        return {"down_bps": round(down / seconds), "up_bps": round(up / seconds)}

    def _disk_io(self) -> dict | None:
        read, write = self._disk_read.read(), self._disk_write.read()
        if read is None and write is None:
            return None
        return {"read_bps": round(read or 0), "write_bps": round(write or 0)}

    def sample(self) -> dict:
        ram = self._ram()
        return {
            "t": time.time(),
            "gpu": self._gpu(),
            "cpu_pct": self._cpu_pct(),
            "cpu_power_w": self._cpu_power_w(),
            "ram_used_mb": ram[0],
            "ram_total_mb": ram[1],
            "ram_available_mb": ram[2],
            "battery": self._battery(),
            "disk": disk_usage(),
            "net": self._traffic(),
            "disk_io": self._disk_io(),
        }

    def _gpu(self) -> dict | None:
        try:
            kwargs: dict = {"capture_output": True, "text": True, "timeout": 3}
            if os.name == "nt":
                kwargs["creationflags"] = _CREATE_NO_WINDOW

            def ask(fields: str):
                return subprocess.run(
                    ["nvidia-smi", "--query-gpu=" + fields,
                     "--format=csv,noheader,nounits"], **kwargs)

            out = ask(_SMI_FIELDS + (_SMI_MORE if self._smi_more else ""))
            if out.returncode != 0 and self._smi_more:
                out = ask(_SMI_FIELDS)
                self._smi_more = out.returncode != 0
            if out.returncode != 0 or not (out.stdout or "").strip():
                return None
            first = out.stdout.strip().splitlines()[0]
            parts = [p.strip() for p in first.split(",")]
            if len(parts) < 6:
                return None

            def _num(i: int) -> float | None:
                try:
                    return float(parts[i])
                except ValueError:
                    return None

            return {
                "name": parts[0] or None,
                "util_pct": _num(1),
                "vram_used_mb": _num(2),
                "vram_total_mb": _num(3),
                "temp_c": _num(4),
                "power_w": _num(5),
                "clock_mhz": _num(6) if len(parts) > 7 else None,
                "slowed_by": slowed_by(parts[7]) if len(parts) > 7 else None,
            }
        except (OSError, subprocess.SubprocessError):
            return None

    def _cpu_pct(self) -> float | None:
        if os.name != "nt":
            return None
        try:
            idle, kernel, user = ctypes.c_ulonglong(), ctypes.c_ulonglong(), ctypes.c_ulonglong()
            if not ctypes.windll.kernel32.GetSystemTimes(
                    ctypes.byref(idle), ctypes.byref(kernel), ctypes.byref(user)):
                return None
            cur = (idle.value, kernel.value, user.value)
            prev = self._prev_cpu
            self._prev_cpu = cur
            if prev is None:
                return None
            d_idle = cur[0] - prev[0]
            d_total = (cur[1] + cur[2]) - (prev[1] + prev[2])
            if d_total <= 0:
                return 0.0
            return round(max(0.0, min(100.0, 100.0 * (1.0 - d_idle / d_total))), 1)
        except OSError:
            return None
    def _ram(self) -> tuple[float | None, float | None, float | None]:
        if os.name != "nt":
            return (None, None, None)
        try:
            class MEMORYSTATUSEX(ctypes.Structure):
                _fields_ = [("dwLength", ctypes.c_ulong),
                            ("dwMemoryLoad", ctypes.c_ulong),
                            ("ullTotalPhys", ctypes.c_ulonglong),
                            ("ullAvailPhys", ctypes.c_ulonglong),
                            ("ullTotalPageFile", ctypes.c_ulonglong),
                            ("ullAvailPageFile", ctypes.c_ulonglong),
                            ("ullTotalVirtual", ctypes.c_ulonglong),
                            ("ullAvailVirtual", ctypes.c_ulonglong),
                            ("ullAvailExtendedVirtual", ctypes.c_ulonglong)]

            status = MEMORYSTATUSEX()
            status.dwLength = ctypes.sizeof(MEMORYSTATUSEX)
            if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
                return (None, None, None)
            total_mb = status.ullTotalPhys / (1024 * 1024)
            used_mb = (status.ullTotalPhys - status.ullAvailPhys) / (1024 * 1024)
            avail_mb = status.ullAvailPhys / (1024 * 1024)
            return (round(used_mb), round(total_mb), round(avail_mb))
        except OSError:
            return (None, None, None)

    def _battery(self) -> dict | None:
        if os.name != "nt":
            return None
        try:
            class SYSTEM_POWER_STATUS(ctypes.Structure):
                _fields_ = [("ACLineStatus", ctypes.c_ubyte),
                            ("BatteryFlag", ctypes.c_ubyte),
                            ("BatteryLifePercent", ctypes.c_ubyte),
                            ("SystemStatusFlag", ctypes.c_ubyte),
                            ("BatteryLifeTime", ctypes.c_ulong),
                            ("BatteryFullLifeTime", ctypes.c_ulong)]

            status = SYSTEM_POWER_STATUS()
            if not ctypes.windll.kernel32.GetSystemPowerStatus(ctypes.byref(status)):
                return None
            percent = None if status.BatteryLifePercent == 255 else int(status.BatteryLifePercent)
            # ACLineStatus: 0 = battery, 1 = AC, 255 = unknown.
            on_ac = True if status.ACLineStatus == 1 else (False if status.ACLineStatus == 0 else None)
            # BatteryFlag bit 0x08 = charging; 0x80 = no system battery (desktop).
            no_battery = bool(status.BatteryFlag & 0x80)
            if no_battery:
                return {"percent": 100 if percent is None else percent,
                        "charging": False, "on_ac": True}
            left = status.BatteryLifeTime   # seconds; -1 = not known
            return {"percent": percent, "charging": bool(status.BatteryFlag & 0x08),
                    "on_ac": on_ac,
                    "minutes_left": (left // 60 if on_ac is False
                                     and left != 0xFFFFFFFF else None)}
        except OSError:
            return None


class Sampler:
    """Background thread sampling every 2 s into a 30-minute fine ring
    buffer plus a 24-hour coarse ring (M21 phase 2)."""

    def __init__(self, on_sample=None, path: str | None = None) -> None:
        self._on_sample = on_sample
        self._path = path
        self._saved = time.monotonic()
        self._collector = _SystemSample()
        self._lock = threading.Lock()
        self._history: deque = deque(maxlen=_MAX_SAMPLES)
        self._coarse: deque = deque(maxlen=_COARSE_MAX)
        self._fine_count = 0
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._loop, name="nex-sampler", daemon=True)
        self._load()

    def _load(self) -> None:
        if not self._path:
            return
        try:
            with open(self._path, "r", encoding="utf-8") as handle:
                saved = json.load(handle)
        except (OSError, ValueError):
            return
        now = time.time()
        for sample in saved if isinstance(saved, list) else []:
            t = sample.get("t") if isinstance(sample, dict) else None
            if not isinstance(t, (int, float)) or not 0 <= now - t \
                    <= _COARSE_SECONDS:
                continue
            self._coarse.append(sample)
            if now - t <= _HISTORY_SECONDS:
                self._history.append(sample)

    def save(self) -> None:
        self._saved = time.monotonic()
        if not self._path:
            return
        with self._lock:
            samples = list(self._coarse)
        try:
            with open(self._path + ".tmp", "w", encoding="utf-8") as handle:
                json.dump(samples, handle)
            os.replace(self._path + ".tmp", self._path)
        except OSError:
            pass

    def start(self) -> None:
        self._sample_now()  # first sample immediately, without waiting 2 s
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self.save()

    def _loop(self) -> None:
        while not self._stop.wait(_SAMPLE_INTERVAL):
            self._sample_now()
            if time.monotonic() - self._saved > _SAVE_EVERY_S:
                self.save()

    def _sample_now(self) -> None:
        try:
            sample = self._collector.sample()
        except Exception:
            sample = {"t": time.time(), "gpu": None, "cpu_pct": None,
                      "cpu_power_w": None,
                      "ram_used_mb": None, "ram_total_mb": None,
                      "ram_available_mb": None, "battery": None}
        with self._lock:
            self._history.append(sample)
            # M21 phase 2: keep a coarse sample for the 24 h ring.
            self._fine_count += 1
            if self._fine_count % _COARSE_EVERY == 0:
                self._coarse.append(sample)
        if self._on_sample is not None:
            try:
                self._on_sample(sample)
            except Exception:  # noqa: BLE001 - sampling must go on
                pass

    def latest(self) -> dict | None:
        with self._lock:
            return dict(self._history[-1]) if self._history else None

    def history(self, seconds: int = 600) -> list:
        """Samples for the last ``seconds``. Up to 30 minutes these are
        the fine (2 s) samples; beyond that the coarse (30 s) samples
        answer, clamped to 24 hours (M21 phase 2: the Stats zoom)."""
        seconds = max(1, int(seconds))
        if seconds > _HISTORY_SECONDS:
            cutoff = time.time() - min(seconds, _COARSE_SECONDS)
            with self._lock:
                return [dict(s) for s in self._coarse if s["t"] >= cutoff]
        cutoff = time.time() - seconds
        with self._lock:
            items = [dict(s) for s in self._history if s["t"] >= cutoff]
        return items[-_MAX_SAMPLES:]