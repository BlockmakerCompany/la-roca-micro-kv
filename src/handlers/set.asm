; -----------------------------------------------------------------------------
; Module: src/handlers/set.asm
; Project: La Roca Micro-KV
; Responsibility: Hardened, binary-safe POST/SET handling.
;                 Implements Seqlock (Writer Side) and Memory Isolation
;                 for safe SWMR asynchronous execution.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "responses.inc"
%include "concrete.inc"

; --- Telemetry Macro (no-op) ---
%macro DEBUG_LOG 1
%endmacro

extern handle_400, handle_507
extern btree_insert, append_wal
extern rt_val_max_size
extern rt_key_size
extern get_shard_ptr        ; 🛡️ IMPORT: Shard resolution
extern get_shard_index      ; 🛡️ IMPORT: Shard index for per-shard seqlock
extern shard_seq_inc        ; 🛡️ IMPORT: Seqlock writer barrier
extern concrete_cfg         ; Concrete config (Story 1.3 header validation)
extern concrete_parse_block_header
extern concrete_materialize
extern parse_traceparent    ; W3C trace context (Story 4.3)

section .data
    set_hdr_head db "HTTP/1.1 200 OK", 0x0D, 0x0A
                 db "Connection: keep-alive", 0x0D, 0x0A
    len_set_head equ $ - set_hdr_head
    set_hdr_tail db "Content-Length: 6", 0x0D, 0x0A, 0x0D, 0x0A, "Stored"
    len_set_tail equ $ - set_hdr_tail

section .bss
    ; tmp_val is sized to the max HTTP body read in one sys_read (8191 bytes).
    ; The actual payload copied into it is bounded by rt_val_max_size (985,
    ; the WAL value area) via the 413 check during Content-Length parsing, so
    ; this buffer is always comfortably larger than what can legally arrive.
    tmp_val    resb 8192
    tmp_v_len  resw 1
    writer_key resb 256         ; 🛡️ ISOLATION: Dedicated key buffer for Writer Thread
    writer_concrete_block resq 1 ; X-Concrete-Block target (-1 = none)
    writer_tp resb 64           ; W3C traceparent echo buffer (writer-owned)
    writer_tp_ok resb 1

section .text
    global handle_set

handle_set:
    DEBUG_LOG "Initializing SET handler (Writer Thread)..."
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15

    cld
    ; In the SWMR architecture, the worker queue passes:
    ; RDX = Socket FD, RSI = Raw Request Buffer
    mov r13, rdx                ; Socket FD
    mov r14, rsi                ; Request Buffer

    ; W3C traceparent: the writer thread has no reader TLS, so keep a local copy.
    lea rsi, [writer_tp]
    mov rdi, r14
    call parse_traceparent
    mov [writer_tp_ok], al

    ; =========================================================================
    ; 0. KEY EXTRACTION & SHARD RESOLUTION (Writer-Owned)
    ; =========================================================================
    lea rsi, [r14 + 11]         ; Skip "POST /keys/" (11 bytes)

    ; Clean writer_key buffer (32 QWORDs = 256 bytes)
    lea rdi, [writer_key]
    xor rax, rax
    mov rcx, 32
    rep stosq

    ; Extract Key
    lea rdi, [writer_key]
    lea rsi, [r14 + 11]
    xor rcx, rcx
.ext_loop:
    lodsb
    cmp al, ' '                 ; Space before HTTP/1.1
    je .ext_done
    test al, al
    jz .ext_done
    inc rcx
    cmp rcx, [rt_key_size]      ; Hard limit (dynamic geometry)
    jae .err_400
    stosb
    jmp .ext_loop

.ext_done:
    test rcx, rcx
    jz .err_404

    ; Resolve the Shard based on writer_key
    lea rsi, [writer_key]
    call get_shard_ptr
    mov r12, rdx                ; r12 = Target Shard Pointer

    ; =========================================================================
    ; 0b. CONCRETE MATERIALIZATION HEADER (Story 1.3)
    ; Validated BEFORE any WAL/B+Tree mutation. Ignored when the bridge is off.
    ; =========================================================================
    mov qword [writer_concrete_block], -1
    test qword [concrete_cfg + CFG_FLAGS], CFG_F_ENABLED
    jz .no_concrete_block
    mov rdi, r14
    call concrete_parse_block_header
    cmp rax, -1
    je .no_concrete_block
    cmp rax, -2
    je .err_400
    bt qword [concrete_cfg + CFG_APP_MASK], rax
    jnc .err_400
    mov [writer_concrete_block], rax
.no_concrete_block:

    ; =========================================================================
    ; 1. Buffer Sanitization
    ; =========================================================================
    lea rdi, [tmp_val]
    xor al, al
    mov rcx, 8192
    rep stosb

    ; 2. Content-Length Header Parsing
    mov rsi, r14
    xor r15, r15
.find_cl:
    mov eax, [rsi]
    and eax, 0xFFFFFF
    cmp eax, 0x6e6f43           ; "Con"
    jne .cl_next
    ; Anchor to a header line start: "X-Concrete-Block" also contains "Con".
    cmp rsi, r14
    je .cl_found
    cmp byte [rsi - 1], 0x0A
    je .cl_found
.cl_next:
    lodsb
    test al, al
    jz .err_411
    mov rbx, rsi
    sub rbx, r14
    cmp rbx, 4096
    ja .err_411
    jmp .find_cl

.cl_found:
    DEBUG_LOG "Content-Length header located."
.skip_to_num:
    lodsb
    cmp al, '0'
    jb .skip_to_num
    cmp al, '9'
    ja .skip_to_num
    dec rsi

