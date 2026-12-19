; -----------------------------------------------------------------------------
; Module: src/concrete/grid/grid_slot.asm
; Project: La Roca Micro-KV
; Responsibility: "KVGR" slot telemetry producer and stale-peer eviction
;                 (Story 3.1), plus the shared live-peer table used by routing.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern concrete_cfg
extern concrete_shm_base
extern concrete_publish_block
extern concrete_read_block_stabilized
extern concrete_env_get
extern concrete_parse_u64
extern concrete_fatal
extern rt_port
extern db_ptrs
extern kvm2_wal_lsn

section .data
    env_grid_ms  db "ROCK_CONCRETE_GRID_MS=", 0
    env_stale_ms db "ROCK_GRID_STALE_MS=", 0
    env_redirect db "ROCK_REDIRECT_IP=", 0
    msg_bad_ip   db "ERROR: invalid ROCK_REDIRECT_IP", 0x0A
    msg_bad_ip_l equ $ - msg_bad_ip
    def_redirect db "127.0.0.1", 0

section .bss
    global grid_enabled, grid_draining, grid_self_state, grid_self_util
    global grid_peers_alive, grid_peers_state, grid_peers_shard
    global grid_peers_ip, grid_peers_port, grid_peers_util
    global grid_peers_hb, grid_peers_seen
    global grid_peers_keys, grid_peers_lsn
    global grid_stale_ms, grid_tick_ms

    grid_enabled     resb 1
    grid_draining    resb 1
    grid_self_state  resb 1
    grid_self_util   resw 1
    grid_peers_alive resb 16
    grid_peers_state resb 16
    grid_peers_shard resd 16
    grid_peers_ip    resd 16
    grid_peers_port  resw 16
    grid_peers_util  resw 16
    grid_peers_hb    resq 16
    grid_peers_seen  resq 16
    grid_peers_keys  resq 16
    grid_peers_lsn   resq 16

    grid_stale_ms    resq 1
    grid_tick_ms     resq 1
    grid_redirect_ip resd 1

    kvgr_buf         resb 64
    peer_buf         resb 64
    grid_now_ms      resq 1
    grid_timerfd     resq 1
    grid_timer_read  resq 1
    grid_itimerspec  resq 4
    grid_stack       resb 65536

section .text
    global grid_start
    global grid_thread
    global grid_publish_self
    global grid_scan_peers
    global grid_mark_draining
    global grid_parse_ipv4
    global grid_util_permille
    global monotonic_ms

; -----------------------------------------------------------------------------
; grid_start: parse tunables and spawn the KVGR publisher thread.
; -----------------------------------------------------------------------------
grid_start:
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_GRID
    jz .ret
    cmp qword [concrete_shm_base], 0
    je .ret
    mov byte [grid_enabled], 1
    mov byte [grid_self_state], KVGR_STATE_ONLINE

    lea rdi, [env_grid_ms]
    mov rsi, 50
    mov rdx, 1000
    call concrete_env_num_safe
    mov [grid_tick_ms], rax

    lea rdi, [env_stale_ms]
    mov rsi, 5000
    mov rdx, 600000
    call concrete_env_num_safe
    mov [grid_stale_ms], rax

    lea rdi, [env_redirect]
    call concrete_env_get
    test rax, rax
    jnz .have_ip
    lea rax, [def_redirect]
.have_ip:
    mov rdi, rax
    call grid_parse_ipv4
    cmp eax, -1
    je .bad_ip
    mov [grid_redirect_ip], eax

    ; timerfd: periodic grid tick
    mov rax, 283
    mov rdi, 1
    mov rsi, 0x80000
    syscall
    test rax, rax
    js .ret
    mov [grid_timerfd], rax
    mov rax, [grid_tick_ms]
    mov rcx, 1000
    xor rdx, rdx
    div rcx
    imul rdx, rdx, 1000000
    mov [grid_itimerspec], rax
    mov [grid_itimerspec + 8], rdx
    mov [grid_itimerspec + 16], rax
    mov [grid_itimerspec + 24], rdx
    mov rax, 286
    mov rdi, [grid_timerfd]
    xor rsi, rsi
    lea rdx, [grid_itimerspec]
    xor r10, r10
    syscall

    mov rax, 56
    mov rdi, 0x010F00
    lea rsi, [grid_stack + 65536]
    xor rdx, rdx
    xor r10, r10
    xor r8, r8
    syscall
    test rax, rax
    js .ret
    jz grid_thread
.ret:
    ret
.bad_ip:
    lea rdi, [msg_bad_ip]
    mov rsi, msg_bad_ip_l
    mov rdx, 1
    jmp concrete_fatal

; Helper: env number with default, but invalid values fail fast (exit 1).
concrete_env_num_safe:
    push rbx
    push r12
    mov rbx, rsi
    mov r12, rdx
    call concrete_env_get
    test rax, rax
    jz .default
    mov rsi, r12
    mov rdi, rax
    call concrete_parse_u64
    cmp rax, -1
    je .bad
    pop r12
    pop rbx
    ret
