; -----------------------------------------------------------------------------
; Module: src/concrete/concrete_geom.asm
; Project: La Roca Micro-KV
; Responsibility: Zero-heap envp scanner for CONCRETE_*/ROCK_CONCRETE_* variables,
;                 HOSTNAME ordinal extraction and boot geometry validation.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern shard_mask_init          ; From grid/shard_mask.asm

section .data
    env_concrete_enabled db "ROCK_CONCRETE_ENABLED=", 0
    env_concrete_shm     db "CONCRETE_SHM=", 0
    env_concrete_port    db "CONCRETE_PORT=", 0
    env_telem_enabled    db "KV_CONCRETE_TELEMETRY_ENABLED=", 0
    env_telem_block      db "KV_CONCRETE_TELEMETRY_BLOCK=", 0
    env_data_enabled     db "KV_CONCRETE_DATA_ENABLED=", 0
    env_cmd_block        db "KV_CONCRETE_CMD_BLOCK=", 0
    env_payload_base     db "KV_CONCRETE_PAYLOAD_BASE=", 0
    env_payload_blocks   db "KV_CONCRETE_PAYLOAD_BLOCKS=", 0
    env_resp_base        db "KV_CONCRETE_RESP_BASE=", 0
    env_resp_blocks      db "KV_CONCRETE_RESP_BLOCKS=", 0
    env_nodes            db "KV_CONCRETE_NODES=", 0
    env_grid             db "ROCK_CONCRETE_GRID=", 0
    env_node_id          db "ROCK_NODE_ID=", 0
    env_hostname         db "HOSTNAME=", 0
    env_shard_mask       db "ROCK_SHARD_MASK=", 0
    env_shed             db "ROCK_HTTP_SHED_ON_FULL=", 0

    def_shm_path         db "/dev/shm/concrete.data", 0
    str_auto             db "auto", 0

    global http_shed_on_full
    http_shed_on_full    db 1     ; ROCK_HTTP_SHED_ON_FULL (default 1)

    msg_bad_hostname     db "ERROR: failed to derive ROCK_NODE_ID (0..15) from HOSTNAME", 0x0A
    msg_bad_hostname_l   equ $ - msg_bad_hostname
    msg_bad_config       db "ERROR: invalid CONCRETE configuration value", 0x0A
    msg_bad_config_l     equ $ - msg_bad_config
    msg_collision        db "ERROR: concrete block geometry collision", 0x0A
    msg_collision_l      equ $ - msg_collision
    msg_ceiling          db "ERROR: concrete block range exceeds allowed ceiling", 0x0A
    msg_ceiling_l        equ $ - msg_ceiling

section .bss
    alignb 64
    global concrete_cfg
    concrete_cfg  resb CFG_SIZE
    global concrete_envp
    concrete_envp resq 1

section .text
    global concrete_boot
    global concrete_env_get
    global concrete_parse_u64
    global concrete_hostname_node
    global concrete_fatal

; -----------------------------------------------------------------------------
; concrete_boot: parse envp, resolve node id, validate geometry.
; Input: RDI = envp array pointer. Never returns on fatal config errors.
; -----------------------------------------------------------------------------
concrete_boot:
    push rbx
    push r12
    push r13
    mov [concrete_envp], rdi

    ; HTTP load shedding is not Concrete-specific; parse it unconditionally.
    lea rdi, [env_shed]
    mov rsi, 1
    call concrete_env_bool
    mov [http_shed_on_full], al

    ; --- ROCK_CONCRETE_ENABLED (default 0) ---
    lea rdi, [env_concrete_enabled]
    xor rsi, rsi
    call concrete_env_bool
    test rax, rax
    jz .disabled

    mov qword [concrete_cfg + CFG_FLAGS], CFG_F_ENABLED

    ; --- CONCRETE_SHM path (pointer from envp, default literal) ---
    lea rdi, [env_concrete_shm]
    call concrete_env_get
    test rax, rax
    jnz .have_shm
    lea rax, [def_shm_path]
