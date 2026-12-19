; -----------------------------------------------------------------------------
; Module: src/handlers/get.asm
; Project: La Roca Micro-KV
; Responsibility: High-performance Zero-Copy Data Retrieval (Dynamic Geometry).
;                 Supports HTTP Keep-Alive (Does NOT close the socket on success).
; -----------------------------------------------------------------------------
%include "config.inc"
%include "responses.inc" ; <--- Resolves hdr_200_dyn, hdr_crlf_crlf locally

; --- External Symbols ---
extern handle_404, close_socket
extern btree_find
extern get_shard_index      ; 🛡️ IMPORT: Shard index for per-shard seqlock
extern shard_seq_read       ; 🛡️ IMPORT: Seqlock reader snapshot

; --- Dynamic Configuration Dependencies ---
extern rt_offset_len, rt_offset_val

section .text
    global handle_get

; -----------------------------------------------------------------------------
; handle_get: Handles key lookup and zero-copy binary response.
; -----------------------------------------------------------------------------
handle_get:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15

    ; Context Mapping
    mov r12, rdi                ; r12 = Shard Base Pointer
    mov r13, rdx                ; r13 = Client Socket FD

    ; Resolve shard index for the seqlock (RBX persists across retries)
    mov r11, [fs:TLS_SELF]
    lea rsi, [r11 + TLS_VALIDATED_KEY]
    call get_shard_index
    mov rbx, rax                ; rbx = shard index

    ; 1. Seqlock-guarded B-Tree Index Lookup (retry on concurrent write)
.read_retry:
    mov rdi, rbx
    call shard_seq_read         ; RAX = seq1
    test al, 1
    jnz .read_retry             ; ODD: writer in progress, retry
    push rax                    ; [rsp] = seq1

    mov rdi, r12
    mov r11, [fs:TLS_SELF]
    lea rsi, [r11 + TLS_VALIDATED_KEY]
    call btree_find             ; RAX = slot pointer (0 if miss)
    mov r15, rax                ; r15 = slot pointer (preserve)

    mov rdi, rbx
    call shard_seq_read         ; RAX = seq2
    pop rdx                     ; RDX = seq1
    cmp rax, rdx
    jne .read_retry             ; seq changed: torn read, retry

    test r15, r15
    jz .err_404                 ; consistent miss

    ; 2. Metadata Extraction (Dynamic Offsets)
    ; Slot content is immutable once linked, safe to read after seq verified.
    ; r15 = Slot start, r14 = Payload length
    mov rdx, [rt_offset_len]
    movzx r14, word [r15 + rdx]
    mov rdx, [rt_offset_val]
    lea r15, [r15 + rdx]        ; r15 = Value Pointer

    ; 3. ITOS (Integer-to-ASCII) for Content-Length Header
    mov rax, r14
    mov r11, [fs:TLS_SELF]
    lea rdi, [r11 + TLS_ASCII_LEN + 15]
    mov byte [rdi], 0
    mov rbx, 10
.itoa:
    xor rdx, rdx
    div rbx
    add dl, '0'
    dec rdi
    mov [rdi], dl
    test rax, rax
    jnz .itoa

    ; Prepare dynamic length write parameters
    mov rbx, rdi                ; rbx = ASCII start pointer
    mov r11, [fs:TLS_SELF]
    lea rdx, [r11 + TLS_ASCII_LEN + 15]
    sub rdx, rbx                ; rdx = ASCII length
    push rdx

    ; --- 4. HTTP RESPONSE CHAIN ---

    ; A. Static Headers (Connection: keep-alive included in responses.inc)
    mov rax, 1
    mov rdi, r13
    lea rsi, [hdr_200_dyn]
    mov rdx, len_200_dyn
    syscall

    ; A2. W3C traceparent echo (only when the incoming header was valid)
    mov r11, [fs:TLS_SELF]
    cmp byte [r11 + TLS_TP_VALID], 0
    je .no_tp
    mov rax, 1
    mov rdi, r13
    lea rsi, [hdr_tp_prefix]
    mov rdx, len_tp_prefix
    syscall
    mov rax, 1
    mov rdi, r13
    mov r11, [fs:TLS_SELF]
    lea rsi, [r11 + TLS_TRACEPARENT]
    mov rdx, 55
    syscall
    mov rax, 1
    mov rdi, r13
    lea rsi, [hdr_crlf]
    mov rdx, len_crlf
    syscall
.no_tp:

    ; A3. Content-Length prefix
    mov rax, 1
    mov rdi, r13
    lea rsi, [hdr_cl_prefix]
    mov rdx, len_cl_prefix
    syscall

    ; B. Dynamic Content-Length Value
    pop rdx
    mov rax, 1
    mov rdi, r13
    mov rsi, rbx
    syscall

    ; C. Header-Body Delimiter (\r\n\r\n)
    mov rax, 1
    mov rdi, r13
    lea rsi, [hdr_crlf_crlf]
    mov rdx, len_crlf_crlf
    syscall

    ; D. Zero-Copy Body Transmission
    test r14, r14
    jz .finish_with_keepalive

    mov rax, 1
    mov rdi, r13
    mov rsi, r15
    mov rdx, r14
    syscall

.finish_with_keepalive:
    ; 🛡️ CRITICAL FIX: Do NOT call close_socket here.
    ; We return cleanly to the main loop to serve the next request on this FD.
    jmp .finish

.err_404:
    ; Key-miss: handle_404 responds and closes the socket (Fail-Fast).
    mov rdi, r13
    call handle_404

.finish:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret