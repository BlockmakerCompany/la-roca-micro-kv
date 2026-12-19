#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/ops/test_health_probes.py  (T4.2.1)
# Project: La Roca Micro-KV
# Responsibility: /v1/health/{live,ready} steady state and drain-window
#                 transitions (live stays 200, ready flips to 503), exact
#                 Content-Length and keep-alive compatibility.
# -----------------------------------------------------------------------------
import http.client
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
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


def probe(port, path):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
    c.request("GET", path)
    r = c.getresponse()
    data = r.read()
    st = r.status
    hdrs = dict(r.getheaders())
    c.close()
    return st, data, hdrs


work = tempfile.mkdtemp(prefix="roca_probe_")
port = free_tcp_port()
env = os.environ.copy()
env.update({"ROCK_PORT": str(port), "ROCK_DRAIN_GRACE_MS": "1000"})
proc = subprocess.Popen([BIN], cwd=work, env=env,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    deadline = time.time() + 5
    while time.time() < deadline:
        try:
            if probe(port, "/live")[0] == 200:
                break
        except OSError:
            time.sleep(0.02)

    print("--- Kubernetes probe state transitions ---")
    st, data, hdrs = probe(port, "/v1/health/live")
    check(st == 200 and data == b'{"status":"live"}', "steady-state live = 200",
          (st, data))
    check(hdrs.get("Content-Length") == "17", "live Content-Length exact",
          hdrs.get("Content-Length"))
    st, data, hdrs = probe(port, "/v1/health/ready")
    check(st == 200 and data == b'{"status":"ready"}', "steady-state ready = 200",
          (st, data))
    check(hdrs.get("Content-Length") == "18", "ready Content-Length exact",
          hdrs.get("Content-Length"))
    st, data, _ = probe(port, "/ready")
    check(st == 200, "legacy /ready routed", st)

    proc.send_signal(signal.SIGTERM)
    seen = None
    deadline = time.time() + 0.9
    while time.time() < deadline:
        try:
            lv = probe(port, "/v1/health/live")[0]
            rd = probe(port, "/v1/health/ready")[0]
        except OSError:
            break
        if rd == 503:
            seen = (lv, rd)
            break
        time.sleep(0.02)
    check(seen == (200, 503), "drain window: live=200 while ready=503", seen)

    rc = proc.wait(timeout=5)
    check(rc == 0, "clean exit 0 after drain", rc)
finally:
    if proc.poll() is None:
        proc.kill(); proc.wait()
    shutil.rmtree(work, ignore_errors=True)

print(f"T4.2.1: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
