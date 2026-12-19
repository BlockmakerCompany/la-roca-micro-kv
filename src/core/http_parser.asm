; -----------------------------------------------------------------------------
; Module: src/core/http_parser.asm
; Project: La Roca Micro-KV
; Responsibility: Pure Logic for HTTP Query String Parsing.
;                 Extracts 'prefix', 'startkey', and 'limit' into global buffers.
; -----------------------------------------------------------------------------
%include "config.inc"

; --- Query buffers live in the thread's TLS block (fs:[TLS_Q_*]) ---

section .data
    p_prefix    db "prefix=", 0
    p_limit     db "limit=", 0
    p_start     db "startkey=", 0

section .text
    global parse_query_params
    global read_full_request
    global parse_traceparent

; -----------------------------------------------------------------------------
; parse_traceparent: RDI = request buffer, RSI = 56-byte destination.
; Validates W3C traceparent exactly:
;   "00-<32 lowercase hex>-<16 lowercase hex>-<2 hex>", 55 chars,
;   '-' at offsets 2/35/52, version 00, non-zero trace-id and parent-id.
; Output: RAX = 1 valid (dest holds the 55 chars + NUL), 0 otherwise.
; Only the header block is scanned; invalid headers are ignored (no 400).
; -----------------------------------------------------------------------------
parse_traceparent:
    push rbx
    push r12
    push r13
    mov r12, rsi                    ; destination
    mov r13, rdi                    ; cursor / line start
.line:
    cmp byte [r13], 0
    je .invalid
    ; anchored, case-insensitive "traceparent:"
    mov rbx, 0
.cmp_name:
    cmp rbx, 12
    je .name_match
    mov al, [r13 + rbx]
    or al, 0x20
    mov dl, [.tp_name + rbx]
    cmp al, dl
    jne .next_line
    inc rbx
    jmp .cmp_name
.name_match:
    lea r8, [r13 + 12]
.skip_ws:
    cmp byte [r8], ' '
    jne .value
    inc r8
    jmp .skip_ws
.value:
    ; exact 55 chars followed by CR
    cmp byte [r8 + 55], 0x0D
    jne .invalid                    ; includes too-short / trailing junk
    cmp byte [r8 + 2], '-'
    jne .invalid
    cmp byte [r8 + 35], '-'
    jne .invalid
    cmp byte [r8 + 52], '-'
    jne .invalid
    cmp byte [r8], '0'
    jne .invalid
    cmp byte [r8 + 1], '0'
    jne .invalid
    ; hex charset + non-zero ids
    xor r9, r9                      ; all-zero trace accumulator (OR)
    xor r10, r10
    xor ecx, ecx
.hex_loop:
    cmp rcx, 55
    jae .hex_done
    cmp rcx, 2
    je .next_char
    cmp rcx, 35
    je .next_char
    cmp rcx, 52
    je .next_char
    movzx eax, byte [r8 + rcx]
    cmp al, '0'
    jb .invalid
    cmp al, '9'
    jbe .is_hex
    cmp al, 'a'
    jb .invalid
    cmp al, 'f'
    ja .invalid
.is_hex:
    cmp rcx, 35
    jae .next_char
    or r9, rax                      ; trace-id bytes [2..33]
.next_char:
    inc rcx
    jmp .hex_loop
.hex_done:
    ; parent-id (16 hex) all-zero check
    xor r10, r10
    mov rcx, 36
.parent_loop:
    cmp rcx, 52
    jae .parent_done
    movzx eax, byte [r8 + rcx]
    or r10, rax
    inc rcx
    jmp .parent_loop
.parent_done:
    ; trace-id all-zero: bytes 3..34 are hex digits; '0' OR stays 0x30
    cmp r9, 0x30                    ; every byte was '0'
    je .invalid
    cmp r10, 0x30
    je .invalid
    ; copy 55 chars + NUL
    mov rdi, r12
    mov rsi, r8
    mov rcx, 55
    cld
    rep movsb
    mov byte [rdi], 0
    mov rax, 1
    jmp .exit
