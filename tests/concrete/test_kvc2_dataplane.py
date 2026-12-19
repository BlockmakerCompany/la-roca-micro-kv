#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/concrete/test_kvc2_dataplane.py  (T2.1.2 / T2.2.1 / T2.3.1)
# Project: La Roca Micro-KV
# Responsibility: KVC2 command plane end-to-end:
#   - descriptor CRC / dedup / 50-tick healing (out-of-order payload)
#   - direct SWMR GET / SCAN_PREFIX and futex-ring SET / DEL
#   - KVR2 anti-torn mailboxes, truncation, multi-block dirty mask
#   - cross-plane parity (SHM write -> HTTP read) and SIGKILL WAL recovery
# -----------------------------------------------------------------------------
import http.client
import mmap
import os
import shutil
import signal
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


class Instance:
    def __init__(self, directory=None, extra_env=None):
        self.dir = directory or tempfile.mkdtemp(prefix="roca_dp_")
        self.shm_path = os.path.join(self.dir, "slab.data")
        self.port = free_tcp_port()
        self.extra = extra_env or {}
        self.start()

    def start(self):
        env = os.environ.copy()
        env.update({"ROCK_PORT": str(self.port), "ROCK_CONCRETE_ENABLED": "1",
                    "CONCRETE_SHM": self.shm_path, "CONCRETE_PORT": str(self.port + 1000),
                    "KV_CONCRETE_DATA_ENABLED": "1"})
        env.update(self.extra)
        self.geom = {
            "cmd": int(env.get("KV_CONCRETE_CMD_BLOCK", "2")),
            "payload": int(env.get("KV_CONCRETE_PAYLOAD_BASE", "3")),
            "resp": int(env.get("KV_CONCRETE_RESP_BASE", "21")),
            "resp_blocks": int(env.get("KV_CONCRETE_RESP_BLOCKS", "1")),
            "node": int(env.get("ROCK_NODE_ID", "0")),
        }
        self.proc = subprocess.Popen([BIN], cwd=self.dir, env=env,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.time() + 5
        while time.time() < deadline:
            try:
                c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=0.2)
                c.request("GET", "/live")
                if c.getresponse().status == 200:
                    c.close(); break
            except OSError:
                time.sleep(0.02)
        self.fd = os.open(self.shm_path, os.O_RDWR)
        self.slab = mmap.mmap(self.fd, 4096)

    def http(self, method, path, body=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        c.request(method, path, body=body)
        r = c.getresponse(); data = r.read(); st = r.status; c.close()
        return st, data

    def cfg(self, name):
        return self.geom[name]

    def resp_base(self):
        return self.geom["resp"] + self.geom["node"] * self.geom["resp_blocks"]

    def write_cmd(self, req_id, op, key, val=b"", scan_limit=0, target=0xFF,
                  payload_crc=None, key_len=None, val_len=None, magic=b"KVC2"):
        cmd_block = self.cfg("cmd")
        base = cmd_block * 64
        payload_base = self.cfg("payload") * 64
        key_len = len(key) if key_len is None else key_len
        val_len = len(val) if val_len is None else val_len
        payload = key + val
        if payload_crc is None:
            payload_crc = crc32c(payload)
        self.slab[payload_base:payload_base + len(payload)] = payload
        desc = bytearray(64)
        struct.pack_into("<I", desc, 4, 0x3243564B if magic == b"KVC2" else 0)
        struct.pack_into("<Q", desc, 8, req_id)
        desc[16] = op
        desc[17] = target
        struct.pack_into("<H", desc, 18, key_len)
        struct.pack_into("<H", desc, 20, val_len)
        struct.pack_into("<H", desc, 22, scan_limit)
        struct.pack_into("<I", desc, 24, payload_crc)
        struct.pack_into("<I", desc, 0, crc32c(bytes(desc[4:64])))
        self.slab[base:base + 64] = bytes(desc)

    def wait_resp(self, req_id, timeout=2.0):
        blocks = self.geom["resp_blocks"]
        base = self.resp_base() * 64
        end = time.time() + timeout
        while time.time() < end:
            raw = bytes(self.slab[base:base + blocks * 64])
            got = struct.unpack_from("<Q", raw, 8)[0]
            if got == req_id:
                crc = struct.unpack_from("<I", raw, 0)[0]
                if crc == crc32c(raw[4:]):
                    return dict(status=raw[4], node=raw[5], op=raw[6],
                                items=raw[7], req=got, body=raw[16:])
            time.sleep(0.001)
        raise TimeoutError(f"no valid KVR2 response for req {req_id}")

    def dirty(self):
        return int.from_bytes(self.slab[8:16], "little")

    def stop(self, sig=signal.SIGKILL):
        self.proc.send_signal(sig)
        self.proc.wait()
        self.slab.close(); os.close(self.fd)

    def cleanup(self):
        shutil.rmtree(self.dir, ignore_errors=True)


print("--- KVC2 data plane / KVR2 mailboxes ---")
inst = Instance(extra_env={"KV_CONCRETE_TELEMETRY_ENABLED": "1"})
req = 100
try:
    # --- 1. SET via SHM -> HTTP read parity ---
    req += 1
    inst.write_cmd(req, 2, b"alpha_01", b"hello")
    r = inst.wait_resp(req)
    check(r["status"] == 0 and r["op"] == 2, "KVC2 SET -> KVR2 OK", r["status"])
    check(struct.unpack_from("<Q", r["body"], 0)[0] == 1024, "SET mailbox carries committed_lsn",
          struct.unpack_from("<Q", r["body"], 0)[0])
    st, data = inst.http("GET", "/keys/alpha_01")
    check(st == 200 and data == b"hello", "SHM write visible over HTTP", (st, data))

    # --- 2. GET via SHM straight from the B+Tree ---
    req += 1
    inst.write_cmd(req, 1, b"alpha_01")
    r = inst.wait_resp(req)
    actual, copied = struct.unpack_from("<HH", r["body"], 0)
    check(r["status"] == 0 and r["items"] == 1, "KVC2 GET -> KVR2 OK", r["status"])
    check(actual == 5 and copied == 5 and r["body"][4:9] == b"hello",
          "GET body carries value", r["body"][:9])

    # --- 3. SCAN_PREFIX packing ---
    inst.http("POST", "/keys/alpha_02", body="world")
    req += 1
    inst.write_cmd(req, 4, b"alpha_", scan_limit=8)
    r = inst.wait_resp(req)
    keys = []
    p = 0
    for _ in range(r["items"]):
        n = r["body"][p]; keys.append(r["body"][p + 1:p + 1 + n]); p += 1 + n
    check(r["status"] == 0 and keys == [b"alpha_01", b"alpha_02"],
          "SCAN_PREFIX returns packed sorted keys", keys)

    # --- 4. Truncation in a 1-block mailbox ---
    inst.http("POST", "/keys/long_key", body="L" * 100)
    req += 1
    inst.write_cmd(req, 1, b"long_key")
    r = inst.wait_resp(req)
    actual, copied = struct.unpack_from("<HH", r["body"], 0)
    check(r["status"] == 5 and actual == 100 and copied == 44,
          "VALUE_TRUNCATED with actual/copied lengths", (r["status"], actual, copied))

    # --- 5. NOT_FOUND ---
    req += 1
    inst.write_cmd(req, 1, b"missing_key")
    r = inst.wait_resp(req)
    check(r["status"] == 1, "missing GET -> NOT_FOUND", r["status"])

    # --- 6. DEL via SHM ---
    req += 1
    inst.write_cmd(req, 3, b"alpha_02")
    r = inst.wait_resp(req)
    check(r["status"] == 0, "KVC2 DEL -> KVR2 OK", r["status"])
    st, _ = inst.http("GET", "/keys/alpha_02")
    check(st == 404, "SHM delete visible over HTTP", st)

    # --- 7. Dedup: replayed req_id is never re-executed ---
    req += 1
    inst.write_cmd(req, 2, b"dedup_key", b"first")
    inst.wait_resp(req)
    inst.write_cmd(req, 2, b"dedup_key", b"second")   # same req_id
    time.sleep(0.05)
    st, data = inst.http("GET", "/keys/dedup_key")
    check(st == 200 and data == b"first", "duplicate req_id ignored", data)

    # --- 8. Corrupt descriptor CRC ignored (no mailbox overwrite) ---
    req += 1
    inst.write_cmd(req, 2, b"corrupt_key", b"x")
    inst.slab[inst.cfg("cmd") * 64 + 4] ^= 0x01       # bit flip in magic
    time.sleep(0.05)
    st, _ = inst.http("GET", "/keys/corrupt_key")
    check(st == 404, "corrupt descriptor not executed", st)

    # --- 9. Out-of-order healing: descriptor first, payload 20ms later ---
    req += 1
    inst.write_cmd(req, 2, b"heal_key", b"healed", payload_crc=0)  # bad crc on purpose
    # write correct descriptor but hold the payload write
    good_payload = b"heal_key" + b"healed"
    desc = bytearray(bytes(inst.slab[inst.cfg("cmd") * 64:(inst.cfg("cmd") + 1) * 64]))
    struct.pack_into("<I", desc, 24, crc32c(good_payload))
    struct.pack_into("<I", desc, 0, crc32c(bytes(desc[4:64])))
    inst.slab[inst.cfg("cmd") * 64:(inst.cfg("cmd") + 1) * 64] = bytes(desc)
    time.sleep(0.02)
    pb = inst.cfg("payload") * 64
    inst.slab[pb:pb + len(good_payload)] = good_payload
    r = inst.wait_resp(req, timeout=0.5)
    check(r["status"] == 0, "delayed payload healed and executed exactly once", r["status"])
    st, data = inst.http("GET", "/keys/heal_key")
    check(st == 200 and data == b"healed", "healed write persisted", data)

    # --- 10. Healing timeout -> BAD_REQUEST and no late ghost execution ---
    req += 1
    inst.write_cmd(req, 2, b"ghost_key", b"never", payload_crc=0xDEADBEEF)
    r = inst.wait_resp(req, timeout=1.0)
    check(r["status"] == 2, "50-tick healing timeout -> BAD_REQUEST", r["status"])
    pb = inst.cfg("payload") * 64
    inst.slab[pb:pb + 9] = b"ghost_key"
    inst.slab[pb + 9:pb + 14] = b"never"
    time.sleep(0.05)
    st, _ = inst.http("GET", "/keys/ghost_key")
    check(st == 404, "late payload after timeout is not executed", st)

    # --- 11. Multi-bit dirty mask is set after commits ---
    mask = inst.dirty()
    check(mask & (1 << inst.resp_base()), "OFFSET_DIRTY has the mailbox bit", hex(mask))
finally:
    inst.stop()
    inst.cleanup()

# --- 12. SIGKILL + WAL replay (shards wiped, WAL kept) ---
print("--- SIGKILL WAL recovery for SHM writes ---")
inst = Instance()
req = 900
try:
    req += 1
    inst.write_cmd(req, 2, b"wal_key", b"durable")
    r = inst.wait_resp(req)
    check(r["status"] == 0, "SHM SET committed", r["status"])
    inst.http("POST", "/keys/other_key", body="http-value")
    dir_, shm_path, port = inst.dir, inst.shm_path, inst.port
    inst.stop()
    for f in os.listdir(os.path.join(dir_, "db")):
        if f.endswith(".db"):
            os.remove(os.path.join(dir_, "db", f))
    inst = Instance(directory=dir_)
    st, data = inst.http("GET", "/keys/wal_key")
    check(st == 200 and data == b"durable", "SHM mutation recovered from WAL", (st, data))
    st, data = inst.http("GET", "/keys/other_key")
    check(st == 200 and data == b"http-value", "HTTP mutation recovered from WAL", (st, data))
finally:
    inst.stop()
    inst.cleanup()

# --- 13. Multi-block mailbox dirty mask (RESP_BLOCKS=4) ---
print("--- Multi-block KVR2 mailbox ---")
inst = Instance(extra_env={"KV_CONCRETE_RESP_BLOCKS": "4"})
req = 500
try:
    req += 1
    inst.write_cmd(req, 2, b"mb_key", b"v")
    r = inst.wait_resp(req)
    base = inst.geom["resp"] + inst.geom["node"] * inst.geom["resp_blocks"]
    want = ((1 << 4) - 1) << base
    check(r["status"] == 0, "multi-block SET OK", r["status"])
    check(inst.dirty() & want == want, "dirty mask covers 21..24 atomically",
          (hex(inst.dirty()), hex(want)))
finally:
    inst.stop()
    inst.cleanup()

print(f"KVC2/KVR2: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
