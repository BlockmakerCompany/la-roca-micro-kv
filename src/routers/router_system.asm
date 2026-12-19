; -----------------------------------------------------------------------------
; Module: src/core/router_system.asm
; Responsibility: Handle system probes without side effects.
; -----------------------------------------------------------------------------
%include "config.inc"

extern handle_live, handle_stats, handle_state, handle_meta
extern handle_ready, handle_health_live, handle_health_ready

section .text
    global route_system

route_system:
    mov r12, rdi                ; FD
    mov r13, rsi                ; Buffer

    ; System routes are strictly GET
    mov eax, [r13]
    cmp eax, 0x20544547         ; 'GET '
    jne .not_handled

    lea rsi, [r13 + 4]          ; Point to URI start '/'
    mov rax, [rsi]

    ; Check /v1/health/* (8-byte prefix match on the URI)
    mov rdx, rax
    mov rcx, 0x6C6165682F31762F ; "/v1/heal"
    cmp rdx, rcx
    jne .legacy
    mov rdx, [rsi + 8]
    mov rcx, 0x206576696C2F6874 ; "th/live "
    cmp rdx, rcx
    je .call_health_live
    mov rcx, 0x79646165722F6874 ; "th/ready"
    cmp rdx, rcx
    jne .legacy
    cmp byte [rsi + 16], ' '
    je .call_health_ready

.legacy:
    ; Check /live
    mov rdx, rax
    mov rcx, 0x0000FFFFFFFFFFFF ; 6-byte mask
    and rdx, rcx
    mov rcx, 0x206576696C2F     ; "/live "
    cmp rdx, rcx
    je .call_live

    ; Check /ready
    mov rdx, rax
    mov rcx, 0x00FFFFFFFFFFFFFF ; 7-byte mask
    and rdx, rcx
    mov rcx, 0x2079646165722F   ; "/ready "
    cmp rdx, rcx
    je .call_ready

    ; Check /stats
    mov rdx, rax
    mov rcx, 0x00FFFFFFFFFFFFFF ; 7-byte mask
    and rdx, rcx
    mov rcx, 0x2073746174732F   ; "/stats "
    cmp rdx, rcx
    je .call_stats

    ; Check /state/ (Concrete diagnostic block reader)
    mov rdx, rax
    mov rcx, 0x00FFFFFFFFFFFFFF ; 7-byte mask
    and rdx, rcx
    mov rcx, 0x2F65746174732F   ; "/state/"
    cmp rdx, rcx
    je .call_state

    ; Check /meta (cluster topology)
    mov rdx, rax
    mov rcx, 0x0000FFFFFFFFFFFF ; 6-byte mask
    and rdx, rcx
    mov rcx, 0x206174656D2F     ; "/meta "
    cmp rdx, rcx
    je .call_meta

.not_handled:
    xor rax, rax
    ret

.call_live:
    mov rdi, r12
    call handle_live
    mov rax, 1
    ret

.call_ready:
    mov rdi, r12
    call handle_ready
    mov rax, 1
    ret

.call_health_live:
    mov rdi, r12
    call handle_health_live
    mov rax, 1
    ret

.call_health_ready:
    mov rdi, r12
    call handle_health_ready
    mov rax, 1
    ret

.call_stats:
    mov rdx, r12
    call handle_stats
    mov rax, 1
    ret

.call_state:
    mov rdi, r12
    mov rsi, r13
    call handle_state
    mov rax, 1
    ret

.call_meta:
    mov rdi, r12
    call handle_meta
    mov rax, 1
    ret
