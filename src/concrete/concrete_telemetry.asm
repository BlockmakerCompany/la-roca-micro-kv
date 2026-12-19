; -----------------------------------------------------------------------------
; Module: src/concrete/concrete_telemetry.asm
; Project: La Roca Micro-KV
; Responsibility: Lock-free "KVM2" RED telemetry producer (Story 1.4):
;                 timerfd-driven 64-byte snapshot with hardware CRC32C.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern concrete_cfg
extern concrete_shm_base
extern concrete_publish_block
extern concrete_env_get
extern concrete_parse_u64
extern concrete_fatal
extern calculate_crc32c
extern db_ptrs
extern queue_head, queue_tail

section .data
    env_telem_ms db "KV_CONCRETE_TELEMETRY_MS=", 0
    msg_telem_ms db "ERROR: invalid KV_CONCRETE_TELEMETRY_MS", 0x0A
    msg_telem_ms_l equ $ - msg_telem_ms
    def_telem_ms dq 100

section .bss
    global kvm2_active
    global kvm2_http_total, kvm2_shm_ops, kvm2_err_4xx, kvm2_err_5xx, kvm2_wal_lsn
    kvm2_active    resb 1
    kvm2_http_total resq 1
    kvm2_shm_ops   resq 1
    kvm2_err_4xx   resq 1
    kvm2_err_5xx   resq 1
    kvm2_wal_lsn   resq 1

    kvm2_buf       resb 64
    telem_stack    resb 65536
    timer_ts       resq 2          ; read() target
    boot_ts        resq 2
    now_ts         resq 2
    itimerspec     resq 4
    timerfd        resq 1

section .text
    global concrete_telemetry_start
    global concrete_telemetry_thread

; -----------------------------------------------------------------------------
; concrete_telemetry_start: spawns the KVM2 producer thread when enabled.
; Called from main after SHM init. No-op otherwise.
; -----------------------------------------------------------------------------
concrete_telemetry_start:
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_TELEMETRY
    jz .ret
    cmp qword [concrete_shm_base], 0
    je .ret

    ; boot timestamp (CLOCK_MONOTONIC)
    mov rax, 228
    mov rdi, 1
    lea rsi, [boot_ts]
    syscall

    ; cadence in ms (default 100)
    lea rdi, [env_telem_ms]
    call concrete_env_get
    test rax, rax
    jz .default_ms
    mov rdi, rax
    mov rsi, 60000
    call concrete_parse_u64
    cmp rax, -1
    je .bad_ms
    jmp .have_ms
.default_ms:
    mov rax, [def_telem_ms]
.have_ms:
    mov r8, rax

    ; itimerspec = { interval, value } both = ms
    mov rcx, 1000
    xor rdx, rdx
    div rcx                        ; rax = sec, rdx = ms remainder
    imul rdx, rdx, 1000000          ; nsec
    mov [itimerspec], rax
    mov [itimerspec + 8], rdx
    mov [itimerspec + 16], rax
    mov [itimerspec + 24], rdx

    ; timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC)
    mov rax, 283
    mov rdi, 1
    mov rsi, 0x80000
    syscall
    test rax, rax
    js .ret
    mov [timerfd], rax

    ; timerfd_settime(fd, 0, &itimerspec, NULL)
    mov rax, 286
    mov rdi, [timerfd]
    xor rsi, rsi
    lea rdx, [itimerspec]
    xor r10, r10
    syscall

    mov byte [kvm2_active], 1

    ; spawn producer thread
    mov rax, 56                    ; sys_clone
    mov rdi, 0x010F00              ; VM|FS|FILES|SIGHAND|THREAD
    lea rsi, [telem_stack + 65536]
    xor rdx, rdx
    xor r10, r10
    xor r8, r8
    syscall
    test rax, rax
    js .ret
    jz concrete_telemetry_thread
.ret:
    ret
.bad_ms:
    lea rdi, [msg_telem_ms]
    mov rsi, msg_telem_ms_l
    mov rdx, 1
    jmp concrete_fatal

; -----------------------------------------------------------------------------
; concrete_telemetry_thread: blocks on timerfd ticks, then publishes KVM2.
; -----------------------------------------------------------------------------
concrete_telemetry_thread:
.tick:
    mov rax, 0                     ; read(timerfd, &expirations, 8)
    mov rdi, [timerfd]
    lea rsi, [timer_ts]
    mov rdx, 8
    syscall
    cmp rax, 8
    jne .tick
    call concrete_publish_telemetry
    jmp .tick

