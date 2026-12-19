; -----------------------------------------------------------------------------
; Module: src/include/concrete.inc
; Project: La Roca Micro-KV
; Responsibility: Shared ABI for the Concrete SHM bridge (blocks, config, KVM2/KVC2/KVR2/KVGR).
; -----------------------------------------------------------------------------
%ifndef CONCRETE_INC
%define CONCRETE_INC

; --- Slab geometry ---
%define CONCRETE_BLOCK_SIZE  64
%define CONCRETE_SLAB_SIZE   4096
%define CONCRETE_BLOCKS      64
%define CONCRETE_OFFSET_DIRTY 8      ; qword dirty bitmap at shm_base + 8

; --- concrete_cfg layout (64 bytes) ---
%define CFG_FLAGS          0    ; qword: CFG_F_* bits
%define CFG_SHM_PATH       8    ; qword: pointer to CONCRETE_SHM string in envp
%define CFG_APP_MASK       16   ; qword: blocks writable by the HTTP app bridge
%define CFG_PORT           24   ; word: CONCRETE_PORT (host order)
%define CFG_NODE_ID        26   ; byte: 0..15
%define CFG_SHARD_MASK     28   ; dword: 27-bit alphabetical ownership mask
%define CFG_TELEM_BLOCK    32
%define CFG_CMD_BLOCK      33
%define CFG_PAYLOAD_BASE   34
%define CFG_PAYLOAD_BLOCKS 35
%define CFG_RESP_BASE      36
%define CFG_RESP_BLOCKS    37
%define CFG_NODES          38
%define CFG_WAKEUP_PORT_BE 40   ; word: htons(CONCRETE_PORT + 1)
%define CFG_SIZE           64

%define CFG_F_ENABLED      1
%define CFG_F_TELEMETRY    2
%define CFG_F_DATA         4
%define CFG_F_GRID         8

; --- KVM2 telemetry block (64 B) ---
%define KVM2_MAGIC         0x324D564B  ; "KVM2" LE
%define KVM2_OFF_MAGIC     0
%define KVM2_OFF_CRC       4
%define KVM2_OFF_EPOCH     8
%define KVM2_OFF_HTTP      16
%define KVM2_OFF_SHM_OPS   24
%define KVM2_OFF_ERR4XX    32
%define KVM2_OFF_ERR5XX    36
%define KVM2_OFF_WAL_LSN   40
%define KVM2_OFF_KEYS      48
%define KVM2_OFF_RING      56
%define KVM2_OFF_UTIL      58
%define KVM2_OFF_UPTIME    60

; --- KVC2 command descriptor (64 B) ---
%define KVC2_MAGIC         0x3243564B  ; "KVC2" LE
%define KVC2_OFF_CRC       0
%define KVC2_OFF_MAGIC     4
%define KVC2_OFF_REQ_ID    8
%define KVC2_OFF_OP        16
%define KVC2_OFF_TARGET    17
%define KVC2_OFF_KEYLEN    18
%define KVC2_OFF_VALLEN    20
%define KVC2_OFF_SCANLIM   22
%define KVC2_OFF_PAYCRC    24

%define KVC2_OP_GET        1
%define KVC2_OP_SET        2
%define KVC2_OP_DEL        3
%define KVC2_OP_SCAN       4

; --- KVR2 response header (16 B) ---
%define KVR2_OFF_CRC       0
%define KVR2_OFF_STATUS    4
%define KVR2_OFF_NODE      5
%define KVR2_OFF_OP        6
%define KVR2_OFF_ITEMS     7
%define KVR2_OFF_REQ_ID    8

%define KVR2_OK            0
%define KVR2_NOT_FOUND     1
%define KVR2_BAD_REQUEST   2
%define KVR2_BACKPRESSURE  3
%define KVR2_TRUNCATED     5
%define KVR2_STORAGE_FULL  6

; --- KVGR grid slot (64 B) ---
%define KVGR_MAGIC         0x5247564B  ; "KVGR" LE
%define KVGR_OFF_MAGIC     0
%define KVGR_OFF_NODE      4
%define KVGR_OFF_STATE     5
%define KVGR_OFF_PORT_BE   6
%define KVGR_OFF_IPV4_BE   8
%define KVGR_OFF_SHARD     12
%define KVGR_OFF_HB_MS     16
%define KVGR_OFF_LSN       24
%define KVGR_OFF_KEYS      32
%define KVGR_OFF_UTIL      40
%define KVGR_OFF_WORKERS   42

%define KVGR_STATE_ONLINE   1
%define KVGR_STATE_DRAINING 2
%define KVGR_STATE_PRESSURE 4

; --- Job origin tags (worker ring) ---
%define JOB_SRC_HTTP       0
%define JOB_SRC_CONCRETE   1

; --- Telemetry counters (defined in concrete_telemetry.asm) ---
%macro TELEM_INC 1
    cmp byte [kvm2_active], 0
    je %%skip
    lock inc qword [%1]
%%skip:
%endmacro

%endif
