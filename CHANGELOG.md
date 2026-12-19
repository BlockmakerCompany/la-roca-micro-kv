# Changelog

Todas las modificaciones notables de este proyecto se documentan en este archivo.
El formato sigue Keep a Changelog y este proyecto usa versionado semántico.

## [Unreleased]

## [v2.0.0] - 2026-12-18

### Added
- **Concrete SHM bridge (Epic 1):** zero-heap `envp` scanner with HOSTNAME
  ordinal derivation (`ROCK_NODE_ID=auto`) and 64-bit block-occupancy geometry
  guard (`exit 5`) in `src/concrete/concrete_geom.asm`; 4096-byte slab lifecycle
  with dirty-bitmap publication and non-blocking UDP wake-up
  (`concrete_shm.asm`); `X-Concrete-Block` materialization and AVX2 stabilized
  `GET /state/N` (`concrete_state.asm`); `"KVM2"` RED telemetry on a timerfd
  (`concrete_telemetry.asm`).
- **Zero-copy data plane (Epic 2):** 1 ms `"KVC2"` descriptor scanner with
  hardware CRC32C, 50-tick out-of-order healing, dedup and target filtering
  (`concrete_cmd_rx.asm`); direct SWMR dispatch of GET/SCAN and futex-ring
  SET/DEL (`concrete_dispatch.asm`); anti-torn `"KVR2"` mailboxes with
  multi-block dirty masks (`concrete_mailbox.asm`).
- **Grid control plane (Epic 3):** `"KVGR"` slot telemetry and clock-skew-safe
  peer eviction (`grid/grid_slot.asm`); 27-bit `ROCK_SHARD_MASK` grammar
  (`hex`, ranges, `misc`, `auto`, per-node lists) with an `exit 4` split-brain
  audit (`grid/shard_mask.asm`); pressure-aware `307` routing, orphan `503`
  and `GET /meta` (`grid/grid_route.asm`).
- **Day-2 operations (Epic 4):** `signalfd4`-based graceful shutdown with Grid
  drain, ring drain, `MS_SYNC` shard flush and WAL `fdatasync`
  (`src/ops/shutdown.asm`); `/v1/health/{live,ready}` probes; `SO_SNDTIMEO`,
  bounded futex wait + deterministic `503` shedding; W3C `traceparent`
  validation/echo; official Helm chart `charts/la-roca-kv` with opt-in
  Concrete sidecar and 16-node Grid ceiling.

### Changed
- HTTP request framing: `read_full_request` now reassembles split TCP segments
  (headers + Content-Length body) and tolerates bare-LF header terminators.
- Writer ring jobs now carry an origin tag (`HTTP_FD` vs `CONCRETE_SHM`) and
  KVC2 metadata; ring capacity and backpressure remain futex-based.
- `GET /ready` is now routed and shares readiness semantics with
  `/v1/health/ready`.

### Fixed
- `log_msg` clobbered callee-saved `RBX`, corrupting the WAL fd held by the
  recovery loop and silently stopping replay after the first record.
- `handle_set` matched `"Con"` anywhere, so `X-Concrete-Block` could be parsed
  as `Content-Length`; the scan is now anchored at header line starts.

### Tests
- New suites: `tests/unit` (C geometry/mask), `tests/concrete` (bridge, KVM2,
  KVC2/KVR2, SHM concurrency), `tests/grid` (ownership guard, 3-node routing and
  distributed scan, owner selection), `tests/ops` (shutdown, probes, sockets,
  traceparent, backpressure) and `tests/k8s` (Helm matrix). Run with
  `tests/run_concrete_tests.sh`.

## [v1.3.0] - 2026-11-30

### Fixed
- Set `TCP_NODELAY` on every accepted socket (`src/main.asm`). The HTTP
  response is emitted as several `write()` calls (headers / content-length /
  delimiter / body); with Nagle enabled each subsequent segment waited for
  the ACK of the previous one, and the peer's delayed ACK (min 40ms on
  Linux) turned into a fixed ~40ms latency step on every response under
  load. With the fix, the median latency drops from ~40.9ms to ~107µs and
  the throughput ceiling rises from ~640 req/s to ~5,900 req/s (single
  instance, loopback, i5-1135G7).

