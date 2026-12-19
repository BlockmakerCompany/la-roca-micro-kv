# Architecture of La Roca: From the Metal Up

La Roca Micro-KV is a study in uncompromising efficiency. In an era of bloated runtimes, this document explores the low-level mechanics—from raw syscall routing to deterministic memory geometry and shared-memory cluster coordination—that allow a pure x86_64 Assembly engine to deliver hardware-accelerated security, lock-free concurrency, and crash-resilient integrity from the metal up.

---

## 1. The Geometry of Zero: Index/Data Separation & B+ Trees

In modern high-level languages, memory management is often a black box handled by garbage collectors or complex allocators. In **La Roca**, we discarded the box entirely. To maintain an ultra-compact binary footprint without sacrificing speed, we replaced flat arrays with an ultra-optimized **Index/Data Separation Architecture** powered by B+ Trees.

### 1.1 The Death of Malloc/Free: Bump Allocation & O(log N) Access
Dynamic memory allocation is the enemy of predictable latency. In Assembly, every call to a heap allocator introduces fragmentation risks and non-deterministic execution paths.

La Roca splits its 27 alphabetical shards into two distinct physical realms managed without `libc`:
- **The Data Space (Append-Only):** Records are written sequentially into fixed **1024-byte (1KB) slots** using a lightning-fast *Bump Allocator*. Data never moves once written.
- **The Index Space (B+ Tree):** To find records instantly, a 2-Level B+ Tree stores the keys (32 bytes by default, configurable via `ROCK_KEY_SIZE` at runtime) and an 8-byte absolute memory pointer to the Data Slot. The B+ Tree geometry — entry width and node capacity — is recomputed dynamically from the active key size.

By separating the index from the payload, an update to an existing key is a simple $O(1)$ **In-Place Pointer Swap** in the B+ Tree, bypassing the need to move megabytes of data.

```mermaid
graph TD
    subgraph "Index Space (B+ Tree)"
    Root[Directory Node] --> L1[Leaf Node: A-M]
    Root --> L2[Leaf Node: N-Z]
    end
    
    subgraph "Data Space (Bump Allocated)"
    S1[Slot: 1024b] 
    S2[Slot: 1024b]
    S3[Slot: 1024b]
    end
    
    L1 -->|8-byte Pointer| S2
    L2 -->|8-byte Pointer| S3
    
    style Root fill:#f96,stroke:#333,stroke-width:2px
    style S2 fill:#d1e7dd,stroke:#0f5132
```

### 1.2 Cache Locality & 256KB Mega-Pages
Modern CPUs are only as fast as their cache hits. A standard B-Tree using 4KB OS pages forces the CPU to chase pointers across deep branches, ruining the L1/L2 cache.

La Roca solves this using **Mega-Pages**:
- **Massive 256KB Nodes:** A single B+ Tree node in La Roca is 256KB, capable of holding up to **6,553 keys** (at default 32B key width). This allows the engine to store millions of records per shard with a maximum tree depth of 2.
- **Hardware Alignment:** Data slots remain strictly 1KB. This ensures every payload is aligned with CPU Cache Lines (64 bytes), allowing the CPU’s hardware prefetcher to load data with surgical precision without straddling page boundaries.
- **Linked Leaves (Range Scans):** B+ Tree leaves contain pointers to their siblings (`NODE_OFFSET_NEXT`). When performing a range or prefix scan, the engine locates the starting key in $O(\log N)$ and sweeps contiguous memory horizontally, ignoring the upper tree structure.

```mermaid
graph LR
    subgraph "256KB Mega-Page (Leaf)"
    H[Header: 19b] --- K1[Key 1 + Ptr] --- K2[Key 2 + Ptr] --- KN[Key 6553 + Ptr]
    end
    KN -->|Next Leaf Ptr| L2[Next 256KB Mega-Page]
    
    style H fill:#eee,stroke:#999
    style K1 fill:#d1e7dd,stroke:#0f5132
    style K2 fill:#d1e7dd,stroke:#0f5132
    style KN fill:#d1e7dd,stroke:#0f5132
```

### 1.3 Spatial Safety: Security via Architectural Geometry
In high-level languages like C, buffer overflows are a constant threat due to manual heap management and "soft" boundary checks. In **La Roca**, security is enforced by the **geometry of the system itself**.

