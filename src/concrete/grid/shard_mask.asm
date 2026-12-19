; -----------------------------------------------------------------------------
; Module: src/concrete/grid/shard_mask.asm
; Project: La Roca Micro-KV
; Responsibility: 27-bit alphabetical shard ownership mask parser and
;                 split-brain recovery guard (exit 4 on foreign persisted data).
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern concrete_env_get
extern concrete_fatal
extern concrete_cfg

section .data
    env_shard_mask db "ROCK_SHARD_MASK=", 0
    msg_bad_mask   db "ERROR: invalid ROCK_SHARD_MASK (expected hex or a-z,misc ranges)", 0x0A
    msg_bad_mask_l equ $ - msg_bad_mask
    msg_unowned    db "FATAL: persisted data found for unowned shard (exit 4)", 0x0A
    msg_unowned_l  equ $ - msg_unowned

section .bss
    mask_segment    resb 128
    mask_list_start resq 1

section .text
    global shard_mask_init
    global shard_mask_owns
    global shard_mask_check

; -----------------------------------------------------------------------------
; shard_mask_init: default 0x07FFFFFF, overridden by ROCK_SHARD_MASK.
; Grammar: "0x1FF" | "a-i,j-r,s-z,misc" | "z" | single letters.
; -----------------------------------------------------------------------------
shard_mask_init:
    push rbx
    push r12
    push r13
    mov dword [concrete_cfg + CFG_SHARD_MASK], 0x07FFFFFF

    lea rdi, [env_shard_mask]
    call concrete_env_get
    test rax, rax
    jz .done

    mov r12, rax                    ; cursor
    xor r13, r13                    ; mask accumulator

    ; --- "auto": evenly partition the 27 shards across CFG_NODES nodes ---
    cmp dword [r12], 0x6F747561      ; "auto"
    jne .check_list
    cmp byte [r12 + 4], 0
    jne .check_list
    movzx r8d, byte [concrete_cfg + CFG_NODE_ID]
    movzx r9d, byte [concrete_cfg + CFG_NODES]
    test r9d, r9d
    jnz .auto_n
    mov r9d, 1
.auto_n:
    cmp r9d, 27
    jbe .auto_ok
    mov r9d, 27
.auto_ok:
    cmp r8d, r9d
    jae .bad
    mov eax, r8d
    imul eax, eax, 27
    xor edx, edx
    div r9d
    mov r10d, eax                   ; start
    mov eax, r8d
    inc eax
    imul eax, eax, 27
    xor edx, edx
    div r9d
    mov r11d, eax                   ; end + 1
    mov eax, 1
    mov ecx, r11d
    shl eax, cl
    dec eax
    mov ebx, eax
    mov eax, 1
    mov ecx, r10d
    shl eax, cl
    dec eax
    not eax
    and ebx, eax
    test ebx, ebx
    jz .bad
    mov r13d, ebx
    jmp .store

.check_list:
    ; --- "m0|m1|...": per-node list selected by ROCK_NODE_ID ---
    mov rbx, r12
.scan_pipe:
    mov al, [rbx]
    test al, al
    jz .hex_form
    cmp al, '|'
    je .has_pipe
    inc rbx
    jmp .scan_pipe
.has_pipe:
    mov [mask_list_start], r12
    movzx r8d, byte [concrete_cfg + CFG_NODE_ID]
.seg_advance:
    test r8d, r8d
    jz .seg_copy
.seg_find:
    mov al, [r12]
    test al, al
    jz .seg_wrap
    cmp al, '|'
    je .seg_skip
    inc r12
    jmp .seg_find
.seg_skip:
    inc r12
    dec r8d
    jmp .seg_advance
.seg_wrap:
    ; fewer segments than the node id: fall back to the first segment
    mov r12, [mask_list_start]
    jmp .seg_copy
.seg_copy:
    lea rdi, [mask_segment]
    mov rcx, 63
