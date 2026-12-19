; -----------------------------------------------------------------------------
; Module: src/handlers/base.asm
; Project: La Roca Micro-KV
; Responsibility: Global HTTP Response Handlers & Generic Helpers.
;                 Implements Keep-Alive for health checks and
;                 Mandatory Closure for error states.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "responses.inc"
%include "concrete.inc"

extern kvm2_active, kvm2_err_4xx, kvm2_err_5xx
extern boot_ready, shutdown_requested

section .data
    hdr_health_live db "HTTP/1.1 200 OK", 0x0D, 0x0A
                    db "Connection: keep-alive", 0x0D, 0x0A
                    db "Content-Type: application/json", 0x0D, 0x0A
                    db "Content-Length: 17", 0x0D, 0x0A, 0x0D, 0x0A
                    db '{"status":"live"}'
    len_health_live equ $ - hdr_health_live
    hdr_health_ready db "HTTP/1.1 200 OK", 0x0D, 0x0A
                    db "Connection: keep-alive", 0x0D, 0x0A
                    db "Content-Type: application/json", 0x0D, 0x0A
                    db "Content-Length: 18", 0x0D, 0x0A, 0x0D, 0x0A
                    db '{"status":"ready"}'
    len_health_ready equ $ - hdr_health_ready
    hdr_health_not db "HTTP/1.1 503 Service Unavailable", 0x0D, 0x0A
                    db "Connection: close", 0x0D, 0x0A
                    db "Content-Type: application/json", 0x0D, 0x0A
                    db "Content-Length: 22", 0x0D, 0x0A, 0x0D, 0x0A
                    db '{"status":"not_ready"}'
    len_health_not equ $ - hdr_health_not

section .text
    ; Generic Handlers
    global handle_live, handle_ready, handle_404, handle_400, handle_411, handle_413, handle_507
    global handle_health_live, handle_health_ready
    ; Helpers
    global close_socket

; -----------------------------------------------------------------------------
; Helper: close_socket
; Input: RDI = Socket FD
; -----------------------------------------------------------------------------
close_socket:
    mov rax, 3                  ; sys_close
    syscall
    ret

; -----------------------------------------------------------------------------
; Standard Handlers
; -----------------------------------------------------------------------------

handle_live:
    ; SUCCESS PATH: We keep the connection alive for health probes efficiency.
    mov rax, 1                  ; sys_write
    lea rsi, [hdr_alive]        ; Must include "Connection: keep-alive"
    mov rdx, len_alive
    syscall
    ; We return WITHOUT calling close_socket
    ret

handle_ready:
    jmp handle_health_ready

; -----------------------------------------------------------------------------
; Kubernetes probes (Story 4.2)
; /v1/health/live  : 200 while the event loop is responsive (even draining)
; /v1/health/ready : 200 only when boot_ready=1 and not shutting down
; -----------------------------------------------------------------------------
handle_health_live:
    mov rax, 1
    lea rsi, [hdr_health_live]
    mov rdx, len_health_live
    syscall
    ret

handle_health_ready:
    cmp byte [boot_ready], 0
    je .not_ready
    cmp byte [shutdown_requested], 0
    jne .not_ready
    mov rax, 1
    lea rsi, [hdr_health_ready]
    mov rdx, len_health_ready
    syscall
    ret
.not_ready:
    mov rax, 1
    lea rsi, [hdr_health_not]
    mov rdx, len_health_not
    syscall
    mov byte [fs:TLS_KA_FLAG], 0    ; handler owns the close: stop keep-alive
    mov rax, 3
    syscall
    ret

handle_404:
    TELEM_INC kvm2_err_4xx
    ; ERROR PATH: Resource not found. We close the socket for security.
    push rdi
    mov rax, 1
    lea rsi, [hdr_404]
    mov rdx, len_404
    syscall
    pop rdi
    ret

handle_400:
    TELEM_INC kvm2_err_4xx
    ; SECURITY PATH: Bad request. Mandatory closure to mitigate fuzzing.
    push rdi
    mov rax, 1
    lea rsi, [hdr_400]
    mov rdx, len_400
    syscall
    pop rdi
    call close_socket
    ret

handle_411:
    push rdi
    mov rax, 1
    lea rsi, [msg_411]
    mov rdx, len_411
    syscall
    pop rdi
    call close_socket
    ret

handle_413:
    ; CRITICAL: Entity too large. Always close to stop data ingestion.
    push rdi
    mov rax, 1
    lea rsi, [msg_413]
    mov rdx, len_413
    syscall
    pop rdi
    call close_socket
    ret

handle_507:
    TELEM_INC kvm2_err_5xx
    ; STORAGE PATH: Shard full. Close to signal client to stop retry on this socket.
    push rdi
    mov rax, 1
    lea rsi, [hdr_507]
    mov rdx, len_507
    syscall
    pop rdi
    call close_socket
    ret