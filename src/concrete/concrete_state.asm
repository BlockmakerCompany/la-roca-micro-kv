; -----------------------------------------------------------------------------
; Module: src/concrete/concrete_state.asm
; Project: La Roca Micro-KV
; Responsibility: HTTP materialized state bridge (Story 1.3):
;                 - X-Concrete-Block header parsing inside the header block
;                 - post-commit 64-byte materialization into app SHM blocks
;                 - AVX2 anti-torn stabilized block reader + GET /state/N handler
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern concrete_cfg
extern concrete_shm_base
extern concrete_publish_block
extern handle_400

section .data
    hdr_x_block    db "x-concrete-block:"
    hdr_x_block_l  equ $ - hdr_x_block

    hdr_state_ok   db "HTTP/1.1 200 OK", 0x0D, 0x0A
                   db "Connection: keep-alive", 0x0D, 0x0A
                   db "Content-Type: application/octet-stream", 0x0D, 0x0A
                   db "Content-Length: 64", 0x0D, 0x0A, 0x0D, 0x0A
    len_state_ok   equ $ - hdr_state_ok
    hdr_state_503  db "HTTP/1.1 503 Service Unavailable", 0x0D, 0x0A
                   db "Connection: close", 0x0D, 0x0A
                   db "Content-Length: 0", 0x0D, 0x0A, 0x0D, 0x0A
    len_state_503  equ $ - hdr_state_503

section .bss
    concrete_has_avx2 resb 1

section .text
    global concrete_state_init
    global concrete_parse_block_header
    global concrete_materialize
    global concrete_read_block_stabilized
    global handle_state

; -----------------------------------------------------------------------------
; concrete_state_init: one-shot CPUID AVX2 capability probe.
; -----------------------------------------------------------------------------
concrete_state_init:
    push rbx
    push rcx
    push rdx
    mov byte [concrete_has_avx2], 0
    xor eax, eax
    cpuid
    cmp eax, 7
    jb .done
    mov eax, 7
    xor ecx, ecx
    cpuid
    test ebx, 1 << 5                 ; CPUID.(EAX=7,ECX=0):EBX.AVX2
    jz .done
    mov byte [concrete_has_avx2], 1
.done:
    pop rdx
    pop rcx
    pop rbx
    ret

; -----------------------------------------------------------------------------
; concrete_parse_block_header: RDI = raw request buffer.
; Returns RAX = block 0..63, -1 = header absent, -2 = malformed / > 63.
; Only the \r\n\r\n-bounded header block is inspected (body is never scanned).
; -----------------------------------------------------------------------------
concrete_parse_block_header:
    mov r8, rdi                    ; line start
.line:
    cmp byte [r8], 0
    je .absent
    xor rcx, rcx
.cmp:
    cmp rcx, hdr_x_block_l
    je .found
    mov al, [r8 + rcx]
    or al, 0x20
    mov dl, [hdr_x_block + rcx]
    cmp al, dl
    jne .skip_line
    inc rcx
    jmp .cmp

.skip_line:
    cmp byte [r8], 0
    je .absent
    cmp byte [r8], 0x0D
    jne .inc
    cmp byte [r8 + 1], 0x0A
    je .advance
.inc:
    inc r8
    jmp .skip_line
.advance:
    add r8, 2
    ; A blank line terminates the header block.
    cmp byte [r8], 0x0D
    jne .line
    cmp byte [r8 + 1], 0x0A
    je .absent
    jmp .line

.found:
    lea r9, [r8 + rcx]
.skip_ws:
    cmp byte [r9], ' '
    jne .digits
    inc r9
    jmp .skip_ws
.digits:
    xor eax, eax
    xor ecx, ecx
.d_loop:
    movzx edx, byte [r9]
    cmp dl, '0'
    jb .d_end
    cmp dl, '9'
    ja .d_end
    imul eax, eax, 10
    sub edx, '0'
    add eax, edx
    inc r9
    inc ecx
    jmp .d_loop
.d_end:
    test ecx, ecx
    jz .invalid
    cmp ecx, 2
    ja .invalid
    cmp byte [r9], 0x0D             ; header line must end here
    jne .invalid
    cmp eax, 63
    ja .invalid
    ret

.invalid:
    mov rax, -2
    ret
.absent:
    mov rax, -1
    ret

; -----------------------------------------------------------------------------
; concrete_materialize: RDI = block, RSI = value ptr, RDX = value length.
; Builds the padded 64-byte image in a stack scratch, then stores it as eight
; qwords in one tight sequence (minimizes the torn window observed by the
; stabilized reader), and finally publishes the dirty bit.
; No-op when the SHM bridge is disabled.
; -----------------------------------------------------------------------------
concrete_materialize:
    mov rax, [concrete_shm_base]
    test rax, rax
    jz .ret
    mov r8, rdi                    ; block
    mov r9, rsi                    ; src
    mov r10, rdx                   ; len

    sub rsp, 64
    ; zero-pad scratch
    mov rdi, rsp
    xor eax, eax
    mov rcx, 8
    cld
    rep stosq
    ; clamp + copy payload
    mov rcx, r10
    cmp rcx, 64
    jbe .len_ok
    mov rcx, 64
.len_ok:
    mov rdi, rsp
    mov rsi, r9
    rep movsb
    ; single tight 64-byte store into the block
    mov rdi, [concrete_shm_base]
    mov rax, r8
    shl rax, 6
    add rdi, rax
    mov rsi, rsp
    mov rcx, 8
    rep movsq
    add rsp, 64

    mov rdi, r8
    call concrete_publish_block
.ret:
    ret

; -----------------------------------------------------------------------------
; concrete_read_block_stabilized: RDI = 64-byte destination, RSI = block index.
; Two-pass read + lfence + compare; retries up to 3 times, then keeps the last
; snapshot. Uses two 256-bit AVX2 loads when available, else 8 qword double-read.
; Returns RAX = 0 stable, 1 fallback. Always issues vzeroupper on the AVX2 path.
; -----------------------------------------------------------------------------
concrete_read_block_stabilized:
    mov rax, [concrete_shm_base]
    test rax, rax
    jz .zero_out
    mov r8, rsi
    shl r8, 6
    add r8, rax                    ; r8 = source block

    cmp byte [concrete_has_avx2], 0
    je .scalar

    mov r9d, 3
.avx_retry:
    vmovdqu ymm0, [r8]
    vmovdqu ymm1, [r8 + 32]
    lfence
    vpcmpeqb ymm2, ymm0, [r8]
    vpcmpeqb ymm3, ymm1, [r8 + 32]
    vpmovmskb eax, ymm2
    vpmovmskb edx, ymm3
    and eax, edx
    cmp eax, 0xFFFFFFFF
    je .avx_store
    dec r9d
    jnz .avx_retry
.avx_store:
    vmovdqu [rdi], ymm0
    vmovdqu [rdi + 32], ymm1
    vzeroupper
    cmp eax, 0xFFFFFFFF
    sete al
    movzx eax, al
    xor eax, 1                     ; 0 when stable, 1 on fallback
    ret

.scalar:
    mov r9d, 3
.s_retry:
    mov rcx, 8
    mov r10, rdi
    mov r11, r8
.s_load:
    mov rax, [r11]
    mov [r10], rax
    add r11, 8
    add r10, 8
    loop .s_load
    lfence
    mov rcx, 8
    mov r10, rdi
    mov r11, r8
.s_cmp:
    mov rax, [r10]
    cmp rax, [r11]
    jne .s_unstable
    add r11, 8
    add r10, 8
    loop .s_cmp
    xor eax, eax
    ret
.s_unstable:
    dec r9d
    jnz .s_retry
    mov eax, 1                     ; latest snapshot kept in destination
    ret

.zero_out:
    push rdi
    xor eax, eax
    mov rcx, 8
    rep stosq
    pop rdi
    xor eax, eax
    ret

; -----------------------------------------------------------------------------
; handle_state: GET /state/N diagnostic reader. RDI = socket, RSI = request.
; N in 1..63 returns 64 raw bytes; 0 / >63 -> 400; bridge disabled -> 503.
; -----------------------------------------------------------------------------
handle_state:
    push rbx
    push r12
    push r13
    sub rsp, 80                    ; scratch: 64-byte block + alignment

    mov r12, rdi                   ; socket
    lea r8, [rsi + 11]              ; "GET /state/"
    xor eax, eax
    xor ecx, ecx
.parse:
    movzx edx, byte [r8]
    cmp dl, '0'
    jb .parsed
    cmp dl, '9'
    ja .parsed
    imul eax, eax, 10
    sub edx, '0'
    add eax, edx
    inc r8
    inc ecx
    cmp ecx, 3
    jb .parse
.parsed:
    test ecx, ecx
    jz .bad
    cmp byte [r8], ' '
    jne .bad
    test eax, eax
    jz .bad
    cmp eax, 63
    ja .bad
    mov r13d, eax

    cmp qword [concrete_shm_base], 0
    je .unavailable

    mov rdi, rsp
    mov rsi, r13
    call concrete_read_block_stabilized

    mov rax, 1
    mov rdi, r12
    lea rsi, [hdr_state_ok]
    mov rdx, len_state_ok
    syscall

    mov rax, 1
    mov rdi, r12
    mov rsi, rsp
    mov rdx, 64
    syscall
    jmp .done

.unavailable:
    mov rax, 1
    mov rdi, r12
    lea rsi, [hdr_state_503]
    mov rdx, len_state_503
    syscall
    mov byte [fs:TLS_KA_FLAG], 0    ; handler owns the close: stop keep-alive
    mov rax, 3                     ; close: bridge disabled
    mov rdi, r12
    syscall
    jmp .done

.bad:
    mov rdi, r12
    call handle_400

.done:
    add rsp, 80
    pop r13
    pop r12
    pop rbx
    ret