.have_shm:
    mov [concrete_cfg + CFG_SHM_PATH], rax

    ; --- CONCRETE_PORT (1..65534) ---
    lea rdi, [env_concrete_port]
    mov rsi, 9090
    mov rdx, 65534
    call concrete_env_num
    test rax, rax
    jz .bad_config
    mov [concrete_cfg + CFG_PORT], ax

    ; wakeup port = htons(port + 1) for the UDP poke target
    inc ax
    xchg al, ah
    mov [concrete_cfg + CFG_WAKEUP_PORT_BE], ax

    ; --- ROCK_CONCRETE_GRID (default 0) ---
    lea rdi, [env_grid]
    xor rsi, rsi
    call concrete_env_bool
    test rax, rax
    jz .grid_done
    or qword [concrete_cfg + CFG_FLAGS], CFG_F_GRID
.grid_done:

    ; --- ROCK_NODE_ID (0..15 | "auto"; auto when unset and GRID=1) ---
    lea rdi, [env_node_id]
    call concrete_env_get
    test rax, rax
    jz .node_unset
    cmp dword [rax], 0x6F747561      ; "auto"
    jne .node_auto_check_done
    cmp byte [rax + 4], 0
    je .node_auto
.node_auto_check_done:
    mov rdi, rax
    mov rsi, 15
    call concrete_parse_u64
    cmp rax, -1
    je .bad_config
    mov [concrete_cfg + CFG_NODE_ID], al
    jmp .node_done
.node_unset:
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_GRID
    jz .node_zero
.node_auto:
    lea rdi, [env_hostname]
    call concrete_env_get
    test rax, rax
    jz .bad_hostname
    mov rdi, rax
    call concrete_hostname_node
    cmp rax, -1
    je .bad_hostname
    mov [concrete_cfg + CFG_NODE_ID], al
    jmp .node_done
.node_zero:
    mov byte [concrete_cfg + CFG_NODE_ID], 0
.node_done:

    ; --- Telemetry: KV_CONCRETE_TELEMETRY_ENABLED / _BLOCK ---
    lea rdi, [env_telem_enabled]
    xor rsi, rsi
    call concrete_env_bool
    test rax, rax
    jz .telem_done
    or qword [concrete_cfg + CFG_FLAGS], CFG_F_TELEMETRY
.telem_done:
    lea rdi, [env_telem_block]
    mov rsi, 1
    mov rdx, 63
    call concrete_env_num
    mov [concrete_cfg + CFG_TELEM_BLOCK], al

    ; --- Data plane: KV_CONCRETE_DATA_ENABLED and block geometry ---
    lea rdi, [env_data_enabled]
    xor rsi, rsi
    call concrete_env_bool
    test rax, rax
    jz .data_done
    or qword [concrete_cfg + CFG_FLAGS], CFG_F_DATA
.data_done:
    lea rdi, [env_cmd_block]
    mov rsi, 2
    mov rdx, 63
    call concrete_env_num
    mov [concrete_cfg + CFG_CMD_BLOCK], al

    lea rdi, [env_payload_base]
    mov rsi, 3
    mov rdx, 63
    call concrete_env_num
    mov [concrete_cfg + CFG_PAYLOAD_BASE], al

    lea rdi, [env_payload_blocks]
    mov rsi, 18
    mov rdx, 64
    call concrete_env_num
    mov [concrete_cfg + CFG_PAYLOAD_BLOCKS], al

    lea rdi, [env_resp_base]
    mov rsi, 21
    mov rdx, 63
    call concrete_env_num
    mov [concrete_cfg + CFG_RESP_BASE], al

    lea rdi, [env_resp_blocks]
    mov rsi, 1
    mov rdx, 18
    call concrete_env_num
    mov [concrete_cfg + CFG_RESP_BLOCKS], al

    lea rdi, [env_nodes]
    mov rsi, 1
    mov rdx, 16
    call concrete_env_num
    mov [concrete_cfg + CFG_NODES], al

    ; Shard mask last: "auto" / "m0|m1|..." need node_id and node count.
    call shard_mask_init

    ; Grid requires a node id in 0..15 (already bounded by the parser).
    call concrete_validate_geometry
    jmp .done

.disabled:
    ; Strict opt-in: no geometry checks, no Concrete syscalls later.
    ; The ownership mask still guards WAL/shard recovery (split-brain).
    call shard_mask_init
    mov qword [concrete_cfg + CFG_APP_MASK], 0
.done:
    pop r13
    pop r12
    pop rbx
    ret