; -----------------------------------------------------------------------------
; concrete_publish_telemetry: assembles and publishes the KVM2 block.
; Single producer (telemetry thread) -> no locking needed on kvm2_buf.
; -----------------------------------------------------------------------------
concrete_publish_telemetry:
    push rbx
    push r12
    push r13
    cld

    ; --- epoch_ms / uptime ---
    mov rax, 228
    mov rdi, 1
    lea rsi, [now_ts]
    syscall
    ; epoch_ms = tv_sec*1000 + tv_nsec/1_000_000
    mov rax, [now_ts]
    imul rax, rax, 1000
    mov r13, rax
    mov rax, [now_ts + 8]
    xor edx, edx
    mov rcx, 1000000
    div rcx
    add r13, rax

    ; --- total live keys + max shard utilization ---
    xor rbx, rbx                  ; key accumulator
    xor r12, r12                  ; max util permille
    xor rcx, rcx                  ; shard index
.shard_loop:
    cmp rcx, 27
    je .shard_done
    mov r8, [db_ptrs + rcx*8]
    test r8, r8
    jz .shard_next
    add rbx, [r8]
    mov rax, [r8 + 24]            ; bump pointer
    sub rax, 256
    xor edx, edx
    mov r9, 1000
    mul r9
    xor edx, edx
    mov r9, SHARD_SIZE
    sub r9, 256
    div r9
    cmp rax, 1000
    jbe .util_ok
    mov rax, 1000
.util_ok:
    cmp rax, r12
    jbe .shard_next
    mov r12, rax
.shard_next:
    inc rcx
    jmp .shard_loop
.shard_done:

    ; --- zero + fill the 64-byte block ---
    lea rdi, [kvm2_buf]
    xor eax, eax
    mov rcx, 8
    rep stosq

    lea rdi, [kvm2_buf]
    mov rax, r13
    mov [rdi + KVM2_OFF_EPOCH], rax
    mov rax, [kvm2_http_total]
    mov [rdi + KVM2_OFF_HTTP], rax
    mov rax, [kvm2_shm_ops]
    mov [rdi + KVM2_OFF_SHM_OPS], rax
    mov eax, [kvm2_err_4xx]
    mov [rdi + KVM2_OFF_ERR4XX], eax
    mov eax, [kvm2_err_5xx]
    mov [rdi + KVM2_OFF_ERR5XX], eax
    mov rax, [kvm2_wal_lsn]
    mov [rdi + KVM2_OFF_WAL_LSN], rax
    mov [rdi + KVM2_OFF_KEYS], rbx

    ; ring depth = tail - head (0..16 spec range, clamp to u16)
    mov rax, [queue_tail]
    sub rax, [queue_head]
    jns .ring_ok
    xor rax, rax
.ring_ok:
    cmp rax, 0xFFFF
    jbe .ring_store
    mov rax, 0xFFFF
.ring_store:
    mov [rdi + KVM2_OFF_RING], ax
    mov [rdi + KVM2_OFF_UTIL], r12w

    ; uptime in seconds
    mov rax, [now_ts]
    sub rax, [boot_ts]
    mov [rdi + KVM2_OFF_UPTIME], eax

    ; --- hardware CRC32C over [+8..+63] ---
    lea rsi, [kvm2_buf + 8]
    mov rcx, 56
    call calculate_crc32c
    mov [kvm2_buf + KVM2_OFF_CRC], eax
    sfence
    mov dword [kvm2_buf + KVM2_OFF_MAGIC], KVM2_MAGIC

    ; --- copy into the SHM block and publish ---
    mov rax, [concrete_shm_base]
    movzx rdx, byte [concrete_cfg + CFG_TELEM_BLOCK]
    shl rdx, 6
    add rax, rdx
    lea rsi, [kvm2_buf]
    mov rdi, rax
    mov rcx, 8
    rep movsq

    movzx rdi, byte [concrete_cfg + CFG_TELEM_BLOCK]
    call concrete_publish_block

    pop r13
    pop r12
    pop rbx
    ret