.conv_l:
    lodsb
    cmp al, '0'
    jb .check_limit
    cmp al, '9'
    ja .check_limit
    sub al, '0'

    ; --- 🛡️ ARITHMETIC SAFETY GUARD (S5 Resilience) ---
    mov rbx, r15
    imul r15, 10
    jo .err_msg_too_large       ; Overflow flag: number too big for 64-bit

    movzx rdx, al
    add r15, rdx
    jc .err_msg_too_large       ; Carry flag: number wrapped around

    ; Early capacity check (against dynamic KVS limit)
    mov edx, dword [rt_val_max_size]
    cmp r15, rdx
    ja .err_msg_too_large       ; Above KVS slot limit -> 413
    ; ---------------------------------------------------

    jmp .conv_l

.check_limit:
    DEBUG_LOG "Payload size validated."
    test r15, r15
    jz .err_bad                 ; Content-Length: 0 is still 400

    ; 3. Body Boundary Detection
    mov rsi, r14
.h_search:
    lodsb
    test al, al
    jz .err_bad
    cmp al, 0x0D
    jne .h_search
    mov eax, [rsi-1]
    cmp eax, 0x0A0D0A0D
    jne .h_search
    add rsi, 3
    DEBUG_LOG "Body boundary located."

    ; 4. Binary-Safe Data Transfer
    lea rdi, [tmp_val]
    mov rcx, r15
    mov [tmp_v_len], cx
    rep movsb

.do_ins:
    DEBUG_LOG "Persisting to WAL..."
    mov rdi, 1
    lea rsi, [writer_key]
    lea rdx, [tmp_val]
    movzx rcx, word [tmp_v_len]
    push r12                    ; 🛡️ Save Shard Pointer (R12)
    call append_wal
    pop r12

    ; =========================================================================
    ; 🛡️ OPTIMISTIC CONCURRENCY: SEQLOCK WRITER BOUNDARY
    ; =========================================================================
    DEBUG_LOG "Acquiring Seqlock & Inserting to B-Tree..."

    ; Resolve shard index for the per-shard seqlock (RBX survives btree_insert)
    lea rsi, [writer_key]
    call get_shard_index
    mov rbx, rax

    mov rdi, rbx
    call shard_seq_inc          ; WRITE BEGIN: +1 (ODD -> readers spin/retry)

    mov rdi, r12
    lea rsi, [writer_key]
    lea rdx, [tmp_val]
    movzx rcx, word [tmp_v_len]
    push r12                    ; 🛡️ Save Shard Pointer before insert
    call btree_insert
    pop r12
    push rax                    ; Save insertion result

    mov rdi, rbx
    call shard_seq_inc          ; WRITE END: +1 (EVEN -> readers can proceed)
    ; =========================================================================

    pop rax                     ; Restore insertion result
    test rax, rax
    jz .err_full

    ; Materialize the committed value into the SHM block (post-commit only).
    mov rdi, [writer_concrete_block]
    cmp rdi, -1
    je .skip_materialize
    cld
    lea rsi, [tmp_val]
    movzx rdx, word [tmp_v_len]
    call concrete_materialize
.skip_materialize:

    ; 🛡️ GROUP COMMIT: no per-request msync here. Durability is guaranteed by
    ; the O_DSYNC WAL (append_wal above); the shard mmap is synced in batch by
    ; the writer thread (see worker.asm / flush_all_shards).
    DEBUG_LOG "Transaction committed. Sending 200 OK..."

    cmp byte [writer_tp_ok], 0
    je .plain_200

    ; Echo traceparent in the response header block.
    mov rax, 1
    mov rdi, r13
    lea rsi, [set_hdr_head]
    mov rdx, len_set_head
    syscall
    mov rax, 1
    mov rdi, r13
    lea rsi, [hdr_tp_prefix]
    mov rdx, len_tp_prefix
    syscall
    mov rax, 1
    mov rdi, r13
    lea rsi, [writer_tp]
    mov rdx, 55
    syscall
    mov rax, 1
    mov rdi, r13
    lea rsi, [hdr_crlf]
    mov rdx, len_crlf
    syscall
    mov rax, 1
    mov rdi, r13
    lea rsi, [set_hdr_tail]
    mov rdx, len_set_tail
    syscall
    jmp .finish_with_close

.plain_200:
    mov rax, 1
    mov rdi, r13
    lea rsi, [hdr_200_stored]
    mov rdx, len_200_stored
    syscall

    ; 🛡️ CRITICAL FIX: The Writer Thread owns the socket and MUST close it.
    jmp .finish_with_close

; --- Error Handlers ---

.err_400:
    DEBUG_LOG "Error 400: Invalid or too long key."
    mov rdi, r13
    call handle_400             ; handle_400 already closes the socket
    jmp .finish

.err_411:
    DEBUG_LOG "Error 411: Missing Content-Length."
    mov rax, 1
    mov rdi, r13
    lea rsi, [msg_411]
    mov rdx, len_411
    syscall
    jmp .finish_with_close

.err_msg_too_large:
    DEBUG_LOG "Error 413: Content-Length out of bounds."
    mov rax, 1
    mov rdi, r13
    lea rsi, [msg_413]
    mov rdx, len_413
    syscall
    jmp .finish_with_close

.err_bad:
    DEBUG_LOG "Error 400: Bad Request."
    mov rdi, r13
    call handle_400             ; handle_400 already closes the socket
    jmp .finish

.err_404:
    DEBUG_LOG "Error 404: Empty Key."
    mov rdi, r13
    call handle_400             ; Treat malformed/empty key as 400 in POST; already closes
    jmp .finish

.err_full:
    DEBUG_LOG "Error 507: Shard capacity reached."
    mov rdi, r13
    call handle_507             ; handle_507 already closes the socket
    jmp .finish

.finish_with_close:
    DEBUG_LOG "Closing client socket."
    mov rax, 3
    mov rdi, r13
    syscall

.finish:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret