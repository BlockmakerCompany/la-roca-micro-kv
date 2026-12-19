#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/grid/test_owner_selection.py  (T3.3.2)
# Project: La Roca Micro-KV
# Responsibility: Inject synthetic KVGR peer slots (PRESSURE / DRAINING) and
#                 verify deterministic 307 owner switching on a live node.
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


def kvgr_slot(node_id, state, port, mask, util, hb):
    b = bytearray(64)
    b[4] = node_id
    b[5] = state
    struct.pack_into(">H", b, 6, port)
    struct.pack_into("<I", b, 8, 0x7F000001)      # 127.0.0.1 as BE numeric
    struct.pack_into("<I", b, 12, mask)
    struct.pack_into("<Q", b, 16, hb)
    struct.pack_into("<Q", b, 24, 0)
    struct.pack_into("<Q", b, 32, 0)
    struct.pack_into("<H", b, 40, util)
    struct.pack_into("<H", b, 42, 16)
    b[0:4] = b"KVGR"
    return bytes(b)


class Slots:
    """Keeps synthetic peer slots alive with a monotonically advancing heartbeat."""
    def __init__(self, slab, entries):
        self.slab = slab
        self.entries = entries      # node_id -> dict(state, port, mask, util)
        self.hb = 1
        self.lock = threading.Lock()
        self.stop = False
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def set(self, node_id, **kw):
        with self.lock:
            self.entries[node_id].update(kw)

    def run(self):
        while not self.stop:
            with self.lock:
                self.hb += 20
                for nid, e in self.entries.items():
                    if e.get("active", True):
                        slot = kvgr_slot(nid, e["state"], e["port"], e["mask"],
                                         e["util"], self.hb)
                        self.slab[(48 + nid) * 64:(49 + nid) * 64] = slot
            time.sleep(0.02)

    def shutdown(self):
        self.stop = True
        self.thread.join()


base = tempfile.mkdtemp(prefix="roca_sel_")
shm = os.path.join(base, "slab.data")
port = free_tcp_port()
env = os.environ.copy()
env.update({
    "ROCK_PORT": str(port), "ROCK_CONCRETE_ENABLED": "1",
    "CONCRETE_SHM": shm, "CONCRETE_PORT": "19090",
    "ROCK_CONCRETE_GRID": "1", "ROCK_NODE_ID": "0", "ROCK_SHARD_MASK": "a-i",
    "ROCK_REDIRECT_IP": "127.0.0.1", "ROCK_GRID_STALE_MS": "500",
    "ROCK_CONCRETE_GRID_MS": "20",
    "KV_CONCRETE_TELEMETRY_ENABLED": "0", "KV_CONCRETE_DATA_ENABLED": "0",
})
proc = subprocess.Popen([BIN], cwd=base, env=env,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
slots = None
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
    with open(shm, "r+b") as f:
        slab = mmap.mmap(f.fileno(), 4096)

    MASK_SZ = 0x07FC0000   # s-z,misc
    slots = Slots(slab, {
        1: {"active": True, "state": 1, "port": 19801, "mask": MASK_SZ, "util": 200},
        2: {"active": True, "state": 1, "port": 19802, "mask": MASK_SZ, "util": 300},
    })
    time.sleep(0.4)

    def redirect_target():
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
        c.request("GET", "/keys/zebra")
        r = c.getresponse(); r.read()
        loc = dict(r.getheaders()).get("Location", "")
        owner = dict(r.getheaders()).get("X-Owner-Node", "")
        c.close()
        return r.status, loc, owner

    print("--- Owner selection: pressure / draining ---")
    st, loc, owner = redirect_target()
    check(st == 307 and owner == "1", "healthy low-util owner wins", (st, owner))
    check(loc.startswith("http://127.0.0.1:19801/keys/zebra"), "Location uses cached peer ip:port", loc)

    slots.set(2, state=1 | 4)            # PRESSURE on peer 2
    time.sleep(0.1)
    st, loc, owner = redirect_target()
    check(owner == "1", "PRESSURE peer avoided", owner)

    slots.set(1, state=2)                # peer 1 DRAINING
    slots.set(2, state=1)                # peer 2 healthy again
    time.sleep(0.1)
    st, loc, owner = redirect_target()
    check(owner == "2", "traffic shifts away from DRAINING peer", owner)
    check(loc.startswith("http://127.0.0.1:19802/"), "Location follows the new owner", loc)

    slots.set(1, state=1 | 2 | 4)
    slots.set(2, state=1)
    slots.set(2, active=False)           # peer 2 stops publishing
    time.sleep(0.8)                     # > ROCK_GRID_STALE_MS
    st, loc, owner = redirect_target()
    check(st == 503, "stale peer evicted -> orphan shard 503", st)

    slots.set(2, active=True, state=1)   # re-admission
    time.sleep(0.2)
    st, loc, owner = redirect_target()
    check(st == 307 and owner == "2", "peer re-admitted on next heartbeat", (st, owner))
finally:
    if slots:
        slots.shutdown()
    proc.kill(); proc.wait()
    shutil.rmtree(base, ignore_errors=True)

print(f"Owner selection: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
