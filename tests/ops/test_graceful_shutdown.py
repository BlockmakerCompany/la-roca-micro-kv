#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/ops/test_graceful_shutdown.py  (T4.1.1)
# Project: La Roca Micro-KV
# Responsibility: SIGTERM under write load: exit 0 within 2s, every HTTP 200 OK
#                 mutation survives a restart (WAL + shard flush).
# -----------------------------------------------------------------------------
import http.client
import os
import shutil
import signal
import socket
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


def start(directory, port, extra=None):
    env = os.environ.copy()
    env.update({"ROCK_PORT": str(port), "ROCK_DRAIN_GRACE_MS": "300"})
    if extra:
        env.update(extra)
    proc = subprocess.Popen([BIN], cwd=directory, env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    deadline = time.time() + 5
    while time.time() < deadline:
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=0.2)
            c.request("GET", "/live")
            if c.getresponse().status == 200:
                c.close(); return proc
        except OSError:
            time.sleep(0.02)
    raise RuntimeError("server did not start")


def get(port, key):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    c.request("GET", f"/keys/{key}")
    r = c.getresponse(); data = r.read(); st = r.status; c.close()
    return st, data


work = tempfile.mkdtemp(prefix="roca_shut_")
port = free_tcp_port()
acked = {}
ack_lock = threading.Lock()
stop = threading.Event()


def hammer(worker):
    i = 0
    while not stop.is_set():
        key = f"w{worker}_{i}"
        val = f"value-{worker}-{i}"
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            c.request("POST", f"/keys/{key}", body=val)
            r = c.getresponse(); r.read(); st = r.status; c.close()
            if st == 200:
                with ack_lock:
                    acked[key] = val
        except OSError:
            return
        i += 1


proc = start(work, port)
threads = [threading.Thread(target=hammer, args=(w,)) for w in range(8)]
for t in threads:
    t.start()
time.sleep(0.6)
t0 = time.time()
proc.send_signal(signal.SIGTERM)
rc = proc.wait(timeout=5)
elapsed = time.time() - t0
stop.set()
for t in threads:
    t.join(timeout=2)

print("--- SIGTERM under write load ---")
check(rc == 0, "process exits with code 0", rc)
check(elapsed < 2.0, "exit within 2 seconds", f"{elapsed:.3f}s")
with ack_lock:
    count = len(acked)
check(count > 0, "write burst acknowledged mutations", count)

proc = start(work, port)
missing = 0
for key, val in acked.items():
    st, data = get(port, key)
    if st != 200 or data != val.encode():
        missing += 1
check(missing == 0, f"100% of {count} acknowledged keys exist after restart", missing)
proc.kill(); proc.wait()
shutil.rmtree(work, ignore_errors=True)

print(f"T4.1.1: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
