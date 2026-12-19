#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# Suite: tests/ops/test_w3c_traceparent.py  (T4.3.2)
# Project: La Roca Micro-KV
# Responsibility: W3C traceparent validation/echo on GET and POST, malformed
#                 tolerance (never 400), all-zero id rejection, injection guard.
# -----------------------------------------------------------------------------
import http.client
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
VALID = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"


def check(cond, label, detail=""):
    global failures
    if cond:
        print(f"  [PASS] {label}")
    else:
        failures += 1
        print(f"  [FAIL] {label} {detail}")


def free_tcp_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


work = tempfile.mkdtemp(prefix="roca_tp_")
port = free_tcp_port()
env = os.environ.copy(); env["ROCK_PORT"] = str(port)
proc = subprocess.Popen([BIN], cwd=work, env=env,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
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

    def request(method, path, body=None, tp=None):
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
        headers = {"traceparent": tp} if tp is not None else {}
        c.request(method, path, body=body, headers=headers)
        r = c.getresponse(); data = r.read(); st = r.status
        hdrs = dict(r.getheaders()); c.close()
        return st, data, hdrs

    def raw(req):
        s = socket.create_connection(("127.0.0.1", port), timeout=3)
        s.sendall(req)
        data = b""
        s.settimeout(1)
        try:
            while True:
                chunk = s.recv(8192)
                if not chunk:
                    break
                data += chunk
        except socket.timeout:
            pass
        s.close()
        return data

    request("POST", "/keys/foo", body="bar")
    print("--- W3C traceparent conformance ---")

    st, data, h = request("GET", "/keys/foo", tp=VALID)
    check(st == 200 and h.get("traceparent") == VALID, "valid v00 echoed on GET",
          (st, h.get("traceparent")))
    st, data, h = request("POST", "/keys/foo", body="bar", tp=VALID)
    check(st == 200 and h.get("traceparent") == VALID, "valid v00 echoed on POST",
          (st, h.get("traceparent")))

    malformed = {
        "all-zero trace-id": "00-00000000000000000000000000000000-00f067aa0ba902b7-01",
        "all-zero span-id": "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01",
        "uppercase hex": "00-4BF92F3577B34DA6A3CE929D0E0E4736-00F067AA0BA902B7-01",
        "short header": "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7",
        "non-hex digit": "00-4bf92f3577b34da6a3ce929d0e0e473g-00f067aa0ba902b7-01",
        "version 01": "01-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
    }
    for label, tp in malformed.items():
        st, data, h = request("GET", "/keys/foo", tp=tp)
        check(st == 200 and "traceparent" not in h, f"ignored without 400: {label}",
              (st, h.get("traceparent")))

    # Header injection attempt: CRLF inside the value must not create headers.
    evil = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01\r\nX-Evil: 1"
    resp = raw((f"GET /keys/foo HTTP/1.1\r\nHost: x\r\n"
                f"traceparent: {evil}\r\n\r\n").encode())
    check(resp.startswith(b"HTTP/1.1 200"), "injection attempt still served", resp[:20])
    tp_lines = [l for l in resp.split(b"\r\n") if l.lower().startswith(b"traceparent:")]
    check(b"X-Evil" not in resp and all(l == b"traceparent: " + VALID.encode() for l in tp_lines),
          "echo can never contain CRLF (only the 55 valid chars)")
finally:
    proc.kill(); proc.wait()
    shutil.rmtree(work, ignore_errors=True)

print(f"T4.3.2: {'PASS' if failures == 0 else str(failures) + ' failure(s)'}")
sys.exit(1 if failures else 0)
