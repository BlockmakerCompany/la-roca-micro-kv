; -----------------------------------------------------------------------------
; Module: src/concrete/concrete_dispatch.asm
; Project: La Roca Micro-KV
; Responsibility: Direct SWMR dispatch for "KVC2" commands (Story 2.2):
;                 lock-free seqlock GET/SCAN_PREFIX, futex-ring SET/DEL, and
;                 KVR2 completion mailboxes for Concrete-origin writes.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

; Must match src/core/worker.asm job layout.
%define JOB_OFF_REQ_ID  8216
%define JOB_OFF_KEYLEN  8224
%define JOB_OFF_VALLEN  8232

extern concrete_cfg
extern concrete_shm_base
extern concrete_mailbox_prepare
extern concrete_mailbox_commit
extern calculate_crc32c
extern enqueue_job_shm         ; non-blocking ring producer (worker.asm)
extern append_wal
extern btree_find
extern btree_search
extern btree_insert
extern btree_delete
extern compare_keys
extern get_shard_ptr
extern get_shard_index
extern shard_seq_read
extern shard_seq_inc
extern rt_key_size
extern rt_offset_len
extern rt_offset_val
extern rt_entry_size
extern kvm2_active, kvm2_shm_ops
extern kvm2_wal_lsn

section .bss
    dp_req      resq 1
    dp_op       resq 1
    dp_keylen   resq 1
    dp_vallen   resq 1
    dp_scanlim  resq 1
    cmd_key     resb 256
    scan_end    resq 1
    dp_resp_buf resb 1152
    wr_resp_buf resb 1152

section .text
    global concrete_dispatch_cmd
    global handle_set_shm
    global handle_del_shm

; -----------------------------------------------------------------------------
; concrete_dispatch_cmd: executes a validated KVC2 command.
; Input: RDI = req_id, RSI = op, RDX = key_len, RCX = val_len, R8 = scan_limit
; -----------------------------------------------------------------------------
concrete_dispatch_cmd:
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [dp_req], rdi
    mov [dp_op], rsi
    mov [dp_keylen], rdx
    mov [dp_vallen], rcx
    mov [dp_scanlim], r8
    TELEM_INC kvm2_shm_ops

    ; Zero-padded working key (B+Tree compares fixed rt_key_size bytes).
    lea rdi, [cmd_key]
    xor eax, eax
    mov rcx, 32
    cld
    rep stosq
    mov rax, [concrete_shm_base]
    movzx rdx, byte [concrete_cfg + CFG_PAYLOAD_BASE]
    shl rdx, 6
    add rax, rdx
    lea rsi, [rax]                  ; payload window
    lea rdi, [cmd_key]
    mov rcx, [dp_keylen]
    rep movsb

    mov rax, [dp_op]
    cmp rax, KVC2_OP_GET
    je .do_get
    cmp rax, KVC2_OP_SCAN
    je .do_scan
    cmp rax, KVC2_OP_SET
    je .do_write
    cmp rax, KVC2_OP_DEL
    je .do_write
    jmp .done

; ----------------------------------------------------------------- GET --------
.do_get:
    lea rsi, [cmd_key]
    call get_shard_ptr
    mov r12, rdx                   ; shard base
    lea rsi, [cmd_key]
    call get_shard_index
    mov r13, rax                   ; shard index
.read_retry:
    mov rdi, r13
    call shard_seq_read
    test al, 1
    jnz .read_retry
    push rax
    mov rdi, r12
    lea rsi, [cmd_key]
    call btree_find
    mov r14, rax                   ; slot
    mov rdi, r13
    call shard_seq_read
    pop rdx
    cmp rax, rdx
    jne .read_retry
    test r14, r14
    jz .get_notfound

    mov rdx, [rt_offset_len]
    movzx r15, word [r14 + rdx]
    mov rdx, [rt_offset_val]
    add r14, rdx                   ; value ptr

    lea rdi, [dp_resp_buf]
    mov rsi, [dp_req]
    mov rdx, KVC2_OP_GET
    mov rcx, KVR2_OK
    mov r8, 1
    call concrete_mailbox_prepare  ; RAX = body
    mov [rax], r15w                ; actual_val_len
    movzx rcx, byte [concrete_cfg + CFG_RESP_BLOCKS]
    shl rcx, 6
    sub rcx, 20                    ; header(16) + len fields(4)
    cmp r15, rcx
    jbe .get_copy
    mov byte [dp_resp_buf + KVR2_OFF_STATUS], KVR2_TRUNCATED
    mov r15, rcx