- **Bump Allocator Boundaries:** The allocator tracks a single `Next Free Pointer`. Before any 1KB slot or 256KB Mega-Page is allocated, the engine uses register-level bounds checking against the hardcoded 64MB shard limit. If `Pointer + Requested_Size > 64MB`, the allocation is rejected (`507 Insufficient Storage`).
- **Heap-less Sandboxing:** By eliminating dynamic allocation, we remove Heap Spraying and Use-After-Free (UAF) attack vectors. There is no "free" list to corrupt.
- **Memory-Mapped Isolation:** Each shard is mapped into its own rigid memory segment. The fixed architecture acts as a physical cage; a process writing to a specific key has no architectural path to reach the engine's internal instruction pointers or syscall tables.

---

## 2. Write-Ahead Logging (WAL): Sequential Durability

Persistence is meaningless if data is corrupted during a crash. To provide atomic durability without heavy journaling layers, La Roca implements a low-level **Write-Ahead Log (WAL)**.

### 2.1 The WAL-First Commit Protocol & Deferred Shard Flushing
Before any modification touches the memory-mapped shards, a transaction record is serialized and appended to the WAL opened with `O_DSYNC` (`0x1442`), ensuring physical persistence before returning `200 OK`.
- **Sequential I/O Advantage:** Unlike shard updates which touch scattered B+ Tree pages, WAL operations are strictly append-only, maximizing write-combining efficiency on NVMe drives.
- **Group Commit (`FLUSH_EVERY=128`):** Because per-write durability is carried by the `O_DSYNC` WAL, expensive 64MB `msync` calls (`flush_all_shards`) are removed from the hot path and executed in batches by the Writer thread.
- **The Source of Truth:** Main shards act as a materialized projection of the log. Upon a `SIGKILL`, the engine treats the WAL as the sole authority for un-flushed dirty pages.

```mermaid
sequenceDiagram
    participant API as Ingress (HTTP / Concrete SHM)
    participant Ring as Futex Job Ring
    participant WAL as Write-Ahead Log (O_DSYNC)
    participant Shard as B+ Tree Shard (mmap)

    API->>Ring: 1. Enqueue Mutation (FUTEX_WAKE)
    Ring->>WAL: 2. Sequential Append + Hardware Sync
    Note over WAL: Durable Commit Point Reached
    Ring->>Shard: 3. Per-Shard Seqlock Odd -> B+ Tree Mutate -> Even
    Ring-->>Shard: 4. Batch msync every 128 writes
```

### 2.2 Hardware-Accelerated Integrity (CRC32C)
Software-based hashes introduce latency penalties that contradict the "Zero-Libc" philosophy. **La Roca** delegates data integrity directly to silicon.

- **SSE4.2 Hardware Acceleration:** We use the native x86_64 `CRC32` opcode, computing checksums over 1KB slots and shared-memory frames at register speed (~10–20 CPU cycles).
- **End-to-End Verification:** Checksums are stamped at write time and verified during cold boot and shared-memory IPC transfers. Any mismatch halts recovery or rejects malformed frames before silent corruption can propagate.

### 2.3 The "Immortal" Recovery Cycle
La Roca survives sudden power loss or `SIGKILL` termination via a deterministic boot audit:

1. **Cold-Audit (WAL Scanning):** On startup, the engine scans `wal.log` and audits the CRC32C signature of every transaction frame.
2. **Deterministic Replay:** Valid `SET` and `DELETE` records are re-applied directly into the memory-mapped shards, reconstructing the B+ Tree state.
3. **Torn-Write Immunity:** If a crash interrupted a trailing frame mid-flight, its CRC32C validation fails and the incomplete tail is cleanly discarded. Recovery is strictly idempotent.

---

## 3. The Syscall Router & SWMR Concurrency

Most modern applications rely on thick abstractions in the C Standard Library (`libc`). **La Roca** communicates directly with the Linux kernel via the `syscall` instruction—achieving static purity, immunity to dependency vulnerabilities, and near-instant cold starts.

