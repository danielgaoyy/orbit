"""Compare two local release binaries with fresh daemon state on Linux."""

import csv
import http.client
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


def measure(binary):
    with tempfile.TemporaryDirectory(prefix="od-", dir="/tmp") as home:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            host, port = sock.getsockname()
        env = {
            "PATH": "/usr/bin:/bin",
            "HOME": home,
            "ORBIT_HOME": str(Path(home) / ".orbit"),
            "ORBIT_DISABLE_SHELL_SNAPSHOT": "1",
            "TMPDIR": "/tmp",
        }
        start = time.monotonic_ns()
        with subprocess.Popen(
            [binary, "daemon", "--listen", f"{host}:{port}"],
            cwd=home, env=env, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ) as child:
            try:
                while child.poll() is None and time.monotonic_ns() - start < 10**10:
                    conn = http.client.HTTPConnection(host, port, timeout=1)
                    try:
                        conn.request("GET", "/healthz")
                        if conn.getresponse().status == 200:
                            break
                    except ConnectionRefusedError:
                        time.sleep(0.001)
                    finally:
                        conn.close()
                else:
                    raise RuntimeError(f"Daemon failed to start, exit={child.poll()}")
                ready_us = (time.monotonic_ns() - start) // 1000
                time.sleep(0.25)
                proc = Path("/proc") / str(child.pid)
                memory = {}
                for line in (proc / "smaps_rollup").read_text().splitlines():
                    key, _, value = line.partition(":")
                    if key in ("Rss", "Pss"):
                        memory[key] = int(value.split()[0])
                high_water = next(
                    int(line.split()[1]) for line in (proc / "status").read_text().splitlines()
                    if line.startswith("VmHWM:")
                )
            finally:
                child.terminate()
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.kill()
                    raise
            if child.returncode != 0:
                raise RuntimeError(f"Unexpected daemon exit {child.returncode}")
        return ready_us, memory["Rss"], memory["Pss"], high_water


if __name__ == "__main__":
    _, original, milestone = sys.argv
    builds = [("d5fd60e9", Path(original).resolve()), ("92e9d30b", Path(milestone).resolve())]
    for (revision, binary), version in zip(builds, ["0.15.25", "0.15.26"]):
        if subprocess.check_output([binary, "--version"], text=True).strip() != f"orbit {version}":
            raise ValueError(f"Expected orbit {version} for {revision}")
    output = csv.writer(sys.stdout, lineterminator="\n")
    output.writerow(["trial", "revision", "ready_us", "rss_kib", "pss_kib", "hwm_kib"])
    for trial in range(101):
        for revision, binary in builds if trial % 2 else reversed(builds):
            sample = measure(binary)
            if trial:
                output.writerow([trial, revision, *sample])
                sys.stdout.flush()
