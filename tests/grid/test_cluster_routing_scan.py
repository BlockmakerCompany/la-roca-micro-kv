#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/grid/test_cluster_routing_scan.py  (T3.1.1 / T3.3.1)
# Project: La Roca Micro-KV
# Responsibility: 3-node local cluster sharing one 4KB SHM slab:
#   - KVGR slot publication + /meta topology
#   - 307 redirects on GET/POST/DELETE/prefix-SCAN
#   - orphan-shard 503 guard
#   - 300-key distributed multi-shard ordered listing
# -----------------------------------------------------------------------------
import http.client
import json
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


def free_tcp_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


class Node:
    def __init__(self, dir_, shm, node_id, mask, port=None, extra=None):
        self.dir = dir_
        self.port = port or free_tcp_port()
        env = os.environ.copy()
        env.update({
            "ROCK_PORT": str(self.port),
            "ROCK_CONCRETE_ENABLED": "1",
            "CONCRETE_SHM": shm,
            "CONCRETE_PORT": "19090",
            "ROCK_CONCRETE_GRID": "1",
            "ROCK_NODE_ID": str(node_id),
            "ROCK_SHARD_MASK": mask,
            "ROCK_REDIRECT_IP": "127.0.0.1",
            "ROCK_GRID_STALE_MS": "500",
            "ROCK_CONCRETE_GRID_MS": "20",
            "KV_CONCRETE_TELEMETRY_ENABLED": "0",
            "KV_CONCRETE_DATA_ENABLED": "0",
        })
        if extra:
            env.update(extra)
        self.proc = subprocess.Popen([BIN], cwd=dir_, env=env,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.time() + 5
        while time.time() < deadline:
            try:
                c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=0.2)
                c.request("GET", "/live")
                if c.getresponse().status == 200:
                    c.close(); return
            except OSError:
                time.sleep(0.02)
        raise RuntimeError(f"node {node_id} did not start")

    def req(self, method, path, body=None, port=None):
        c = http.client.HTTPConnection("127.0.0.1", port or self.port, timeout=5)
        c.request(method, path, body=body)
        r = c.getresponse()
        data = r.read()
        hdrs = dict(r.getheaders())
        st = r.status
        c.close()
        return st, data, hdrs

    def follow(self, method, path, body=None):
        st, data, hdrs = self.req(method, path, body)
        hops = 0
        while st == 307 and hops < 5:
            loc = hdrs["Location"]
            port = int(loc.split(":")[2].split("/")[0])
            st, data, hdrs = self.req(method, path, body, port=port)
            hops += 1
        return st, data, hdrs, hops

    def kill(self):
        self.proc.kill(); self.proc.wait()


base = tempfile.mkdtemp(prefix="roca_grid_")
shm = os.path.join(base, "slab.data")
dirs = [os.path.join(base, f"n{i}") for i in range(3)]
for d in dirs:
    os.makedirs(d)
nodes = []
try:
    print("--- 3-node grid cluster ---")
    nodes.append(Node(dirs[0], shm, 0, "a-i"))
    nodes.append(Node(dirs[1], shm, 1, "j-r"))
    nodes.append(Node(dirs[2], shm, 2, "s-z,misc"))
    time.sleep(0.4)

    # /meta topology
    st, data, _ = nodes[0].req("GET", "/meta")
    meta = json.loads(data)
    check(st == 200 and meta["grid"] is True and meta["self"] == 0,
          "/meta grid/self", data[:120])
    check(meta["cluster_size"] == 3, "cluster_size == 3", meta.get("cluster_size"))
    ids = sorted(n["id"] for n in meta["nodes"])
    check(ids == [0, 1, 2], "all 3 nodes advertised", ids)
    check(all("shard_mask" in n and n["shard_mask"].startswith("0x") for n in meta["nodes"]),
          "nodes carry shard_mask")

    # Local owner: no redirect
    st, data, _ = nodes[0].req("POST", "/keys/apple", body="red")
    check(st == 200, "owned shard served locally", st)

    # Remote owner: 307 with Location + X-Owner-Node
    st, data, hdrs = nodes[0].req("POST", "/keys/mango", body="yellow")
    check(st == 307, "non-owner POST -> 307", st)
    check(hdrs.get("Location", "").startswith(f"http://127.0.0.1:{nodes[1].port}/keys/mango"),
          "Location points to node 1", hdrs.get("Location"))
    check(hdrs.get("X-Owner-Node") == "1", "X-Owner-Node: 1", hdrs.get("X-Owner-Node"))
    st, data, hdrs, hops = nodes[0].follow("POST", "/keys/mango", body="yellow")
    check(st == 200 and hops == 1, "followed redirect stored mango", (st, hops))

    # GET / DELETE redirects
    st, _, hdrs = nodes[1].req("GET", "/keys/zebra")
    check(st == 307 and hdrs.get("X-Owner-Node") == "2", "GET zebra redirects to node 2", st)
    st, _, hdrs, _ = nodes[0].follow("POST", "/keys/zebra", body="stripes")
    check(st == 200, "zebra stored on owner")
    st, _, hdrs = nodes[2].req("GET", "/keys/zebra")
    check(st == 200, "owner serves zebra locally", st)
    st, _, hdrs = nodes[2].req("DELETE", "/keys/apple")
    check(st == 307 and hdrs.get("X-Owner-Node") == "0", "DELETE redirects back to node 0", st)

    # Prefix SCAN redirect
    st, _, hdrs = nodes[0].req("GET", "/keys?prefix=ze")
    check(st == 307 and hdrs.get("X-Owner-Node") == "2", "prefix SCAN redirects to shard owner", st)

    # Orphan shard: no live node advertises 'q'? node1 owns j-r, so use a hole:
    # stop node 1 and wait for eviction, then request a 'q' key.
    nodes[1].kill()
    time.sleep(0.9)
    st, data, _ = nodes[0].req("GET", "/keys/queen")
    check(st == 503 and b"SHARD_UNAVAILABLE" in data, "orphan shard -> 503", (st, data[:80]))

    # Restart node1 for the distributed scan
    nodes[1] = Node(dirs[1], shm, 1, "j-r")
    time.sleep(0.4)

    # 300-key distributed listing across all 27 shards
    seed = []
    for i in range(300):
        k = chr(ord('a') + i % 26) + f"{i:03d}"
        seed.append(k)
        st, data, hdrs, hops = nodes[0].follow("POST", f"/keys/{k}", body=f"v{i}")
        if st != 200:
            check(False, f"seed write {k}", st)
            break
    st, data, _ = nodes[0].req("GET", "/meta")
    meta = json.loads(data)
    check(meta["cluster_size"] == 3, "cluster back to 3 after restart", meta["cluster_size"])

    collected = []
    for letter in "abcdefghijklmnopqrstuvwxyz":
        st, data, hdrs, hops = nodes[0].follow("GET", f"/keys?prefix={letter}&limit=500")
        if st == 200 and data:
            collected.extend(x for x in data.decode().splitlines() if x)
    keyset = set(seed)
    collected = [k for k in collected if k in keyset]

    check(len(collected) == 300, "300 keys retrieved", len(collected))
    check(len(set(collected)) == 300, "0 duplicates", len(set(collected)))
    check(collected == sorted(seed), "strict lexicographical order and 0 missing keys")
finally:
    for n in nodes:
        n.kill()
    shutil.rmtree(base, ignore_errors=True)

print(f"Grid cluster: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