### Changed
- fair k6 stress test and HTTP-layer scaling for high concurrency

- Rewrite tests/stress_test.js to exercise the SWMR model: keys spread
  across the 26 alphabetic shards, 80/20 GET/POST mixed load, and tunable
  VUs/DURATION/READ_RATIO via env (default 500 VUs / 30s). Threshold is now
  http_req_failed < 0.1% instead of the p95 latency (loopback saturates
  before the engine does).
- Raise FLUSH_EVERY 32 -> 128: the shard msync is already MS_ASYNC and off
  the hot path, so deferring it further clears the write path. Per-write
  durability is still guaranteed by the O_DSYNC WAL.
- Scale the accept layer to absorb high VU load without transport failures:
  NUM_READERS 4 -> 16, listen backlog 128 -> 4096, and keep-alive
  SO_RCVTIMEO 10ms -> 1s. At 500 VUs this drops http_req_failed from ~1%
  (EOF/RST) to 0.00%.
- Re-run the full benchmark suite on the development machine and rewrite
  BENCHMARKS.md with measured numbers for this hardware (the previous
  report was produced on a colleague's machine against the first engine
  version and is kept in git history).

Verified: make clean; k6 500 VUs / 30s -> 0 failed requests (19609 total),
100% checks (GET 200 + POST 200). The earlier intermittent 404 was a test
artifact (multiple SO_REUSEPORT instances), not an engine bug.
TCP_NODELAY verified: k6 1 VU -> 2,579 req/s (was 143), median 87µs
(was 0.83ms), p95 0.80ms (was 40.9ms). Full re-measurement documented in
BENCHMARKS.md (~1.7M requests, zero 5xx).

### Fixed
- address PR #19 review feedback
- set.asm: fix double close on error paths (handle_400/handle_507 already close)
- del.asm: fix fd leak on key-miss (handle_404 responds but does not close)
- worker.asm: bound FUTEX_WAIT with a 1s timeout so a dead writer cannot hang readers
- config_runtime.asm: validate key size (1..32), value size (<=985) and node max keys (<=65535) before layout math; refuse to start on violation
- storage.asm: use MS_ASYNC for the periodic shard flush (no ~1.7GB stall); document seqlock memory barriers
- tests: test_consistency spreads keys across shards and validates GETs; test_config_persistence uses key sizes within the WAL limit
- docs: clarify durability bound, benchmark table, README speedup attribution, complete truncated changelog entries

## [v1.2.0] - 2026-10-17

### Added
- per-shard seqlock with full reader-side protocol
- futex-based ring buffer backpressure (no busy-poll, no overflow)
- group-commit shard msync, remove per-request 64MB flush (SET ~5.3x faster)

### Changed
- ignore db/ data directory and untrack shard files

### Fixed
- dynamic key geometry for SWMR (rt_key_size)
- B-tree entries now use rt_key_size instead of hardcoded 32-byte keys
- Handlers/routers (set, del, scan, router_keys, router_keys_get) enforce the key length limit from rt_key_size instead of a fixed 31
- Fixes test_config_persistence.sh: with ROCK_KEY_SIZE=64, POST wrote the slot but GET returned Not Found because the index was still 32-wide

### Docs
- add concurrency ADR, model, and local benchmark baseline
- document measured SWMR performance
- README: add measured results (GET ~1224 req/s, SET ~885 req/s, k6 50 VUs ~1437 req/s / p95 39.45ms) and clarify read vs write latency
- ARCHITECTURE: add §3.4 SWMR concurrency model (per-shard seqlock, futex backpressure, group commit); note dynamic B+Tree key geometry
- docs/benchmarks-local.md: record final phase (GET 1224, SET 885) and the k6 stress test run