.bad_hostname:
    lea rdi, [msg_bad_hostname]
    mov rsi, msg_bad_hostname_l
    mov rdx, 1
    jmp concrete_fatal

.bad_config:
    lea rdi, [msg_bad_config]
    mov rsi, msg_bad_config_l
    mov rdx, 1
    jmp concrete_fatal

; -----------------------------------------------------------------------------
; concrete_validate_geometry: 64-bit occupancy bitmask disjointness check.
; Exits 5 on collision or ceiling breach; fills CFG_APP_MASK otherwise.
; Clobbers RAX, RBX, RCX, RDX, RDI, RSI, R8, R12.
; -----------------------------------------------------------------------------
concrete_validate_geometry:
    mov r12, 1                      ; Block 0 is always locked
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_GRID
    jz .no_grid_reserve
    mov rax, 0xFFFF000000000000      ; Grid reserves blocks 48..63
    or r12, rax
.no_grid_reserve:
    mov r8, 64                      ; ceiling+1 (exclusive)
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_GRID
    jz .ceiling_ready
    mov r8, 48
.ceiling_ready:

    ; Telemetry block
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_TELEMETRY
    jz .skip_telem
    movzx rdi, byte [concrete_cfg + CFG_TELEM_BLOCK]
    mov rsi, 1
    mov rdx, r8
    call concrete_range_mask
    call concrete_claim
.skip_telem:

    ; Data plane ranges
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_DATA
    jz .skip_data
    movzx rdi, byte [concrete_cfg + CFG_CMD_BLOCK]
    mov rsi, 1
    mov rdx, r8
    call concrete_range_mask
    call concrete_claim

    movzx rdi, byte [concrete_cfg + CFG_PAYLOAD_BASE]
    movzx rsi, byte [concrete_cfg + CFG_PAYLOAD_BLOCKS]
    mov rdx, r8
    call concrete_range_mask
    call concrete_claim

    movzx rdi, byte [concrete_cfg + CFG_RESP_BASE]
    movzx rsi, byte [concrete_cfg + CFG_RESP_BLOCKS]
    movzx rcx, byte [concrete_cfg + CFG_NODES]
    imul rsi, rcx
    mov rdx, r8
    call concrete_range_mask
    call concrete_claim
.skip_data:

    ; APP_MASK = everything not claimed, minus block 0
    mov rax, r12
    not rax
    and rax, 0xFFFFFFFFFFFFFFFE
    mov [concrete_cfg + CFG_APP_MASK], rax
    ret

; Helper: RAX = range mask for [RDI, RDI+RSI), ceiling exclusive RDX.
concrete_range_mask:
    cmp rdi, 64
    jae .ceiling
    test rsi, rsi
    jz .ceiling
    mov rax, rdi
    add rax, rsi
    cmp rax, rdx
    ja .ceiling
    mov rcx, rsi
    mov rax, 1
    shl rax, cl
    dec rax
    mov rcx, rdi
    shl rax, cl
    ret
.ceiling:
    lea rdi, [msg_ceiling]
    mov rsi, msg_ceiling_l
    mov rdx, 5
    jmp concrete_fatal

; Helper: claim RAX into R12, exiting 5 on overlap.
concrete_claim:
    test r12, rax
    jnz .collision
    or r12, rax
    ret
.collision:
    lea rdi, [msg_collision]
    mov rsi, msg_collision_l
    mov rdx, 5
    jmp concrete_fatal

; -----------------------------------------------------------------------------
; concrete_env_bool: RDI = name, RSI = default. Returns RAX = 0|1 (exit 1 on junk).
; -----------------------------------------------------------------------------
concrete_env_bool:
    push rbx
    mov rbx, rsi
    call concrete_env_get
    test rax, rax
    jz .default
    cmp byte [rax], '0'
    je .zero
    cmp byte [rax], '1'
    jne .bad
    cmp byte [rax + 1], 0
    jne .bad
    mov rax, 1
    pop rbx
    ret
.zero:
    cmp byte [rax + 1], 0
    jne .bad
    xor rax, rax
    pop rbx
    ret
.default:
    mov rax, rbx
    pop rbx
    ret
.bad:
    lea rdi, [msg_bad_config]
    mov rsi, msg_bad_config_l
    mov rdx, 1
    jmp concrete_fatal