.get_copy:
    mov [rax + 2], r15w            ; copied_len
    lea rdi, [rax + 4]
    mov rsi, r14
    mov rcx, r15
    rep movsb
    jmp .commit_dp
.get_notfound:
    lea rdi, [dp_resp_buf]
    mov rsi, [dp_req]
    mov rdx, KVC2_OP_GET
    mov rcx, KVR2_NOT_FOUND
    xor r8, r8
    call concrete_mailbox_prepare
.commit_dp:
    lea rdi, [dp_resp_buf]
    call concrete_mailbox_commit
    jmp .done

; ----------------------------------------------------------------- SCAN -------
.do_scan:
    lea rsi, [cmd_key]
    call get_shard_ptr
    test rdx, rdx
    jz .scan_notfound
    mov r12, rdx
    lea rsi, [cmd_key]
    call get_shard_index
    mov r13, rax

    lea rdi, [dp_resp_buf]
    mov rsi, [dp_req]
    mov rdx, KVC2_OP_SCAN
    mov rcx, KVR2_OK
    xor r8, r8
    call concrete_mailbox_prepare
    mov r14, rax                   ; body cursor
    xor r15, r15                   ; item count
    movzx r9, byte [concrete_cfg + CFG_RESP_BLOCKS]
    shl r9, 6
    lea r9, [dp_resp_buf + r9]
    mov [scan_end], r9

.seq_wait:
    mov rdi, r13
    call shard_seq_read
    test al, 1
    jnz .seq_wait
    mov rdi, r12
    lea rsi, [cmd_key]
    call btree_search
    test rax, rax
    jz .scan_finish
    lea rbx, [r12 + rax]            ; leaf

    ; intra-leaf start index for the prefix
    xor r8, r8
    movzx r9, word [rbx + 1]
.find_start:
    cmp r8, r9
    jae .start_ok
    mov rax, r8
    imul rax, [rt_entry_size]
    lea rdi, [rbx + 19 + rax]
    lea rsi, [cmd_key]
    call compare_keys
    jbe .start_ok
    inc r8
    jmp .find_start
.start_ok:
    mov r11, r8                    ; current key index

.scan_leaf:
    movzx r10, word [rbx + 1]       ; keys in leaf
.scan_key:
    cmp r11, r10
    jae .scan_next_leaf
    mov rax, r11
    imul rax, [rt_entry_size]
    lea rsi, [rbx + 19 + rax]
    mov rdi, [dp_keylen]
    call .prefix_match
    test rax, rax
    jz .scan_finish                ; sorted: first mismatch ends the range
    xor rcx, rcx
.trim:
    cmp rcx, [rt_key_size]
    jae .trim_done
    cmp byte [rsi + rcx], 0
    je .trim_done
    inc rcx
    jmp .trim
.trim_done:
    lea rax, [r14 + 1]
    add rax, rcx
    cmp rax, [scan_end]
    ja .scan_finish
    mov [r14], cl
    inc r14
    mov rdi, r14
    rep movsb
    mov r14, rdi
    inc r15
    cmp qword [dp_scanlim], 0
    je .next_key
    cmp r15, [dp_scanlim]
    jae .scan_finish
.next_key:
    inc r11
    jmp .scan_key

.scan_next_leaf:
    mov rdi, r13
    call shard_seq_read
    test al, 1
    jnz .scan_next_leaf
    mov rax, [rbx + 11]             ; NODE_OFFSET_NEXT
    test rax, rax
    jz .scan_finish
    lea rbx, [r12 + rax]
    xor r11, r11
    jmp .scan_leaf

.scan_finish:
    mov [dp_resp_buf + KVR2_OFF_ITEMS], r15b
    jmp .commit_dp
.scan_notfound:
    lea rdi, [dp_resp_buf]
    mov rsi, [dp_req]
    mov rdx, KVC2_OP_SCAN
    mov rcx, KVR2_NOT_FOUND
    xor r8, r8
    call concrete_mailbox_prepare
    jmp .commit_dp

; ----------------------------------------------------------------- WRITE ------
.do_write:
    ; Translate KVC2 opcodes (2=SET, 3=DEL) to writer-ring opcodes (1=SET, 2=DEL).
    mov rsi, 1
    cmp qword [dp_op], KVC2_OP_SET
    je .ring_op_ready
    mov rsi, 2
