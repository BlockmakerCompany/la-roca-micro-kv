#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/concrete/test_shm_concurrency.py  (T1.2.2 / T1.3.2)
# Project: La Roca Micro-KV
# Responsibility:
#   - concurrent multi-block publication: exact 64-bit dirty bitmap + UDP pokes
#   - anti-torn stabilized reads under concurrent 64-byte mutations
# -----------------------------------------------------------------------------
import http.client
import os
import shutil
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


work = tempfile.mkdtemp(prefix="roca_shmc_")
shm = os.path.join(work, "slab.data")
port = free_tcp_port()
udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
udp.bind(("127.0.0.1", 0))
udp.settimeout(1)
wakeup_port = udp.getsockname()[1]
env = os.environ.copy()
env.update({"ROCK_PORT": str(port), "ROCK_CONCRETE_ENABLED": "1",
            "CONCRETE_SHM": shm, "CONCRETE_PORT": str(wakeup_port - 1)})
proc = subprocess.Popen([BIN], cwd=work, env=env,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def request(method, path, body=None, headers=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    c.request(method, path, body=body, headers=headers or {})
    r = c.getresponse()
    data = r.read()
    st = r.status
    c.close()
    return st, data


try:
    deadline = time.time() + 5
    while time.time() < deadline:
        try:
            if request("GET", "/live")[0] == 200:
                break
        except OSError:
            time.sleep(0.02)

    # --- 1. Concurrent publications: exact dirty bitmap + UDP wake-ups ---
    print("--- concurrent dirty-bitmap publication ---")
    errors = []

    def writer(block):
        try:
            st, _ = request("POST", f"/keys/race_{block}", body=bytes([0x41 + block]) * 64,
                            headers={"X-Concrete-Block": str(block)})
            if st != 200:
                errors.append((block, st))
        except OSError as e:
            errors.append((block, str(e)))

    threads = [threading.Thread(target=writer, args=(b,)) for b in range(40, 48)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    time.sleep(0.1)
    with open(shm, "rb") as f:
        slab = f.read(4096)
    dirty = int.from_bytes(slab[8:16], "little")
    want = 0
    for b in range(40, 48):
        want |= 1 << b
    check(not errors, "all 8 concurrent writes returned 200", errors[:3])
    check(dirty & want == want, "dirty bitmap has all 8 bits", hex(dirty))

    pokes = 0
    udp.settimeout(0.3)
    try:
        while True:
            data, _ = udp.recvfrom(8)
            if data == b"!":
                pokes += 1
    except socket.timeout:
        pass
    check(pokes >= 8, "one UDP wake-up per publication", pokes)

    # --- 2. Stabilized read: no torn 64-byte snapshots ---
    print("--- stabilized read under mutation ---")
    block = 42
    request("POST", "/keys/torn", body=b"\xAA" * 64, headers={"X-Concrete-Block": str(block)})
    stop = threading.Event()

    def mutator():
        i = 0
        while not stop.is_set() and i < 120:
            byte = b"\xAA" if i % 2 else b"\x55"
            request("POST", "/keys/torn", body=byte * 64,
                    headers={"X-Concrete-Block": str(block)})
            i += 1

    mt = threading.Thread(target=mutator)
    mt.start()
    mixed = 0
    reads = 0
    while mt.is_alive():
        st, data = request("GET", f"/state/{block}")
        reads += 1
        if st == 200 and len(data) == 64 and len(set(data)) != 1:
            mixed += 1
    stop.set()
    mt.join()
    check(reads > 100, "performed a meaningful number of stabilized reads", reads)
    check(mixed == 0, "zero mixed 0xAA/0x55 snapshots", mixed)
finally:
    proc.kill()
    proc.wait()
    udp.close()
    shutil.rmtree(work, ignore_errors=True)

print(f"SHM concurrency: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
