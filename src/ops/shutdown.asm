; -----------------------------------------------------------------------------
; Module: src/ops/shutdown.asm
; Project: La Roca Micro-KV
; Responsibility: Coordinated graceful shutdown (Story 4.1) and lifecycle
;                 state for Kubernetes probes (Story 4.2).
;                 SIGTERM/SIGINT are blocked process-wide and consumed through
;                 signalfd4 by a dedicated monitor thread, so every server
;                 thread inherits the mask and no async handler races.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern wal_fd
extern queue_head, queue_tail
extern flush_all_shards_sync
extern grid_enabled
extern grid_mark_draining
extern concrete_env_get
extern concrete_parse_u64

%define SYS_RT_SIGPROCMASK 14
%define SIG_BLOCK          0
%define SIGINT_BIT         0x00000002
%define SIGTERM_BIT        0x00004000
%define SIGSET_SIZE        8

section .data
    env_drain_ms db "ROCK_DRAIN_GRACE_MS=", 0
    def_drain_ms dq 250

section .bss
    global shutdown_requested, boot_ready
    shutdown_requested resb 1
    boot_ready         resb 1
    shutdown_sigset    resq 1
    shutdown_signalfd  resq 1
    shutdown_siginfo   resb 128
    shutdown_stack     resb 65536
    sleep_ts           resq 2

section .text
    global shutdown_init
    global shutdown_spawn_monitor
    global shutdown_mark_ready
    global sleep_ms

; -----------------------------------------------------------------------------
; shutdown_init: block SIGTERM/SIGINT for the whole process and open signalfd4.
; Must run before any thread is created.
; -----------------------------------------------------------------------------
shutdown_init:
    mov qword [shutdown_sigset], SIGTERM_BIT | SIGINT_BIT
    mov rax, SYS_RT_SIGPROCMASK
    mov rdi, SIG_BLOCK
    lea rsi, [shutdown_sigset]
    xor rdx, rdx
    mov r10, SIGSET_SIZE
    syscall

    mov rax, 289                   ; signalfd4(-1, &set, 8, SFD_CLOEXEC)
    mov rdi, -1
    lea rsi, [shutdown_sigset]
    mov rdx, SIGSET_SIZE
    mov r10, 0x80000
    syscall
    mov [shutdown_signalfd], rax
    ret

; -----------------------------------------------------------------------------
; shutdown_spawn_monitor: clone the drain/teardown thread.
; -----------------------------------------------------------------------------
shutdown_spawn_monitor:
    mov rax, 56
    mov rdi, 0x010F00
    lea rsi, [shutdown_stack + 65536]
    xor rdx, rdx
    xor r10, r10
    xor r8, r8
    syscall
    test rax, rax
    js .ret
    jz shutdown_monitor
.ret:
    ret

; -----------------------------------------------------------------------------
; shutdown_mark_ready: sets boot_ready; readiness drops again on SIGTERM.
; -----------------------------------------------------------------------------
shutdown_mark_ready:
    mov byte [boot_ready], 1
    ret

; -----------------------------------------------------------------------------
; sleep_ms: RDI = milliseconds. Uses nanosleep; interrupted sleeps return early.
; -----------------------------------------------------------------------------
sleep_ms:
    mov rax, rdi
    xor rdx, rdx
    mov rcx, 1000
    div rcx                        ; rax = sec, rdx = ms remainder
    imul rdx, rdx, 1000000
    mov [sleep_ts], rax
    mov [sleep_ts + 8], rdx
    mov rax, 35                    ; sys_nanosleep
    lea rdi, [sleep_ts]
    xor rsi, rsi
    syscall
    ret

; -----------------------------------------------------------------------------
; shutdown_monitor: waits for SIGTERM/SIGINT, then drains and exits 0.
;   1. advertise DRAINING to the grid and honor the grace window
;   2. wait for the writer ring to drain
;   3. synchronous shard flush + WAL fdatasync
;   4. exit_group(0)
; -----------------------------------------------------------------------------
shutdown_monitor:
    mov rax, 0                     ; sys_read(signalfd)
    mov rdi, [shutdown_signalfd]
    lea rsi, [shutdown_siginfo]
    mov rdx, 128
    syscall
    cmp rax, 128
    jne shutdown_monitor

    mov byte [shutdown_requested], 1

    ; --- 1. Grid drain advertisement + grace window ---
    cmp byte [grid_enabled], 0
    je .parse_grace
    call grid_mark_draining
.parse_grace:
    lea rdi, [env_drain_ms]
    call concrete_env_get
    test rax, rax
    jz .default_grace
    mov rdi, rax
    mov rsi, 10000
    call concrete_parse_u64
    cmp rax, -1
    je .default_grace
    jmp .sleep_grace
.default_grace:
    mov rax, [def_drain_ms]
.sleep_grace:
    mov rdi, rax
    call sleep_ms

    ; --- 2. Drain the Futex Writer Ring (bounded) ---
    xor r12, r12
.wait_ring:
    mov rax, [queue_tail]
    sub rax, [queue_head]
    jz .ring_empty
    inc r12
    cmp r12, 2000
    jae .ring_empty
    mov rdi, 1
    call sleep_ms
    jmp .wait_ring
.ring_empty:

    ; --- 3. Durable flush: shards MS_SYNC + WAL fdatasync ---
    call flush_all_shards_sync
    mov rax, 75                    ; sys_fdatasync
    mov rdi, [wal_fd]
    syscall

    ; --- 4. Clean exit ---
    mov rax, 231                   ; sys_exit_group
    xor rdi, rdi
    syscall