.next_line:
    ; advance to the next line
.scan:
    cmp byte [r13], 0
    je .invalid
    cmp byte [r13], 0x0D
    jne .inc
    cmp byte [r13 + 1], 0x0A
    je .advanced
.inc:
    inc r13
    jmp .scan
.advanced:
    add r13, 2
    ; blank line = end of headers
    cmp byte [r13], 0x0D
    jne .line
    cmp byte [r13 + 1], 0x0A
    je .invalid
    jmp .line
.invalid:
    xor eax, eax
    mov byte [r12], 0
.exit:
    pop r13
    pop r12
    pop rbx
    ret
.tp_name db "traceparent:"

; -----------------------------------------------------------------------------
; read_full_request: Reads from a socket until the header block is complete and
; Content-Length (if any) body bytes have arrived. Handles split TCP segments.
; Input:  RDI = socket fd, RSI = buffer, RDX = buffer capacity (incl. NUL room)
; Output: RAX = total bytes read (NUL-terminated buffer) or 0/negative on error.
; -----------------------------------------------------------------------------
read_full_request:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    ; fd
    mov r13, rsi                    ; buffer
    mov r14, rdx                    ; capacity
    xor r15, r15                    ; total bytes

.read_more:
    mov rax, 0                      ; sys_read
    mov rdi, r12
    lea rsi, [r13 + r15]
    mov rdx, r14
    sub rdx, r15
    dec rdx                         ; keep 1 byte for the NUL terminator
    jz .give_up
    syscall
    test rax, rax
    jle .give_up
    add r15, rax
    mov byte [r13 + r15], 0

    ; --- locate header terminator: CRLFCRLF, or lenient LFLF (non-conforming clients) ---
    xor rcx, rcx
.scan_hdr:
    lea rax, [rcx + 4]
    cmp rax, r15
    ja .scan_two
    cmp dword [r13 + rcx], 0x0A0D0A0D
    je .hdr_found4
.scan_two:
    lea rax, [rcx + 2]
    cmp rax, r15
    ja .read_more                   ; headers incomplete: read again
    cmp word [r13 + rcx], 0x0A0A
    je .hdr_found2
    inc rcx
    jmp .scan_hdr

.hdr_found4:
    lea rbx, [rcx + 4]               ; body start offset
    jmp .parse_cl
.hdr_found2:
    lea rbx, [rcx + 2]               ; body start offset
    jmp .parse_cl

.parse_cl:

    ; --- parse Content-Length (line-anchored, case-insensitive) ---
    xor rcx, rcx
.cl_line:
    cmp rcx, rbx
    jae .complete                   ; no Content-Length -> request ends at headers
    lea r9, [r13 + rcx]
    xor r8, r8
.cl_cmp:
    cmp r8, 15
    je .cl_match
    mov al, [r9 + r8]
    or al, 0x20
    mov dl, [.cl_name + r8]
    cmp al, dl
    jne .cl_skip_line
    inc r8
    jmp .cl_cmp
.cl_skip_line:
    cmp rcx, rbx
    jae .complete
    cmp byte [r13 + rcx], 0x0A
    je .cl_next_line
    inc rcx
    jmp .cl_skip_line
.cl_next_line:
    inc rcx
    jmp .cl_line

.cl_match:
    add rcx, 15
.cl_ws:
    cmp byte [r13 + rcx], ' '
    jne .cl_digits
    inc rcx
    jmp .cl_ws
.cl_digits:
    xor eax, eax
.cl_d_loop:
    movzx edx, byte [r13 + rcx]
    cmp dl, '0'
    jb .cl_done
    cmp dl, '9'
    ja .cl_done
    imul rax, rax, 10
    sub edx, '0'
    add rax, rdx
    inc rcx
    jmp .cl_d_loop