### 3.1 High-Performance HTTP Plane & The "Guillotine" Parser
The HTTP/1.1 interface (`:8080`) runs directly over raw Berkeley Sockets:
- **Keep-Alive Fast Lane with 10ms Hardware Protection:** Valid persistent connections bypass repeated TCP 3-way handshakes, keeping LAN read p(95) latency sub-millisecond. To prevent idle clients from exhausting file descriptors ("the idle hostage problem"), `SO_RCVTIMEO` is enforced at **10 milliseconds**—reclaiming inactive sockets automatically.
- **Minimalist Assembly State Machine:** Input is scanned in a single pass into pre-allocated 8KB buffers. Syntax violations, missing `Content-Length` (`411`), or oversized payloads (`413`) trigger **The Guillotine**: an immediate error response followed by `sys_close`, neutralizing HTTP Request Smuggling.

### 3.2 Concurrency Model: Shard-Isolated SWMR
La Roca separates read and write execution paths under a **Single-Writer, Multiple-Reader (SWMR)** architecture (`ADR-0001`):

- **Per-Shard Seqlocks (`seq_locks[27]`):** Rather than a global mutex, each of the 27 alphabetical shards maintains an independent 64-bit sequence counter. Mutations in shard `a` never contend with traffic on shard `b`.
- **Lock-Free Readers:** `GET` (`btree_find`) and `SCAN` (`handle_scan`) acquire zero locks. Readers sample the target shard's sequence counter (retrying if odd), traverse the B+ Tree, and re-verify the counter before returning—providing atomic point-read consistency at L1/L2 cache speed.
- **Deterministic Futex Backpressure:** The HTTP/IPC producer and the `sys_clone` Writer thread coordinate over a bounded ring buffer via `sys_futex` (`FUTEX_WAIT` / `FUTEX_WAKE`), eliminating CPU-wasting busy-polls and preventing silent queue overflows under heavy bursts.

---

## 4. Concrete Integration: Zero-Copy SHM Data Plane & Distributed Grid

To break past the physical limits of HTTP/1.1 text parsing and single-node storage without introducing external coordinators (Go/Rust proxies, ZooKeeper, or etcd), La Roca integrates natively with **Concrete**—BlockMaker's pure x86_64 Assembly Distributed Shared Memory (DSM) synchronization agent.

### 4.1 Architectural Philosophy: SHM Locally, UDP Mesh Globally

#### Dual-Ingress Convergence: First-Class REST + Optional SHM Fast-Path
Concrete integration is **strictly additive**: the HTTP/1.1 RESTful interface (`:8080`) remains permanently available as a first-class ingress for external clients, gateways, CLI tooling, and standalone deployments. HTTP and Concrete SHM are not separate stores—both planes converge onto the exact same **SWMR Futex Writer Ring**, **WAL (`O_DSYNC`)**, and **27 Seqlock-protected B+ Tree shards**:
- **Write via REST, Read via SHM:** External `POST /keys/{k}` mutations are immediately visible to internal co-located services reading via `"KVC2"` (or directly from a 64-byte slot when materialized with `X-Concrete-Block: N`).
- **Write via SHM, Read via REST:** High-frequency internal `"KVC2"` `SET`/`DEL` mutations traverse the WAL and B+ Tree pipeline, making them immediately queryable by external HTTP `GET /keys/{k}` and prefix `SCAN` callers.
- **Standalone Mode (`ROCK_CONCRETE_ENABLED=0`):** Runs purely as the classic REST Micro-KV engine with zero Concrete dependency or syscall footprint.


La Roca never speaks Concrete's 80-byte UDP wire protocol directly. Instead, both engines map the exact same **4096-byte POSIX Shared Memory slab** (`/dev/shm/concrete.data`, divided into 64 cache-line-aligned blocks of 64 bytes).
- **Zero-Syscall Local Reads:** Co-located processes read state directly from L1-cached shared memory (`PROT_READ | MAP_SHARED`).
- **Asynchronous Mesh Broadcast:** When La Roca mutates a shared block, it executes `sfence`, atomically sets the block's bit in `OFFSET_DIRTY` (`shm + 8`) via `lock bts` / `lock or`, and fires a 1-byte non-blocking UDP wake-up (`"!"`) to `127.0.0.1:(CONCRETE_PORT + 1)`. Concrete stamps a monotonic Hybrid Logical Clock (HLC) sequence and replicates the 64-byte delta across the cluster at 400k+ PPS.
- **Strictly Opt-In:** When `ROCK_CONCRETE_ENABLED=0` (default), La Roca executes zero Concrete syscalls and preserves standalone v1.x behavior.