.default:
    mov rax, rbx
    pop r12
    pop rbx
    ret
.bad:
    mov rax, 60
    mov rdi, 1
    syscall

; -----------------------------------------------------------------------------
; grid_thread: every tick publish our KVGR slot and refresh the peer table.
; -----------------------------------------------------------------------------
grid_thread:
.tick:
    mov rax, 0
    mov rdi, [grid_timerfd]
    lea rsi, [grid_timer_read]
    mov rdx, 8
    syscall
    cmp rax, 8
    jne .tick
    call grid_publish_self
    call grid_scan_peers
    jmp .tick

; -----------------------------------------------------------------------------
; grid_publish_self: single-writer slot at Block 48 + ROCK_NODE_ID.
; -----------------------------------------------------------------------------
grid_publish_self:
    push rbx
    push r12
    call monotonic_ms
    mov r12, rax

    call grid_util_permille
    mov [grid_self_util], ax

    ; Pressure hysteresis: latch at >= 900, release only below 800.
    mov bl, [grid_self_state]
    mov rcx, rax
    test bl, KVGR_STATE_PRESSURE
    jnz .maybe_release
    cmp rcx, 900
    jb .state_done
    or bl, KVGR_STATE_PRESSURE
    jmp .state_store
.maybe_release:
    cmp rcx, 800
    jae .state_done
    and bl, ~KVGR_STATE_PRESSURE
.state_store:
    mov [grid_self_state], bl
.state_done:

    ; Aggregate keys / LSN for the slot.
    xor rbx, rbx
    xor rcx, rcx
.keys_loop:
    cmp rcx, 27
    je .keys_done
    mov r8, [db_ptrs + rcx*8]
    test r8, r8
    jz .keys_next
    add rbx, [r8]
.keys_next:
    inc rcx
    jmp .keys_loop
.keys_done:

    lea rdi, [kvgr_buf]
    xor eax, eax
    mov rcx, 8
    cld
    rep stosq

    movzx eax, byte [concrete_cfg + CFG_NODE_ID]
    mov [kvgr_buf + KVGR_OFF_NODE], al
    mov al, [grid_self_state]
    test byte [grid_draining], 1
    jz .not_draining
    and al, ~KVGR_STATE_ONLINE
    or al, KVGR_STATE_DRAINING
.not_draining:
    mov [kvgr_buf + KVGR_OFF_STATE], al

    mov ax, [rt_port]
    xchg al, ah
    mov [kvgr_buf + KVGR_OFF_PORT_BE], ax
    mov eax, [grid_redirect_ip]
    mov [kvgr_buf + KVGR_OFF_IPV4_BE], eax
    mov eax, [concrete_cfg + CFG_SHARD_MASK]
    mov [kvgr_buf + KVGR_OFF_SHARD], eax
    mov [kvgr_buf + KVGR_OFF_HB_MS], r12
    mov rax, [kvm2_wal_lsn]
    mov [kvgr_buf + KVGR_OFF_LSN], rax
    mov [kvgr_buf + KVGR_OFF_KEYS], rbx
    mov ax, [grid_self_util]
    mov [kvgr_buf + KVGR_OFF_UTIL], ax
    mov word [kvgr_buf + KVGR_OFF_WORKERS], 16

    ; Mirror our own view into the peer table so /meta can render it uniformly.
    movzx rcx, byte [concrete_cfg + CFG_NODE_ID]
    mov [grid_peers_keys + rcx*8], rbx
    mov rax, [kvm2_wal_lsn]
    mov [grid_peers_lsn + rcx*8], rax
    mov eax, [grid_redirect_ip]
    mov [grid_peers_ip + rcx*4], eax
    mov ax, [rt_port]
    xchg al, ah
    mov [grid_peers_port + rcx*2], ax
    mov eax, [concrete_cfg + CFG_SHARD_MASK]
    mov [grid_peers_shard + rcx*4], eax
    mov ax, [grid_self_util]
    mov [grid_peers_util + rcx*2], ax
    mov al, [grid_self_state]
    mov [grid_peers_state + rcx], al
    mov byte [grid_peers_alive + rcx], 1

    sfence
    mov dword [kvgr_buf + KVGR_OFF_MAGIC], KVGR_MAGIC

    ; Copy into our slot and publish the dirty bit.
    mov rax, [concrete_shm_base]
    movzx rdx, byte [concrete_cfg + CFG_NODE_ID]
    add rdx, 48
    shl rdx, 6
    add rax, rdx
    lea rsi, [kvgr_buf]
    mov rdi, rax
    mov rcx, 8
    rep movsq

    movzx rdi, byte [concrete_cfg + CFG_NODE_ID]
    add rdi, 48
    call concrete_publish_block

    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; grid_scan_peers: refresh/eject remote slots. Liveness is measured with the
