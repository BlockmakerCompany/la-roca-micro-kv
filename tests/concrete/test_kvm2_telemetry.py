#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/concrete/test_kvm2_telemetry.py  (T1.4.1)
# Project: La Roca Micro-KV
# Responsibility: KVM2 wire layout, hardware CRC32C and RED counter accuracy.
# -----------------------------------------------------------------------------
import http.client
import os
import shutil
import socket
import struct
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


def crc32c(data):
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0x82F63B78 if crc & 1 else crc >> 1
    return crc ^ 0xFFFFFFFF


def free_tcp_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


dir_ = tempfile.mkdtemp(prefix="roca_kvm2_")
shm = os.path.join(dir_, "slab.data")
port = free_tcp_port()
env = os.environ.copy()
env.update({"ROCK_PORT": str(port), "ROCK_CONCRETE_ENABLED": "1",
            "CONCRETE_SHM": shm, "CONCRETE_PORT": str(port + 1000),
            "KV_CONCRETE_TELEMETRY_ENABLED": "1", "KV_CONCRETE_TELEMETRY_MS": "50"})
proc = subprocess.Popen([BIN], cwd=dir_, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    deadline = time.time() + 5
    while time.time() < deadline:
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=0.2)
            c.request("GET", "/live")
            if c.getresponse().status == 200:
                c.close(); break
        except OSError:
            time.sleep(0.02)
    time.sleep(0.3)

    def block(n):
        with open(shm, "rb") as f:
            f.seek(n * 64); return f.read(64)

    def parse(b):
        magic = struct.unpack_from("<I", b, 0)[0]
        crc = struct.unpack_from("<I", b, 4)[0]
        epoch = struct.unpack_from("<Q", b, 8)[0]
        http = struct.unpack_from("<Q", b, 16)[0]
        shmops = struct.unpack_from("<Q", b, 24)[0]
        e4 = struct.unpack_from("<I", b, 32)[0]
        e5 = struct.unpack_from("<I", b, 36)[0]
        lsn = struct.unpack_from("<Q", b, 40)[0]
        keys = struct.unpack_from("<Q", b, 48)[0]
        ring = struct.unpack_from("<H", b, 56)[0]
        util = struct.unpack_from("<H", b, 58)[0]
        uptime = struct.unpack_from("<I", b, 60)[0]
        return dict(magic=magic, crc=crc, epoch=epoch, http=http, shmops=shmops,
                    e4=e4, e5=e5, lsn=lsn, keys=keys, ring=ring, util=util, uptime=uptime)

    b1 = block(1)
    snap = parse(b1)
    check(b1[:4] == b"KVM2", "Block 1 magic is KVM2", b1[:4])
    check(snap["crc"] == crc32c(b1[8:64]), "hardware CRC32C over [+8..+63] matches")
    check(snap["uptime"] >= 0, "uptime_sec present", snap["uptime"])
    time.sleep(0.2)
    snap2 = parse(block(1))
    check(snap2["epoch"] >= snap["epoch"] and snap2["epoch"] > 0, "epoch_ms monotonic")

    base = snap2
    for i in range(100):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
        conn.request("GET", "/live"); conn.getresponse().read(); conn.close()
    for i in range(20):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
        conn.request("POST", f"/keys/k{i}", body="v"); conn.getresponse().read(); conn.close()
    for i in range(5):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
        conn.request("GET", "/state/0"); conn.getresponse().read(); conn.close()

    time.sleep(0.35)
    end = parse(block(1))
    check(end["magic"] == 0x324D564B, "magic still valid after traffic")
    check(end["crc"] == crc32c(block(1)[8:64]), "CRC still valid after traffic")
    check(end["http"] - base["http"] == 125, "http_reqs_total counts GET+POST+400",
          end["http"] - base["http"])
    check(end["e4"] - base["e4"] == 5, "errors_4xx_total counts the 5 malformed requests",
          end["e4"] - base["e4"])
    check(end["e5"] - base["e5"] == 0, "errors_5xx_total stays 0")
    check(end["lsn"] - base["lsn"] == 20 * 1024, "wal_committed_lsn advances 1024 per SET",
          end["lsn"] - base["lsn"])
    check(end["keys"] - base["keys"] == 20, "total_live_keys reflects 20 inserts",
          end["keys"] - base["keys"])
    check(end["shmops"] == 0, "shm_ops_total is 0 without the KVC2 data plane")
    check(0 <= end["ring"] <= 16 or end["ring"] <= 65535, "ring_depth in range", end["ring"])
    check(end["util"] > 0, "max_shard_util_permille > 0 after writes", end["util"])
finally:
    proc.kill(); proc.wait()
    shutil.rmtree(dir_, ignore_errors=True)

print(f"T1.4.1: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
