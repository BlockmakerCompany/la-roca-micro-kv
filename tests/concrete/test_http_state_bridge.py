#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/concrete/test_http_state_bridge.py  (T1.3.1)
# Project: La Roca Micro-KV
# Responsibility: X-Concrete-Block bounds/reserved guard + GET /state/N bridge.
# Spawns ephemeral micro_rest instances against isolated /tmp SHM paths.
# -----------------------------------------------------------------------------
import http.client
import mmap
import os
import shutil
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
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Instance:
    def __init__(self, extra_env=None):
        self.dir = tempfile.mkdtemp(prefix="roca_state_")
        self.shm_path = os.path.join(self.dir, "slab.data")
        self.port = free_tcp_port()
        self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.udp.bind(("127.0.0.1", 0))
        self.udp.settimeout(2)
        self.concrete_port = self.udp.getsockname()[1] - 1
        env = os.environ.copy()
        env.update({
            "ROCK_PORT": str(self.port),
            "ROCK_CONCRETE_ENABLED": "1",
            "CONCRETE_SHM": self.shm_path,
            "CONCRETE_PORT": str(self.concrete_port),
        })
        if extra_env:
            env.update(extra_env)
        self.proc = subprocess.Popen([BIN], cwd=self.dir, env=env,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.time() + 5
        while time.time() < deadline:
            try:
                c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=0.2)
                c.request("GET", "/live")
                if c.getresponse().status == 200:
                    c.close()
                    return
            except OSError:
                time.sleep(0.02)
        raise RuntimeError("server did not start")

    def request(self, method, path, body=None, headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        c.request(method, path, body=body, headers=headers or {})
        r = c.getresponse()
        data = r.read()
        status = r.status
        c.close()
        return status, data

    def slab(self):
        with open(self.shm_path, "rb") as f:
            return f.read(4096)

    def block(self, n):
        return self.slab()[n * 64:(n + 1) * 64]

    def dirty(self):
        return int.from_bytes(self.slab()[8:16], "little")

    def wakeups(self):
        got = []
        deadline = time.time() + 0.5
        self.udp.settimeout(0.1)
        while time.time() < deadline:
            try:
                data, _ = self.udp.recvfrom(8)
                got.append(data)
            except socket.timeout:
                break
        return got

    def stop(self):
        self.proc.kill()
        self.proc.wait()
        self.udp.close()
        shutil.rmtree(self.dir, ignore_errors=True)


print("--- T1.3.1 HTTP Materialized State Bridge ---")
inst = Instance({"KV_CONCRETE_TELEMETRY_ENABLED": "1"})
try:
    # 1. AtomicKV + SHM materialization
    st, _ = inst.request("POST", "/keys/cfg_rate", body="LIMIT=500",
                         headers={"X-Concrete-Block": "40"})
    check(st == 200, "POST with X-Concrete-Block: 40 -> 200", st)
    blk = inst.block(40)
    check(blk[:9] == b"LIMIT=500" and blk[9:] == b"\x00" * 55, "block 40 = value + zero padding")
    check(inst.dirty() & (1 << 40), "dirty bit 40 set", hex(inst.dirty()))
    check(b"!" in inst.wakeups(), "UDP wake-up datagram received")
    st, data = inst.request("GET", "/keys/cfg_rate")
    check(st == 200 and data == b"LIMIT=500", "value persisted in the KV", data)

    # 2. Reserved / malformed block guillotine
    for label, hdr, want in [
        ("Block 0 rejected", {"X-Concrete-Block": "0"}, 400),
        ("Reserved telemetry block 1 rejected", {"X-Concrete-Block": "1"}, 400),
        ("Trailing garbage rejected", {"X-Concrete-Block": "5abc"}, 400),
        ("Negative block rejected", {"X-Concrete-Block": "-5"}, 400),
        (">63 rejected", {"X-Concrete-Block": "64"}, 400),
    ]:
        st, _ = inst.request("POST", "/keys/guarded", body="x", headers=hdr)
        check(st == want, label, st)
    st, _ = inst.request("GET", "/keys/guarded")
    check(st == 404, "invalid header performed no WAL/B+Tree write", st)

    # 3. >64B payload clamping
    inst.request("POST", "/keys/big", body="B" * 100, headers={"X-Concrete-Block": "41"})
    check(inst.block(41) == b"B" * 64, "100-byte payload clamped to 64")

    # 4. GET /state/N diagnostic inspection
    st, data = inst.request("GET", "/state/40")
    check(st == 200 and len(data) == 64 and data == inst.block(40),
          "GET /state/40 returns the raw 64-byte block", (st, len(data)))
    st, _ = inst.request("GET", "/state/0")
    check(st == 400, "GET /state/0 -> 400", st)
    st, _ = inst.request("GET", "/state/64")
    check(st == 400, "GET /state/64 -> 400", st)
finally:
    inst.stop()

# 5. Grid reservation guard
inst = Instance({"ROCK_CONCRETE_GRID": "1", "ROCK_NODE_ID": "0"})
try:
    st, _ = inst.request("POST", "/keys/foo", body="x", headers={"X-Concrete-Block": "48"})
    check(st == 400, "Grid block 48 rejected", st)
    st, data = inst.request("GET", "/state/48")
    check(st == 200 and len(data) == 64, "GET /state/48 diagnostic read allowed", st)
finally:
    inst.stop()

# 6. Disabled bridge -> 503 and header ignored
inst = Instance({"ROCK_CONCRETE_ENABLED": "0"})
try:
    st, data = inst.request("GET", "/state/40")
    check(st == 503, "GET /state/N -> 503 when disabled", st)
    st, _ = inst.request("POST", "/keys/plain", body="v", headers={"X-Concrete-Block": "40"})
    check(st == 200, "X-Concrete-Block ignored when disabled", st)
    st, data = inst.request("GET", "/keys/plain")
    check(st == 200 and data == b"v", "plain write unaffected", data)
finally:
    inst.stop()

print(f"T1.3.1: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
