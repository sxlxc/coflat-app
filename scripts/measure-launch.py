#!/usr/bin/env python3
"""Measure fresh native test-app launches; run test:integration to build it first."""
import json
import ctypes
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
binary = root / "build/CoflatTests.app/Contents/MacOS/Coflat"
if not binary.is_file():
    raise SystemExit("Run bun run test:integration first.")

def processes():
    result = subprocess.check_output(["ps", "-axo", "pid=,rss=,comm="], text=True)
    rows = {}
    for line in result.splitlines():
        fields = line.strip().split(None, 2)
        if len(fields) == 3:
            rows[int(fields[0])] = (int(fields[1]), fields[2])
    return rows

samples = []
class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in [
        "user_time", "system_time", "idle_wakeups", "interrupt_wakeups", "pageins", "wired_size",
        "resident_size", "physical_footprint", "start_time", "exit_time"]]

libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
libproc.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
libproc.proc_pid_rusage.restype = ctypes.c_int

def footprint(pid):
    usage = Usage()
    if libproc.proc_pid_rusage(pid, 0, ctypes.byref(usage)) != 0:
        return None
    return usage.physical_footprint / 1024 / 1024

with tempfile.TemporaryDirectory(prefix="coflat-launch-") as recovery:
    for _ in range(10):
        before = processes()
        env = {**os.environ, "COFLAT_LAUNCH_ONLY": "1", "COFLAT_LAUNCH_HOLD_SECONDS": "6", "COFLAT_TEST_RECOVERY_DIR": recovery}
        start = time.monotonic()
        process = subprocess.Popen([str(binary), "--integration-test"], env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        try:
            for line in process.stdout:
                if line.strip() == "LAUNCH_READY":
                    ready_ms = (time.monotonic() - start) * 1000
                    after = processes()
                    native = after.get(process.pid, (0, ""))[0]
                    helpers = sum(rss for pid, (rss, command) in after.items()
                                  if pid not in before and "/WebKit.framework/" in command)
                    footprints = [footprint(pid) for pid, (_, command) in after.items()
                                  if pid == process.pid or (pid not in before and "/WebKit.framework/" in command)]
                    samples.append({"ready_ms": round(ready_ms, 1), "native_rss_mib": round(native / 1024, 1),
                                    "new_webkit_helpers_rss_mib": round(helpers / 1024, 1),
                                    "combined_physical_footprint_mib": round(sum(footprints), 1) if all(value is not None for value in footprints) else None})
                    time.sleep(5)
                    settled = processes()
                    idle = [footprint(pid) for pid, (_, command) in settled.items()
                            if pid == process.pid or (pid not in before and "/WebKit.framework/" in command)]
                    samples[-1]["physical_footprint_after_5s_mib"] = round(sum(idle), 1) if all(value is not None for value in idle) else None
                    break
            process.wait(timeout=30)
            if process.returncode != 0:
                raise RuntimeError(f"Launch failed: {process.returncode}")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()

if len(samples) != 10:
    raise SystemExit("Missing launch-ready events")
times = sorted(sample["ready_ms"] for sample in samples)
report = {"fixture": "approximately 100 KB; fresh debug native process; production JS",
          "launch_median_ms": statistics.median(times), "launch_p95_ms": times[-1], "samples": samples,
          "memory_note": "RSS includes shared pages. Physical footprint uses proc_pid_rusage. Helper attribution uses newly started WebKit processes during each isolated launch."}
output = root / "build/test-results/launch.json"
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps(report, indent=2) + "\n")
print(json.dumps(report, indent=2))
