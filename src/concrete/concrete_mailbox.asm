; -----------------------------------------------------------------------------
; Module: src/concrete/concrete_mailbox.asm
; Project: La Roca Micro-KV
; Responsibility: Anti-torn "KVR2" response mailboxes (Story 2.3):
;                 fenced CRC32C commit + multi-bit OFFSET_DIRTY wake-up.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern concrete_cfg
extern concrete_shm_base
extern concrete_publish_mask
extern calculate_crc32c

section .text
    global concrete_mailbox_prepare
    global concrete_mailbox_commit

; -----------------------------------------------------------------------------
; concrete_mailbox_prepare: zeroes this node's mailbox buffer and fills the
; 16-byte KVR2 header (CRC left at 0 for the commit phase).
; Input:  RDI = buffer (RESP_BLOCKS*64), RSI = req_id, RDX = op_code,
;         RCX = status, R8 = item_count
; Output: RAX = pointer to the body (buffer + 16)
; Clobbers: RAX, RCX, RDX, RSI, RDI, R8, R9, R11.
; -----------------------------------------------------------------------------
concrete_mailbox_prepare:
    push rdi
    push rsi
    push rdx
    push rcx
    push r8

    movzx r9, byte [concrete_cfg + CFG_RESP_BLOCKS]
    shl r9, 6
    xor eax, eax
    mov rcx, r9
    shr rcx, 3
    cld
    rep stosq

    pop r8
    pop rcx
    pop rdx
    pop rsi
    pop rdi

    mov [rdi + KVR2_OFF_REQ_ID], rsi
    mov [rdi + KVR2_OFF_OP], dl
    mov [rdi + KVR2_OFF_STATUS], cl
    mov [rdi + KVR2_OFF_ITEMS], r8b
    movzx eax, byte [concrete_cfg + CFG_NODE_ID]
    mov [rdi + KVR2_OFF_NODE], al

    lea rax, [rdi + 16]
    ret

; -----------------------------------------------------------------------------
; concrete_mailbox_commit: writes header+body to this node's mailbox range,
; stores the CRC32C last, then sets the multi-block dirty mask atomically and
; pokes the Concrete sidecar over UDP.
; Input: RDI = buffer prepared by concrete_mailbox_prepare.
; -----------------------------------------------------------------------------
concrete_mailbox_commit:
    push rbx
    push r12
    push r13
    mov r12, rdi

    movzx r13, byte [concrete_cfg + CFG_RESP_BLOCKS]
    shl r13, 6                     ; mailbox size in bytes

    ; CRC32C over [+4 .. end)
    lea rsi, [r12 + 4]
    mov rcx, r13
    sub rcx, 4
    call calculate_crc32c
    mov [r12], eax

    mov rbx, [concrete_shm_base]
    test rbx, rbx
    jz .done

    ; destination = shm + (RESP_BASE + node_id * RESP_BLOCKS) * 64
    movzx rcx, byte [concrete_cfg + CFG_RESP_BASE]
    movzx rdx, byte [concrete_cfg + CFG_NODE_ID]
    movzx r8, byte [concrete_cfg + CFG_RESP_BLOCKS]
    imul rdx, r8
    add rcx, rdx
    shl rcx, 6
    add rbx, rcx

    ; Copy everything except the CRC, then publish the CRC last.
    lea rdi, [rbx + 4]
    lea rsi, [r12 + 4]
    mov rcx, r13
    sub rcx, 4
    cld
    rep movsb

    sfence
    mov eax, [r12]
    mov [rbx], eax
    sfence

    ; Multi-block dirty bitmask in one atomic lock or.
    movzx rcx, byte [concrete_cfg + CFG_RESP_BLOCKS]
    mov rax, 1
    shl rax, cl
    dec rax
    movzx rcx, byte [concrete_cfg + CFG_RESP_BASE]
    movzx rdx, byte [concrete_cfg + CFG_NODE_ID]
    movzx r8, byte [concrete_cfg + CFG_RESP_BLOCKS]
    imul rdx, r8
    add rcx, rdx
    shl rax, cl
    mov rdi, rax
    call concrete_publish_mask

.done:
    pop r13
    pop r12
    pop rbx
    ret