```mermaid
graph LR
    subgraph "Local Node / Pod IPC Namespace"
    Client[Co-located Service] <-->|Zero-Copy mmap| SHM[(/dev/shm/concrete.data\n4096B = 64 x 64B)]
    KV[La Roca Micro-KV\nHTTP :8080] <-->|KVC2 / KVR2 / KVGR| SHM
    KV -.->|1B UDP Wake-up :9091| Conc[Concrete Sidecar\nUDP :9090]
    SHM <-->|OFFSET_DIRTY + rep movsb| Conc
    end
    Conc <==>|80B Wire Protocol v2\nHLC + CAS LWW| Mesh((Remote Concrete\nCluster Mesh))

    style SHM fill:#fff3cd,stroke:#856404,stroke-width:2px
    style KV fill:#d1e7dd,stroke:#0f5132
    style Conc fill:#cff4fc,stroke:#055160
```

### 4.2 The 4KB Slab Map & Boot Geometry Guard (`exit 5`)
All shared-memory regions are validated at startup before binding TCP sockets. Any overlapping range, attempt to use Block `0`, or ceiling violation aborts startup immediately with **exit code 5** and a diagnostic message on `stderr`.

| Block Range | Default | Magic / Tag | Subsystem & Role |
| :--- | :--- | :--- | :--- |
| **`0`** | `0` | Concrete Core | **Engine Metadata Guillotine:** Bytes `+8..+15` hold the 64-bit `OFFSET_DIRTY` bitmap. Never addressable by user or data paths. |
| **`1`** | `1` | `"KVM2"` | **RED Telemetry Slot:** Lock-free 64-byte snapshot of request rates, error counts, ring saturation, WAL LSN, and key totals. |
| **`2`** | `2` | `"KVC2"` | **Zero-Copy Command Descriptor:** CRC32C-protected binary opcodes (`GET`, `SET`, `DEL`, `SCAN_PREFIX`) bypassing HTTP/TCP. |
| **`3..20`** | `18 blocks` | Raw Payload | **Payload Window (1,152 Bytes):** Holds key + full 1024-byte slot value in a single transfer without multi-chunk fragmentation. |
| **`21..36`** | `16 blocks` | `"KVR2"` | **Per-Node Response Mailboxes:** Anti-torn response buffers (`SFENCE` + hardware CRC32C) returning lookup payloads or WAL commit ACKs. |
| **`37..47`** | `11 blocks` | Application | **HTTP Materialized State:** Free application blocks populated via `POST /keys/{k}` with `X-Concrete-Block: N` and inspectable via `GET /state/N`. |
| **`48..63`** | `16 blocks` | `"KVGR"` | **Grid Control Plane (`48 + ROCK_NODE_ID`):** Cluster membership, shard ownership masks, load pressure, and zero-DNS peer discovery for up to 16 nodes. |

### 4.3 The Zero-Copy Data Plane (`"KVC2"` / `"KVR2"`) & Out-of-Order Healing
Co-located microservices or remote mesh producers can execute KV operations directly through memory:
1. **Stabilized AVX2 Double-Read:** A 1ms `timerfd` integrated into the engine's event loop polls `CMD_BLOCK` using two 256-bit AVX2 loads separated by `lfence`, retrying up to 3 times on torn reads.
2. **50ms Mesh Healing Window:** Because Concrete replicates each 64-byte block as an independent UDP packet, `CMD_BLOCK` (`2`) can arrive across the network microseconds ahead of trailing payload blocks (`3..20`). If `cmd_crc32` is valid (`magic == "KVC2"`) but `payload_crc32` mismatches, La Roca holds the `req_id` pending for up to **50 ticks (50ms)** until all blocks converge, executing the mutation exactly once.
3. **SWMR Execution:** `GET` and `SCAN_PREFIX` execute directly against `btree_find` under the shard's seqlock; `SET` and `DEL` enqueue into the Futex Writer Ring, preserving strict WAL `O_DSYNC` durability.

