# Contributing to La Roca

Thank you for your interest in contributing to **La Roca Micro-KV** — an
ultra-low latency, zero-allocation, lock-free key/value engine written entirely
in **x86_64 Linux Assembly** (NASM + LD, no libc).

This document defines the non-negotiable bar for any contribution: **everything
proposed must be well documented and fully tested before it is reviewed.** The
goal is to keep the engine's deterministic `O(1)` performance and its
"everything by hand, no dependencies" philosophy intact.

---

## Table of contents

- [Ways to contribute](#ways-to-contribute)
- [Before you start](#before-you-start)
- [Development environment](#development-environment)
- [Pull request process](#pull-request-process)
- [Pull Request Checklist (hard gate)](#pull-request-checklist-hard-gate)
- [Documentation guidelines](#documentation-guidelines)
- [Testing guidelines](#testing-guidelines)
- [Assembly code style](#assembly-code-style)
- [Commit conventions](#commit-conventions)
- [Code of conduct](#code-of-conduct)

---

## Ways to contribute

- **Report bugs** — memory-safety issues, protocol violations, crashes.
- **Propose features** — new endpoints, optimizations, tooling.
- **Fix issues** — start from an open issue or open one first.
- **Improve docs and tests** — clearer docs and stronger suites are always welcome.

---

## Before you start

1. **Open an issue first** for anything beyond a trivial fix. Describe the problem
   and the intended approach so it can be agreed before code is written.
2. Read the concurrency model: [`docs/concurrency.md`](docs/concurrency.md)
   (shard seqlocks, group commit, WAL durability semantics).
3. Read the design rationale: [`docs/ADR-0001-concurrency-model.md`](docs/ADR-0001-concurrency-model.md).
4. Read [`docs/benchmarks-local.md`](docs/benchmarks-local.md) if your change
   touches the hot path, so you know which numbers must not regress.

---

## Development environment

Required:

- `nasm` (assembly)
- `binutils` (`ld`)
- `make`, `bash`
- `curl` (used by the test suites)

Optional (only for specific suites):

- `docker` + `docker compose` — the Docker-based suites (`test_recovery.sh`,
  `test_config_persistence.sh`) build and run the official image.
- `k6` — HTTP stress testing (`tests/run_all_tests.sh --stress`).

Build and run:

```bash
make clean && make   # builds bin/micro_rest (static ELF64)
./bin/micro_rest     # starts the engine on port 8080 (env: ROCK_PORT, LOG_LEVEL)
```

The engine writes its data files to `./db/` relative to the working directory.

---

## Pull request process

1. Fork the repository and create a branch from `main`.
2. Implement the change with **inline comments** explaining the non-obvious parts.
3. Add or update **tests** as required below.
4. Add or update **documentation in `docs/`** as required below.
5. Run the full verification suite and include the results in the PR description.
6. Open the PR with a description covering: **what changed, why, and how it was
   tested**.

---

## Pull Request Checklist (hard gate)

A PR is only reviewable when **every** item below is satisfied. Reviewers should
reject PRs that skip documentation or tests, even if the code looks correct.

### 1. Documentation — mandatory

- **Every behavior, API, data-layout, or architecture change MUST be documented**
  in two places:
  - **Inline comments** in the `.asm`/`.inc`/script explaining *why* at the
    instruction/block level (not just *what*).
  - **A markdown document under `docs/`** explaining the design, rationale, and
    trade-offs at a level a newcomer can follow.
- A `docs/` document is **required** when the change:
  - alters the HTTP API contract or request parsing (`openapi.yaml`, endpoints);
  - changes a data structure, shard layout, WAL format, or the on-disk format;
  - changes locking, seqlock, or memory-barrier contracts;
  - introduces a new subsystem, build target, or operational workflow;
  - affects the performance invariants documented in `README.md` and
    `BENCHMARKS.md`.
- The `docs/` documents must stay **consistent with the code**. If you change a
  documented behavior, update the document in the same PR.
- **Language: English only.** Comments, docs, commit messages, and test output
  must be in English.

### 2. Tests — mandatory

- **Every change must ship with tests.** A change that cannot be tested is not
  mergeable until that gap is closed or explicitly justified in the PR.
- Behavior change in the engine → add or extend a bash suite under `tests/` and
  wire it into [`tests/run_all_tests.sh`](tests/run_all_tests.sh).
- Concurrency change (locking, seqlocks, writer thread, accept layer) → also
  run `tests/test_concurrency.sh` and `tests/test_consistency.sh`.
- Where practical, demonstrate the test **fails before** the fix and **passes
  after** (red-green).
- No new dependency may be introduced to the engine itself; test-only tooling is
  acceptable if it is optional and documented.

### 3. Verification — mandatory, with evidence

Run these before requesting review and paste the results in the PR:

```bash
make clean && make          # builds clean
./tests/run_all_tests.sh    # mandatory: config + engine + recovery + security + concurrency + consistency
```

Additionally, depending on the change:

```bash
./tests/run_all_tests.sh --stress   # hot-path / concurrency changes (needs k6)
docker build -t blockmaker/la-roca-kv:1.3.0 .   # before Docker-based suites
bash -n tests/*.sh                  # shell changes
```

### 4. Performance invariants — no regressions

- Preserve the `O(1)` hot paths and the **zero-allocation / no-libc** property.
- Do not add synchronous disk I/O to the request path: per-write durability is
  guaranteed by the `O_DSYNC` WAL; shard `msync` stays deferred and off the
  hot path (see [`docs/concurrency.md`](docs/concurrency.md)).
- If a change trades correctness for speed, state it explicitly in the PR.
- Re-run the relevant benchmark scenario and compare against `BENCHMARKS.md`;
  a throughput or latency regression must be justified in the PR description.

---

## Documentation guidelines

- `docs/` holds process and architecture documents. Existing files:
  - [`docs/concurrency.md`](docs/concurrency.md) — concurrency model, shard
    seqlocks, group commit, WAL durability bounds.
  - [`docs/ADR-0001-concurrency-model.md`](docs/ADR-0001-concurrency-model.md) —
    architecture decision record for the SWMR model.
  - [`docs/benchmarks-local.md`](docs/benchmarks-local.md) — local before/after
    benchmark log for optimization phases.
- Inline comments explain *why* a block exists; `docs/` explains *how the system
  fits together*. Do not duplicate: reference the document instead of pasting it.
- Keep tables, command examples, and metrics in docs **verifiable and current**.

---

## Testing guidelines

The master orchestrator is [`tests/run_all_tests.sh`](tests/run_all_tests.sh).
It runs the mandatory suites and fails fast on the first failure:

- `tests/test_config_persistence.sh` — config & disk authority (Docker-based).
- `tests/test_engine.sh` — functional CRUD & B-Tree logic.
- `tests/test_recovery.sh` — WAL & fault recovery, `SIGKILL` resurrection (Docker-based).
- `tests/test_security.sh` — security hardening & protocol.
- `tests/test_concurrency.sh` — atomic concurrency & race conditions.
- `tests/test_consistency.sh` — SWMR consistency (GET returns only real values).

HTTP stress testing (requires `k6`):

```bash
k6 run tests/stress_test.js                     # default: 500 VUs / 30s
k6 run -e VUS=1000 -e DURATION=60s tests/stress_test.js
./tests/run_all_tests.sh --stress               # wired into the orchestrator
```

- Each new suite must be a standalone executable bash script that exits non-zero
  on failure, and must be registered in `tests/run_all_tests.sh`.
- The suites manage the engine's lifecycle themselves: never leave a background
  `micro_rest` process running after a test session, and never commit the `db/`
  directory or its artifacts.

---

## Assembly code style

- NASM, 64-bit (`elf64`), Intel syntax, no libc: kernel services via direct
  `syscall` instructions.
- Comment every basic block with *why* it exists; use `;` comments, not prose
  that restates the instruction.
- Keep per-request allocations at zero: fixed-size TLS buffers, fixed-size
  shards, no dynamic heap growth on the hot path.
- Respect the thread topology: reader threads never touch the WAL; the single
  writer thread owns all mutations. Changes here require a `docs/` document.
- No runtime dependencies: the linked binary must remain a static ELF64 with
  zero external libraries.

---

## Commit conventions

Use [Conventional Commits](https://www.conventionalcommits.org/):

- `feat:` — new feature or endpoint.
- `fix:` — bug or memory-safety fix.
- `refactor:` — behavior-preserving change.
- `docs:` — documentation only.
- `test:` — tests only.
- `chore:` — build, tooling, or housekeeping.

Keep messages in English, imperative mood, and reference the issue when relevant.

---

## Code of conduct

Be respectful, assume good intent, and keep reviews focused on the code. No
harassment or discrimination. Maintainers reserve the right to reject
contributions that do not meet the bar above, and to ask for changes before a PR
is merged.