; LOCAL monotonic clock delta (clock-skew safe), never with remote epochs.
; -----------------------------------------------------------------------------
grid_scan_peers:
    push rbx
    push r12
    push r13
    call monotonic_ms
    mov [grid_now_ms], rax

    xor r12, r12
.loop:
    cmp r12, 16
    jae .done
    movzx rax, byte [concrete_cfg + CFG_NODE_ID]
    cmp r12, rax
    je .next

    lea rdi, [peer_buf]
    lea rsi, [r12 + 48]
    call concrete_read_block_stabilized

    cmp dword [peer_buf + KVGR_OFF_MAGIC], KVGR_MAGIC
    jne .check_stale

    mov rax, [peer_buf + KVGR_OFF_HB_MS]
    cmp rax, [grid_peers_hb + r12*8]
    je .check_stale
    ; Heartbeat advanced: (re)admit and refresh cached fields.
    mov [grid_peers_hb + r12*8], rax
    mov rax, [grid_now_ms]
    mov [grid_peers_seen + r12*8], rax
    mov byte [grid_peers_alive + r12], 1
    mov eax, [peer_buf + KVGR_OFF_IPV4_BE]
    mov [grid_peers_ip + r12*4], eax
    mov ax, [peer_buf + KVGR_OFF_PORT_BE]
    mov [grid_peers_port + r12*2], ax
    mov eax, [peer_buf + KVGR_OFF_SHARD]
    mov [grid_peers_shard + r12*4], eax
    mov ax, [peer_buf + KVGR_OFF_UTIL]
    mov [grid_peers_util + r12*2], ax
    mov al, [peer_buf + KVGR_OFF_STATE]
    mov [grid_peers_state + r12], al
    mov rax, [peer_buf + KVGR_OFF_LSN]
    mov [grid_peers_lsn + r12*8], rax
    mov rax, [peer_buf + KVGR_OFF_KEYS]
    mov [grid_peers_keys + r12*8], rax

.check_stale:
    cmp byte [grid_peers_alive + r12], 0
    je .next
    mov rax, [grid_now_ms]
    sub rax, [grid_peers_seen + r12*8]
    cmp rax, [grid_stale_ms]
    jbe .next
    mov byte [grid_peers_alive + r12], 0
.next:
    inc r12
    jmp .loop
.done:
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; grid_mark_draining: cooperative flag; the next tick publishes DRAINING.
; -----------------------------------------------------------------------------
grid_mark_draining:
    mov byte [grid_draining], 1
    ret

; -----------------------------------------------------------------------------
; grid_parse_ipv4: RDI = dotted string. Returns EAX = big-endian u32 or -1.
; -----------------------------------------------------------------------------
grid_parse_ipv4:
    xor r8d, r8d                    ; accumulator
    xor r9d, r9d                    ; octet count
.octet:
    xor eax, eax
    xor ecx, ecx
.digit:
    movzx edx, byte [rdi]
    cmp dl, '0'
    jb .end_digit
    cmp dl, '9'
    ja .end_digit
    imul eax, eax, 10
    sub edx, '0'
    add eax, edx
    inc rdi
    inc ecx
    cmp ecx, 3
    ja .bad
    jmp .digit
.end_digit:
    test ecx, ecx
    jz .bad
    cmp eax, 255
    ja .bad
    shl r8d, 8
    or r8d, eax
    inc r9d
    movzx edx, byte [rdi]
    test dl, dl
    jz .end
    cmp dl, '.'
    jne .bad
    inc rdi
    cmp r9d, 4
    jae .bad
    jmp .octet
.end:
    cmp r9d, 4
    jne .bad
    mov eax, r8d
    ret
.bad:
    mov eax, -1
    ret

; -----------------------------------------------------------------------------
; grid_util_permille: max over shards of bump-pointer usage, clamped to 1000.
; -----------------------------------------------------------------------------
grid_util_permille:
    push rbx
    push r12
    xor r12, r12
    xor rcx, rcx
.loop:
    cmp rcx, 27
    je .done
    mov r8, [db_ptrs + rcx*8]
    test r8, r8
    jz .next
    mov rax, [r8 + 24]
    sub rax, 256
    xor edx, edx
    mov r9, 1000
    mul r9
    xor edx, edx
    mov r9, SHARD_SIZE
    sub r9, 256
    div r9
    cmp rax, 1000
    jbe .ok
    mov rax, 1000
.ok:
    cmp rax, r12
    jbe .next
    mov r12, rax
.next:
    inc rcx
    jmp .loop
.done:
    mov rax, r12
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; monotonic_ms: RAX = CLOCK_MONOTONIC milliseconds. Thread-safe (stack buffer).
; -----------------------------------------------------------------------------
monotonic_ms:
    sub rsp, 16
    mov rax, 228
    mov rdi, 1
    mov rsi, rsp
    syscall
    mov rax, [rsp]
    imul rax, rax, 1000
    mov r9, rax
    mov rax, [rsp + 8]
    xor edx, edx
    mov r8, 1000000
    div r8
    add rax, r9
    add rsp, 16
    ret