.cl_done:
    add rbx, rax                    ; required total = body start + content length
    cmp r15, rbx
    jae .complete
    jmp .read_more

.complete:
    mov rax, r15
    jmp .exit

.give_up:
    mov rax, r15
.exit:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

.cl_name db "content-length:"

; -----------------------------------------------------------------------------
; parse_query_params: Scans a buffer for KEY=VALUE pairs separated by '&'.
; Input:
;   RSI = Pointer to the start of the query string (just after the '?')
; -----------------------------------------------------------------------------
parse_query_params:
    push rbp
    mov rbp, rsp
    push rbx
    push r12

    mov rdi, rsi                ; RDI = Working pointer for the parser

.p_loop:
    mov al, [rdi]
    cmp al, ' '                 ; HTTP URI ends with a space
    je .p_done
    test al, al                 ; Or a null terminator
    jz .p_done

    ; --- 1. Check for 'prefix=' ---
    push rdi
    lea rsi, [p_prefix]
    call .match_key
    pop rdi
    test rax, rax
    jz .is_lim
    add rdi, 7                  ; Skip "prefix="
    mov r11, [fs:TLS_SELF]
    lea rsi, [r11 + TLS_Q_PREFIX]
    call .copy_val
    jmp .next_param

.is_lim:
    ; --- 2. Check for 'limit=' ---
    push rdi
    lea rsi, [p_limit]
    call .match_key
    pop rdi
    test rax, rax
    jz .is_st
    add rdi, 6                  ; Skip "limit="
    call .atoi_l
    jmp .next_param

.is_st:
    ; --- 3. Check for 'startkey=' ---
    push rdi
    lea rsi, [p_start]
    call .match_key
    pop rdi
    test rax, rax
    jz .next_param
    add rdi, 9                  ; Skip "startkey="
    mov r11, [fs:TLS_SELF]
    lea rsi, [r11 + TLS_Q_STARTKEY]
    call .copy_val

.next_param:
    ; Skip until we find '&' or ' '
.sk_l:
    mov al, [rdi]
    cmp al, '&'
    je .found_amp
    cmp al, ' '
    je .p_done
    test al, al
    jz .p_done
    inc rdi
    jmp .sk_l
.found_amp:
    inc rdi                     ; Move past '&'
    jmp .p_loop

.p_done:
    pop r12
    pop rbx
    leave
    ret

; --- Private Helper: String match ---
.match_key:
    push rsi
    push rdi
.mk_l:
    mov al, [rsi]
    test al, al
    jz .mk_ok
    cmp al, [rdi]
    jne .mk_fail
    inc rsi
    inc rdi
    jmp .mk_l
.mk_ok:
    pop rdi
    pop rsi
    mov rax, 1
    ret
.mk_fail:
    pop rdi
    pop rsi
    xor rax, rax
    ret

; --- Private Helper: Copy value to buffer ---
.copy_val:
    xor rcx, rcx
.cv_l:
    mov al, [rdi]
    cmp al, '&'
    je .cv_done
    cmp al, ' '
    je .cv_done
    test al, al
    jz .cv_done
    cmp rcx, 31                 ; Buffer safety limit for keys (32 bytes)
    jae .cv_done
    mov [rsi], al
    inc rdi
    inc rsi
    inc rcx
    jmp .cv_l
.cv_done:
    mov byte [rsi], 0           ; Null terminate the destination
    ret

; --- Private Helper: ASCII to Integer (32-bit) ---
.atoi_l:
    xor rax, rax
.at_l:
    movzx rcx, byte [rdi]
    cmp cl, '0'
    jb .at_done
    cmp cl, '9'
    ja .at_done
    sub cl, '0'
    imul rax, 10
    add rax, rcx
    inc rdi
    jmp .at_l
.at_done:
    cmp rax, 500                ; Safety cap: max 500 results
    jbe .at_save
    mov rax, 500
.at_save:
    mov [fs:TLS_Q_LIMIT], eax
    ret