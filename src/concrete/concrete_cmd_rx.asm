; -----------------------------------------------------------------------------
; Module: src/concrete/concrete_cmd_rx.asm
; Project: La Roca Micro-KV
; Responsibility: "KVC2" command descriptor scanner (Story 2.1): 1ms timerfd
;                 poll, hardware CRC32C on descriptor + payload window, and the
;                 50-tick out-of-order mesh healing state machine.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

%define HEAL_TICKS 50

extern concrete_cfg
extern concrete_shm_base
extern concrete_read_block_stabilized
extern concrete_dispatch_cmd
extern concrete_mailbox_prepare
extern concrete_mailbox_commit
extern calculate_crc32c
extern get_shard_index
extern shard_mask_owns
extern rt_key_size

section .bss
    cmd_block      resb 64
    last_consumed  resq 1
    pending_req    resq 1
    pending_ticks  resd 1
    dp_timerfd     resq 1
    dp_timer_read  resq 1
    dp_itimerspec  resq 4
    dp_stack       resb 65536

section .text
    global concrete_dataplane_start
    global concrete_dataplane_thread
    global concrete_cmd_tick

; -----------------------------------------------------------------------------
; concrete_dataplane_start: spawns the KVC2 scanner thread when enabled.
; -----------------------------------------------------------------------------
concrete_dataplane_start:
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_DATA
    jz .ret
    cmp qword [concrete_shm_base], 0
    je .ret

    ; timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC)
    mov rax, 283
    mov rdi, 1
    mov rsi, 0x80000
    syscall
    test rax, rax
    js .ret
    mov [dp_timerfd], rax

    ; 1ms periodic tick
    mov qword [dp_itimerspec], 0
    mov qword [dp_itimerspec + 8], 1000000
    mov qword [dp_itimerspec + 16], 0
    mov qword [dp_itimerspec + 24], 1000000
    mov rax, 286
    mov rdi, [dp_timerfd]
    xor rsi, rsi
    lea rdx, [dp_itimerspec]
    xor r10, r10
    syscall

    mov rax, 56                    ; sys_clone
    mov rdi, 0x010F00
    lea rsi, [dp_stack + 65536]
    xor rdx, rdx
    xor r10, r10
    xor r8, r8
    syscall
    test rax, rax
    js .ret
    jz concrete_dataplane_thread
.ret:
    ret

; -----------------------------------------------------------------------------
; concrete_dataplane_thread: blocking read on the timerfd (dedicated thread, so
; a blocking read is equivalent to a non-blocking one plus idle spin, without
; burning CPU), then one scanner tick.
; -----------------------------------------------------------------------------
concrete_dataplane_thread:
.tick:
    mov rax, 0
    mov rdi, [dp_timerfd]
    lea rsi, [dp_timer_read]
    mov rdx, 8
    syscall
    cmp rax, 8
    jne .tick
    call concrete_cmd_tick
    jmp .tick

; -----------------------------------------------------------------------------
; concrete_cmd_tick: validate and execute/repair one KVC2 descriptor.
; Zero syscalls on duplicate/corrupt/foreign-target descriptors.
; -----------------------------------------------------------------------------
concrete_cmd_tick:
    push rbx
    push r12
    push r13
    push r14
    push r15

    lea rdi, [cmd_block]
    movzx rsi, byte [concrete_cfg + CFG_CMD_BLOCK]
    call concrete_read_block_stabilized

    ; magic
    cmp dword [cmd_block + KVC2_OFF_MAGIC], KVC2_MAGIC
    jne .ret
    ; req_id != 0 and not already consumed
    mov rbx, [cmd_block + KVC2_OFF_REQ_ID]
    test rbx, rbx
    jz .ret
    cmp rbx, [last_consumed]
    je .ret
    ; descriptor CRC32C over [+4..+63]
    lea rsi, [cmd_block + 4]
    mov rcx, 60
    call calculate_crc32c
    cmp eax, dword [cmd_block + KVC2_OFF_CRC]
    jne .ret

    movzx r12, byte [cmd_block + KVC2_OFF_OP]
    cmp r12, KVC2_OP_GET
    jb .ret
    cmp r12, KVC2_OP_SCAN
    ja .ret
    movzx r13, byte [cmd_block + KVC2_OFF_TARGET]
    movzx r14, word [cmd_block + KVC2_OFF_KEYLEN]
    movzx r15, word [cmd_block + KVC2_OFF_VALLEN]

    ; bounds: key 1..rt_key_size, SET value <= 1024, non-SET value == 0
    test r14, r14
    jz .ret
    cmp r14, [rt_key_size]
    ja .ret
    cmp r12, KVC2_OP_SET
    jne .non_set
    cmp r15, 1024
    ja .ret
    jmp .window
.non_set:
    test r15, r15
    jnz .ret
.window:
    movzx eax, byte [concrete_cfg + CFG_PAYLOAD_BLOCKS]
    shl rax, 6
    mov rcx, r14
    add rcx, r15
    cmp rcx, rax
    ja .ret

    ; target routing
    cmp r13, 0xFF
    je .auto_target
    cmp r13b, [concrete_cfg + CFG_NODE_ID]
    jne .ret
    jmp .target_ok
.auto_target:
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_GRID
    jz .target_ok
    mov rax, [concrete_shm_base]
    movzx rsi, byte [concrete_cfg + CFG_PAYLOAD_BASE]
    shl rsi, 6
    add rsi, rax
    call get_shard_index
    mov rdi, rax
    call shard_mask_owns
    test rax, rax
    jz .ret
.target_ok:

    ; payload CRC32C over key+value window
    mov rax, [concrete_shm_base]
    movzx rsi, byte [concrete_cfg + CFG_PAYLOAD_BASE]
    shl rsi, 6
    add rsi, rax
    mov rcx, r14
    add rcx, r15
    call calculate_crc32c
    cmp eax, dword [cmd_block + KVC2_OFF_PAYCRC]
    jne .payload_pending

    ; complete: consume and dispatch exactly once
    mov qword [pending_req], 0
    mov [last_consumed], rbx
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r14
    mov rcx, r15
    movzx r8, word [cmd_block + KVC2_OFF_SCANLIM]
    call concrete_dispatch_cmd
    jmp .ret

.payload_pending:
    cmp [pending_req], rbx
    jne .new_pending
    inc dword [pending_ticks]
    cmp dword [pending_ticks], HEAL_TICKS
    jb .ret
    ; Healing timeout: consume to prevent late ghost execution, answer 400.
    mov [last_consumed], rbx
    mov qword [pending_req], 0
    mov dword [pending_ticks], 0
    sub rsp, 1152
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    mov rcx, KVR2_BAD_REQUEST
    xor r8, r8
    call concrete_mailbox_prepare
    mov rdi, rsp
    call concrete_mailbox_commit
    add rsp, 1152
    jmp .ret
.new_pending:
    mov [pending_req], rbx
    mov dword [pending_ticks], 0

.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