; -----------------------------------------------------------------------------
; concrete_env_num: RDI = name, RSI = default, RDX = max.
; Returns RAX = parsed value (exit 1 on malformed / out of range).
; -----------------------------------------------------------------------------
concrete_env_num:
    push rbx
    push r12
    mov rbx, rsi
    mov r12, rdx
    call concrete_env_get
    test rax, rax
    jz .default
    mov rdi, rax
    mov rsi, r12
    call concrete_parse_u64
    cmp rax, -1
    je .bad
.done:
    pop r12
    pop rbx
    ret
.default:
    mov rax, rbx
    jmp .done
.bad:
    lea rdi, [msg_bad_config]
    mov rsi, msg_bad_config_l
    mov rdx, 1
    jmp concrete_fatal

; -----------------------------------------------------------------------------
; concrete_env_get: RDI = NUL-terminated "NAME=". Returns RAX = value pointer or 0.
; Preserves RDI. Clobbers RAX, RCX, RDX, RSI, R8.
; -----------------------------------------------------------------------------
concrete_env_get:
    mov rdx, [concrete_envp]
    test rdx, rdx
    jz .notfound
    push rdi
.next:
    mov rsi, [rdx]
    test rsi, rsi
    jz .pop_notfound
    mov rdi, [rsp]
    mov r8, rsi
.cmp:
    mov al, [rdi]
    test al, al
    jz .matched
    cmp al, [r8]
    jne .skip
    inc rdi
    inc r8
    jmp .cmp
.matched:
    mov rax, r8
    pop rdi
    ret
.skip:
    add rdx, 8
    jmp .next
.pop_notfound:
    pop rdi
.notfound:
    xor rax, rax
    ret

; -----------------------------------------------------------------------------
; concrete_parse_u64: RDI = string, RSI = max inclusive.
; Returns RAX = value, or -1 on empty/negative/overflow/trailing junk/out of range.
; -----------------------------------------------------------------------------
concrete_parse_u64:
    mov rsi, rsi                    ; max stays in RSI
    xor rax, rax
    xor rcx, rcx
.loop:
    movzx r8, byte [rdi]
    test r8, r8
    jz .end
    cmp r8, '0'
    jb .bad
    cmp r8, '9'
    ja .bad
    imul rax, rax, 10
    jo .bad
    sub r8, '0'
    add rax, r8
    jc .bad
    cmp rax, rsi
    ja .bad
    inc rdi
    inc rcx
    jmp .loop
.end:
    test rcx, rcx
    jz .bad
    ret
.bad:
    mov rax, -1
    ret

; -----------------------------------------------------------------------------
; concrete_hostname_node: RDI = HOSTNAME value.
; Returns RAX = trailing ordinal 0..15 or -1 (missing, no '-', non-digit, > 15, "01").
; -----------------------------------------------------------------------------
concrete_hostname_node:
    xor r8, r8                      ; r8 = pointer after the LAST '-'
    mov rsi, rdi
.scan:
    mov al, [rsi]
    test al, al
    jz .scan_done
    cmp al, '-'
    jne .next
    lea r8, [rsi + 1]
.next:
    inc rsi
    jmp .scan
.scan_done:
    test r8, r8
    jz .fail
    cmp byte [r8], 0
    je .fail
    movzx eax, byte [r8]
    cmp al, '0'
    jb .fail
    cmp al, '9'
    ja .fail
    sub eax, '0'
    movzx ecx, byte [r8 + 1]
    test cl, cl
    jz .check
    ; two digits: reject leading zero and anything after the second digit
    cmp cl, '0'
    jb .fail
    cmp cl, '9'
    ja .fail
    test eax, eax
    jz .fail
    imul eax, eax, 10
    sub ecx, '0'
    add eax, ecx
    cmp byte [r8 + 2], 0
    jne .fail
.check:
    cmp eax, 15
    ja .fail
    ret
.fail:
    mov rax, -1
    ret

; -----------------------------------------------------------------------------
; concrete_fatal: RDI = message, RSI = length, RDX = exit code. Does not return.
; -----------------------------------------------------------------------------
concrete_fatal:
    push rdx
    mov rax, 1                      ; sys_write
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, 2                      ; stderr
    syscall
    pop rdi
    mov rax, 60                     ; sys_exit
    syscall
