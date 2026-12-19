; -----------------------------------------------------------------------------
; Module: src/concrete/concrete_shm.asm
; Project: La Roca Micro-KV
; Responsibility: 4096-byte POSIX SHM slab lifecycle (Story 1.2), atomic dirty
;                 bitmap publication and non-blocking loopback UDP wake-up.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern concrete_cfg
extern concrete_fatal

section .data
    msg_size_mismatch db "ERROR: concrete SHM size mismatch (expected 4096 bytes)", 0x0A
    msg_size_l        equ $ - msg_size_mismatch
    msg_shm_fail      db "ERROR: concrete SHM setup failed", 0x0A
    msg_shm_fail_l    equ $ - msg_shm_fail
    bang_byte         db "!"
    ; sockaddr_in { family, port_be, 127.0.0.1, zero[8] }
    sockaddr_udp      db 2, 0, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0

section .bss
    global concrete_shm_base
    global concrete_udp_fd
    concrete_shm_base resq 1
    concrete_udp_fd   resq 1
    stat_buf          resb 144

section .text
    global concrete_shm_init
    global concrete_publish_block
    global concrete_publish_mask
    global concrete_udp_poke

; -----------------------------------------------------------------------------
; concrete_shm_init: open/create + fstat + ftruncate + mmap + UDP socket.
; Self-gated: returns immediately when ROCK_CONCRETE_ENABLED=0.
; -----------------------------------------------------------------------------
concrete_shm_init:
    push rbx
    push r12
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_ENABLED
    jz .done

    ; --- openat(AT_FDCWD, CONCRETE_SHM, O_RDWR|O_CREAT, 0644) ---
    mov rax, 257
    mov rdi, -100
    mov rsi, [concrete_cfg + CFG_SHM_PATH]
    mov rdx, 0x42
    mov r10, 0644o
    syscall
    test rax, rax
    js .open_fail
    mov rbx, rax

    ; --- fstat: st_size at offset +48 ---
    mov rax, 5
    mov rdi, rbx
    lea rsi, [stat_buf]
    syscall
    mov r12, [stat_buf + 48]
    test r12, r12
    jnz .check_size

    ; Fresh slab: extend to exactly 4096 bytes.
    mov rax, 77
    mov rdi, rbx
    mov rsi, CONCRETE_SLAB_SIZE
    syscall
    jmp .map

.check_size:
    cmp r12, CONCRETE_SLAB_SIZE
    je .map
    ; Never truncate a live mesh slab of a different size: fail fast.
    lea rdi, [msg_size_mismatch]
    mov rsi, msg_size_l
    mov rdx, 5
    jmp concrete_fatal

.map:
    mov rax, 9                      ; sys_mmap
    xor rdi, rdi
    mov rsi, CONCRETE_SLAB_SIZE
    mov rdx, 3                      ; PROT_READ|PROT_WRITE
    mov r10, 1                      ; MAP_SHARED
    mov r8, rbx
    xor r9, r9
    syscall
    cmp rax, -4095
    jae .map_fail
    mov [concrete_shm_base], rax

    ; The mapping keeps the slab alive; the fd is no longer needed.
    mov rax, 3
    mov rdi, rbx
    syscall

    ; --- UDP wake-up socket (non-blocking, cloexec) ---
    mov rax, 41                     ; sys_socket
    mov rdi, 2                      ; AF_INET
    mov rsi, 0x80802                ; SOCK_DGRAM|SOCK_NONBLOCK|SOCK_CLOEXEC
    xor rdx, rdx
    syscall
    test rax, rax
    js .open_fail
    mov [concrete_udp_fd], rax

    mov ax, [concrete_cfg + CFG_WAKEUP_PORT_BE]
    mov [sockaddr_udp + 2], ax
.done:
    pop r12
    pop rbx
    ret

.map_fail:
.open_fail:
    lea rdi, [msg_shm_fail]
    mov rsi, msg_shm_fail_l
    mov rdx, 5
    jmp concrete_fatal

; -----------------------------------------------------------------------------
; concrete_publish_block: RDI = block 0..63.
; sfence -> lock bts dirty bit -> 1-byte non-blocking UDP poke (errors ignored).
; No-op when the SHM bridge is not enabled.
; -----------------------------------------------------------------------------
concrete_publish_block:
    mov rax, [concrete_shm_base]
    test rax, rax
    jz .ret
    sfence
    lock bts qword [rax + CONCRETE_OFFSET_DIRTY], rdi
    call concrete_udp_poke
.ret:
    ret

; -----------------------------------------------------------------------------
; concrete_publish_mask: RDI = 64-bit block mask (single atomic lock or).
; -----------------------------------------------------------------------------
concrete_publish_mask:
    mov rax, [concrete_shm_base]
    test rax, rax
    jz .ret
    sfence
    lock or qword [rax + CONCRETE_OFFSET_DIRTY], rdi
    call concrete_udp_poke
.ret:
    ret

; -----------------------------------------------------------------------------
; concrete_udp_poke: best-effort 1-byte datagram to 127.0.0.1:(PORT+1).
; EAGAIN / ECONNREFUSED / ENETUNREACH are silently ignored.
; Clobbers RAX, RCX, RDX, RSI, RDI, R8, R9, R10, R11.
; -----------------------------------------------------------------------------
concrete_udp_poke:
    mov rax, 44                     ; sys_sendto
    mov rdi, [concrete_udp_fd]
    lea rsi, [bang_byte]
    mov rdx, 1
    mov r10, 0x40                   ; MSG_DONTWAIT
    lea r8, [sockaddr_udp]
    mov r9, 16
    syscall
    ret