.ring_op_ready:
    mov rdi, [dp_req]
    lea rdx, [cmd_key]
    mov rcx, [dp_keylen]
    mov rax, [concrete_shm_base]
    movzx r8, byte [concrete_cfg + CFG_PAYLOAD_BASE]
    shl r8, 6
    add r8, rax
    add r8, rcx                    ; value = payload + key_len
    mov r9, [dp_vallen]
    call enqueue_job_shm
    test rax, rax
    jz .done
    ; ring full: answer BACKPRESSURE without blocking the scanner.
    lea rdi, [dp_resp_buf]
    mov rsi, [dp_req]
    mov rdx, [dp_op]
    mov rcx, KVR2_BACKPRESSURE
    xor r8, r8
    call concrete_mailbox_prepare
    jmp .commit_dp

.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Prefix match: RSI = stored key, RDI = prefix length, cmd_key = prefix.
; Returns RAX = 1 match, 0 mismatch. Clobbers RAX, RCX.
.prefix_match:
    xor rcx, rcx
.pm_loop:
    cmp rcx, rdi
    jae .pm_ok
    mov al, [rsi + rcx]
    cmp al, [cmd_key + rcx]
    jne .pm_fail
    inc rcx
    jmp .pm_loop
.pm_ok:
    mov eax, 1
    ret
.pm_fail:
    xor eax, eax
    ret

; -----------------------------------------------------------------------------
; handle_set_shm: Writer-thread SET for a CONCRETE job. RDI = job pointer.
; WAL O_DSYNC -> seqlock -> B+Tree insert -> KVR2 mailbox (OK + LSN | 507).
; -----------------------------------------------------------------------------
handle_set_shm:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi

    lea rsi, [r12 + 16]
    call get_shard_ptr
    mov r13, rdx

    mov rdi, 1                     ; SET
    lea rsi, [r12 + 16]
    lea rdx, [r12 + 48]
    mov rcx, [r12 + JOB_OFF_VALLEN]
    call append_wal

    lea rsi, [r12 + 16]
    call get_shard_index
    mov r14, rax
    mov rdi, r14
    call shard_seq_inc
    mov rdi, r13
    lea rsi, [r12 + 16]
    lea rdx, [r12 + 48]
    mov rcx, [r12 + JOB_OFF_VALLEN]
    call btree_insert
    mov r15, rax
    mov rdi, r14
    call shard_seq_inc

    lea rdi, [wr_resp_buf]
    mov rsi, [r12 + JOB_OFF_REQ_ID]
    mov rdx, KVC2_OP_SET
    test r15, r15
    jz .set_full
    mov rcx, KVR2_OK
    xor r8, r8
    call concrete_mailbox_prepare
    mov rdx, [kvm2_wal_lsn]
    mov [rax], rdx                 ; committed_lsn
    jmp .set_commit
.set_full:
    mov rcx, KVR2_STORAGE_FULL
    xor r8, r8
    call concrete_mailbox_prepare
.set_commit:
    lea rdi, [wr_resp_buf]
    call concrete_mailbox_commit
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; handle_del_shm: Writer-thread DEL for a CONCRETE job. RDI = job pointer.
; -----------------------------------------------------------------------------
handle_del_shm:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi

    lea rsi, [r12 + 16]
    call get_shard_ptr
    mov r13, rdx

    mov rdi, 2                     ; DEL
    lea rsi, [r12 + 16]
    xor rdx, rdx
    xor rcx, rcx
    call append_wal

    lea rsi, [r12 + 16]
    call get_shard_index
    mov r14, rax
    mov rdi, r14
    call shard_seq_inc
    mov rdi, r13
    lea rsi, [r12 + 16]
    call btree_delete
    mov rbx, rax
    mov rdi, r14
    call shard_seq_inc

    lea rdi, [wr_resp_buf]
    mov rsi, [r12 + JOB_OFF_REQ_ID]
    mov rdx, KVC2_OP_DEL
    test rbx, rbx
    jz .del_miss
    mov rcx, KVR2_OK
    xor r8, r8
    call concrete_mailbox_prepare
    mov rdx, [kvm2_wal_lsn]
    mov [rax], rdx
    jmp .del_commit
.del_miss:
    mov rcx, KVR2_NOT_FOUND
    xor r8, r8
    call concrete_mailbox_prepare
.del_commit:
    lea rdi, [wr_resp_buf]
    call concrete_mailbox_commit
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
