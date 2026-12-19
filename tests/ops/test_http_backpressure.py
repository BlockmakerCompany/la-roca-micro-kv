#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/ops/test_http_backpressure.py  (T4.3.3)
# Project: La Roca Micro-KV
# Responsibility: Deterministic 503 shedding when the writer ring is saturated:
#                 Retry-After + JSON body, KVM2 errors_5xx_total accuracy, and
#                 immediate recovery once the ring drains.
#                 Saturation is induced with strace write-delay injection.
# -----------------------------------------------------------------------------
import http.client
import mmap
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
BIN = os.path.join(ROOT, "bin", "micro_rest")
failures = 0


def check(cond, label, detail=""):
    global failures
    if cond:
        print(f"  [PASS] {label}")
    else:
        failures += 1
        print(f"  [FAIL] {label} {detail}")


def free_tcp_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


work = tempfile.mkdtemp(prefix="roca_bp_")
port = free_tcp_port()
shm = os.path.join(work, "slab.data")
env = os.environ.copy()
env.update({"ROCK_PORT": str(port), "ROCK_CONCRETE_ENABLED": "1",
            "CONCRETE_SHM": shm, "CONCRETE_PORT": str(port + 1000),
            "KV_CONCRETE_TELEMETRY_ENABLED": "1", "KV_CONCRETE_TELEMETRY_MS": "50"})
# Delay every write() by 5ms: the single writer cannot drain the 64-slot ring
# under a concurrent burst, exactly like slow/throttled I/O in production.
proc = subprocess.Popen(
    ["strace", "-f", "-e", "trace=write", "-e", "inject=write:delay_enter=5000",
     "-o", "/dev/null", BIN],
    cwd=work, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    deadline = time.time() + 8
    while time.time() < deadline:
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=0.5)
            c.request("GET", "/live")
            if c.getresponse().status == 200:
                c.close(); break
        except OSError:
            time.sleep(0.05)

    results = []
    lock = threading.Lock()

    def worker(i):
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
            c.request("POST", f"/keys/bp{i}", body="x" * 100)
            r = c.getresponse()
            body = r.read()
            st = r.status
            retry = dict(r.getheaders()).get("Retry-After")
            cl = dict(r.getheaders()).get("Content-Length")
            c.close()
            with lock:
                results.append((st, retry, cl, body))
        except OSError as e:
            with lock:
                results.append(("ERR", str(e), None, b""))

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(150)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    ok = [r for r in results if r[0] == 200]
    shed = [r for r in results if r[0] == 503]
    errs = [r for r in results if r[0] == "ERR"]

    print("--- Deterministic 503 shedding under saturation ---")
    check(len(errs) == 0, "no hung or failed requests", errs[:3])
    check(len(ok) + len(shed) == 150, "every request answered", len(results))
    check(len(shed) > 0, "ring saturation produced 503s", len(shed))
    check(all(r[1] == "1" for r in shed), "Retry-After: 1 on every 503")
    check(all(r[2] == "33" and r[3] == b'{"error":"RING_BUFFER_SATURATED"}' for r in shed),
          "503 JSON body and Content-Length")

    # Wait for the ring to drain, then verify service recovery.
    recovered = False
    deadline = time.time() + 10
    while time.time() < deadline:
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            c.request("GET", "/live")
            if c.getresponse().status == 200:
                c.close(); recovered = True; break
        except OSError:
            pass
        time.sleep(0.1)
    check(recovered, "service recovers once the ring drains")

    # KVM2 errors_5xx_total must equal the number of shed responses.
    time.sleep(0.25)
    with open(shm, "rb") as f:
        slab = f.read(4096)
    e5 = struct.unpack_from("<I", slab, 64 + 36)[0]
    check(e5 == len(shed), "KVM2 errors_5xx_total matches 503 count", (e5, len(shed)))
finally:
    # strace is the parent: kill the traced server first, then the tracer.
    subprocess.run(["pkill", "-P", str(proc.pid)], stderr=subprocess.DEVNULL)
    proc.kill()
    proc.wait()
    subprocess.run(["pkill", "-f", f"delay_enter=5000"], stderr=subprocess.DEVNULL)
    shutil.rmtree(work, ignore_errors=True)

print(f"T4.3.3: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