.seg_loop:
    mov al, [r12]
    test al, al
    jz .seg_end
    cmp al, '|'
    je .seg_end
    mov [rdi], al
    inc rdi
    inc r12
    dec rcx
    jnz .seg_loop
.seg_end:
    mov byte [rdi], 0
    lea r12, [mask_segment]

.hex_form:
    ; Hex form?
    cmp byte [r12], '0'
    jne .alpha_form
    mov al, [r12 + 1]
    or al, 0x20
    cmp al, 'x'
    jne .alpha_form

    add r12, 2
    xor rcx, rcx                    ; digit count
.hex_loop:
    movzx eax, byte [r12]
    test al, al
    jz .hex_end
    cmp al, '0'
    jb .bad
    cmp al, '9'
    jbe .hex_digit
    or al, 0x20
    cmp al, 'a'
    jb .bad
    cmp al, 'f'
    ja .bad
    sub eax, 'a' - 10
    jmp .hex_acc
.hex_digit:
    sub eax, '0'
.hex_acc:
    shl r13, 4
    or r13, rax
    test r13, 0xFFFFFFFFF8000000    ; bits >= 27
    jnz .bad
    inc rcx
    inc r12
    jmp .hex_loop
.hex_end:
    test rcx, rcx
    jz .bad
    test r13, r13
    jz .bad
    jmp .store

.alpha_form:
.token:
    movzx eax, byte [r12]
    test al, al
    jz .alpha_end
    ; "misc" -> bit 26
    cmp dword [r12], 0x6373696D    ; "misc"
    jne .letter
    cmp byte [r12 + 4], 0
    je .misc_ok
    cmp byte [r12 + 4], ','
    jne .bad
.misc_ok:
    bts r13, 26
    add r12, 4
    jmp .after_item

.letter:
    ; 'a'..'z' (case-insensitive)
    or al, 0x20
    cmp al, 'a'
    jb .bad
    cmp al, 'z'
    ja .bad
    sub eax, 'a'
    mov ebx, eax                    ; start bit
    inc r12
    cmp byte [r12], '-'
    jne .single
    ; range a-i
    inc r12
    movzx ecx, byte [r12]
    or cl, 0x20
    cmp cl, 'a'
    jb .bad
    cmp cl, 'z'
    ja .bad
    sub ecx, 'a'
    cmp ecx, ebx
    jb .bad                      ; inverted range z-a
    inc r12
.range_loop:
    bts r13, rbx
    cmp ebx, ecx
    je .after_item
    inc ebx
    jmp .range_loop
.single:
    bts r13, rbx

.after_item:
    mov al, [r12]
    test al, al
    jz .alpha_end
    cmp al, ','
    jne .bad
    inc r12
    cmp byte [r12], 0
    je .bad                      ; trailing comma
    jmp .token
.alpha_end:
    test r13, r13
    jz .bad

.store:
    mov [concrete_cfg + CFG_SHARD_MASK], r13d
.done:
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    lea rdi, [msg_bad_mask]
    mov rsi, msg_bad_mask_l
    mov rdx, 1
    jmp concrete_fatal

; -----------------------------------------------------------------------------
; shard_mask_owns: RDI = shard index 0..26. Returns RAX = 1 owned, 0 not.
; -----------------------------------------------------------------------------
shard_mask_owns:
    bt dword [concrete_cfg + CFG_SHARD_MASK], edi
    setc al
    movzx rax, al
    ret

; -----------------------------------------------------------------------------
; shard_mask_check: RDI = shard index. Exits 4 when persisted data belongs to
; a shard this node does not own (split-brain / swapped volume guard).
; -----------------------------------------------------------------------------
shard_mask_check:
    bt dword [concrete_cfg + CFG_SHARD_MASK], edi
    jnc .unowned
    ret
.unowned:
    lea rdi, [msg_unowned]
    mov rsi, msg_unowned_l
    mov rdx, 4
    jmp concrete_fatal