### 4.4 The Grid Control Plane (`Blocks 48..63`) & Distributed Scaling
When `ROCK_CONCRETE_GRID=1` is enabled, La Roca scales horizontally across up to 16 nodes (`ROCK_NODE_ID` `0..15`) with zero external service registries:

#### Key Architectural Decisions for Cluster Scaling
1. **Alphabetical Bitmask Sharding (`shard_mask` `u32`) over Hash Modulo (`CRC32C % N`):**
   - Unlike vector databases that broadcast every query, La Roca's 256KB linked-leaf B+ Trees are engineered for high-speed prefix and range scans. Hashing keys via `CRC32C % N` would scatter `user:001` and `user:002` across different servers, forcing full-cluster fan-out on every prefix scan.
   - Instead, each node advertises a **27-bit `shard_mask`** (bits `0..25` for `a..z`, bit `26` for non-alpha) inside its 64-byte `"KVGR"` slot (`block 48 + node_id`), mapping 1:1 to La Roca's physical 64MB shard files. Prefix scans resolve within a single node, and startup recovery verifies that local WAL/shards match the node's assigned mask (**exit code 4** on split-brain misconfiguration).
2. **Zero-Blocking `307` Routing & `/meta` Topology over In-Core Scatter-Gather:**
   - Embedding an outbound TCP/HTTP client inside the storage engine to scatter-gather global scans introduces head-of-line blocking and socket starvation whenever a peer degrades.
   - Instead, La Roca keeps the storage core strictly non-blocking: every node reads peer slots `48..63` directly from L1-cached SHM (0 syscalls). Requests targeting a foreign shard receive an instant **`307 Temporary Redirect`** (`Location: http://<owner_ip>:<port>/keys/{k}`) routed to the healthiest online owner (`DRAINING` peers excluded; `PRESSURE` peers penalized; lowest `util_permille` selected).
   - For global key listings (`SCAN` across all shards), **`GET /meta`** exposes the live cluster map, node states (`online`, `pressure`, `draining`), key counts, and exact `shard_mask` ownership in microseconds. Smart clients—or the pure-Assembly **La Roca Edge Gateway**—query shard owners in parallel and trivially concatenate responses in alphabetical shard order without merge-sorting.

#### `"KVGR"` 64-Byte Grid Slot Layout (`Block 48 + node_id`)
Designed for binary alignment compatibility with the broader BlockMaker Grid ecosystem (`"LRG2"`):

| Offset | Size | Field | Semantics |
| :---: | :---: | :--- | :--- |
| `+0` | `4 B` | `magic` | `"KVGR"` (`0x5247564B` LE); stamped last after `sfence` to mark slot validity. |
| `+4` | `1 B` | `node_id` | `0..15` (`ROCK_NODE_ID`). |
| `+5` | `1 B` | `state_flags` | Bit 0 `ONLINE`, Bit 1 `DRAINING` (set on `SIGTERM`), Bit 2 `PRESSURE` (ring $\ge 90\%$). |
| `+6` | `2 B` | `http_port_be` | Advertised HTTP data-plane port (network byte order). |
| `+8` | `4 B` | `ipv4_be` | Advertised node IPv4 address (`ROCK_REDIRECT_IP`, network byte order). |
| `+12` | `4 B` | `shard_mask` | 27-bit ownership mask (`bit 0 = 'a' .. bit 25 = 'z'`, `bit 26 = misc`). |
| `+16` | `8 B` | `heartbeat_epoch_ms` | Monotonic millisecond timestamp; peers silent beyond `ROCK_GRID_STALE_MS` are evicted. |
| `+24` | `8 B` | `wal_committed_lsn` | Monotonic WAL transaction sequence counter for replication/audit visibility. |
| `+32` | `8 B` | `total_live_keys` | Aggregate key count across all owned shards on this node. |
| `+40` | `2 B` | `max_util_permille` | Peak Futex Ring / Shard capacity utilization (`0..1000`). |
| `+42` | `2 B` | `worker_count` | Active worker threads (`ROCK_WORKERS`). |
| `+44` | `20 B` | `reserved` | Zero-padded for future consensus/replication extensions. |

---

## 5. Engineering with an "Alien" Junior (The AI Methodology)

Building a production-ready database in pure x86_64 Assembly in 2026 is often considered a "lost art." **La Roca** was developed using a symbiotic methodology between a Senior Systems Architect and a high-reasoning AI agent. This approach allowed us to scale development speed without compromising the microscopic precision required for low-level engineering.

### 5.1 Modular Assembly & Context Isolation
To eliminate the "hallucinations" common in AI-generated code, we employed a **Modular Assembly** strategy. We treated the AI as a specialized Junior Engineer tasked with implementing atomic, strictly-defined modules.

- **Context Pinning:** Instead of asking for a "database," the Architect provided specific register maps, ABI sidecars, and syscall constraints. This restricted the search space to pure deterministic logic.
- **Instruction-Level Audit:** By isolating context, the Architect verified the logic of each module (instruction by instruction) before integration, ensuring no bloat or hidden overhead was introduced.

### 5.2 Test-Driven Assembly (TDA) & Validation
In the absence of a high-level compiler's safety nets, every module passes a gauntlet of automated simulations:
1. **The Behavioral Spec:** Exact input/output register invariants and C-harness unit suites for pure logic modules.
2. **Concurrency & Chaos Testing:** Multi-shard mixed read/write stress (`k6`), torn-read SHM simulations, and hostile frame fuzzing.
3. **Corruption Resilience:** WAL CRC32C and crash-recovery suites simulating sudden `SIGKILL` and disk bit-flips.

### 5.3 Human Oversight: The "Final Byte" Rule
While AI accelerates exploration and boilerplate generation, the **BlockMaker** philosophy mandates human architectural audit over the final binary:
- **Micro-Optimization:** Identifying where a `MOV` becomes a `XOR`, aligning hot loops to 64-byte boundaries, and placing memory fences (`sfence`/`lfence`) with surgical precision.
- **Strategic Security:** Verifying every syscall return path so that the engine's Spatial Safety remains uncompromised.

---

## 6. Future Horizons: The Production Roadmap

La Roca continues to evolve toward enterprise Day-2 readiness while defending its zero-libc core:

- **📡 `io_uring` & `SO_REUSEPORT` Multi-Core Scaling:** Asynchronous kernel I/O rings and multi-worker socket sharding + WAL Group Commit batching.
- **🛡️ Day-2 Lifecycle & Self-Healing:** Graceful `SIGTERM` draining (coordinated with Concrete Grid `DRAINING` flags), `/v1/health/live` & `/v1/health/ready` probes, and background WAL compaction.
- **📊 Native OpenTelemetry (OTLP & W3C Trace Context):** Zero-sidecar OTLP RED metric emission alongside `"KVM2"` SHM telemetry, plus `traceparent` propagation across distributed calls.
- **🔒 AES-NI & Pure-Assembly Edge Gateway:** Hardware-accelerated encryption at rest plus a companion Assembly gateway for TLS 1.3 / mTLS termination and parallel multi-shard `SCAN` aggregation.
- **🌍 AArch64 (ARM64) Native Port:** Bringing La Roca's bare-metal footprint to AWS Graviton, Ampere, and Edge silicon.

---

## 🛡️ Engineered by BlockMaker

**La Roca** is more than a storage engine; it is a statement against software bloat and a return to deterministic, instruction-level engineering.

- **Design & Architecture:** Fernando E. Mancuso & BlockMaker Engineering
- **Organization:** [BlockmakerCompany](https://github.com/BlockmakerCompany)
- **Release:** December 2026 | Architecture Spec v2.0 (Concrete Native)
- **Inquiries:** For industrial integration or low-level consulting, reach out via [GitHub Issues](https://github.com/BlockmakerCompany/la-roca-micro-kv/issues).

> *"If it requires a library, it doesn't belong in the core."*  
> — **The BlockMaker Manifesto**

---

## 🛡️ Lead Architect

**Fernando Ezequiel Mancuso** — *Systems Architect & Low-Level Specialist*  
[LinkedIn Profile](https://www.linkedin.com/in/fernando-ezequiel-mancuso-54a2737/)

> *"The distance between the metal and the code is where true efficiency lives."*  
> — **BlockMaker Philosophy**
