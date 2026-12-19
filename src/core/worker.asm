; -----------------------------------------------------------------------------
; Module: src/core/worker.asm
; Project: La Roca Micro-KV
; Responsibility: The Writer Thread (Consumer) and Ring Buffer logic.
;                 Manages async handoff with Reader Threads using a
;                 futex-based multi-producer / single-consumer pair.
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

; --- Telemetry Macro (no-op) ---
%macro DEBUG_LOG 1
%endmacro

extern handle_set
extern handle_del
extern handle_set_shm           ; Concrete-origin SET (Story 2.2)
extern handle_del_shm           ; Concrete-origin DEL (Story 2.2)
extern flush_all_shards     ; 🛡️ GROUP COMMIT: batch msync of all shards
extern kvm2_active, kvm2_err_5xx

; --- Futex / Queue constants ---
%define SYS_FUTEX       202
%define FUTEX_WAIT      0
%define FUTEX_WAKE      1
%define QUEUE_CAPACITY  64
%define QUEUE_MASK      63
%define JOB_SIZE        8240
%define JOB_OFF_SOURCE  8208    ; qword: 0 = HTTP_FD, 1 = CONCRETE_SHM
%define JOB_OFF_REQ_ID  8216    ; qword: KVC2 req_id (SHM origin)
%define JOB_OFF_KEYLEN  8224    ; qword
%define JOB_OFF_VALLEN  8232    ; qword
%define FLUSH_EVERY     128       ; group-commit: msync shards every N writes (MS_ASYNC).
                                  ; Durability per-write is already guaranteed by the O_DSYNC WAL;
                                  ; raising this only defers the (now non-blocking) shard writeback,
                                  ; so a higher N keeps the hot write path clear longer. If the
                                  ; process dies between flushes, dirty pages are replayed from WAL.

section .data
    ; struct timespec { tv_sec; tv_nsec } — RELATIVE timeout for FUTEX_WAIT.
    ; Bounds the producer's wait on a full queue (so a dead writer can't hang the
    ; readers forever) and gives the writer a periodic idle wakeup.
    wait_timeout dq 1, 0          ; 1 second
    wait_timeout_5ms dq 0, 5000000 ; bounded producer wait before load shedding

    extern http_shed_on_full

    msg_503_shed db "HTTP/1.1 503 Service Unavailable", 0x0D, 0x0A
                 db "Retry-After: 1", 0x0D, 0x0A
                 db "Connection: close", 0x0D, 0x0A
                 db "Content-Type: application/json", 0x0D, 0x0A
                 db "Content-Length: 33", 0x0D, 0x0A, 0x0D, 0x0A
                 db '{"error":"RING_BUFFER_SATURATED"}'
    len_503_shed equ $ - msg_503_shed

section .bss
    global queue_head
    global queue_tail
    global job_queue

    queue_head    resq 1
    queue_tail    resq 1
    producer_lock resd 1
    dirty_count   resq 1          ; writes since last group commit

    ; Array of 64 Jobs. Each job is 8240 bytes (64 * 8240 = 527360 bytes)
    job_queue     resb 527360

section .text
    global writer_entry_point
    global enqueue_job
    global enqueue_job_shm

; =============================================================================
; PRODUCER SPINLOCK HELPERS
; =============================================================================
acquire_producer_lock:
.try_acquire:
    mov eax, 1
    xchg eax, [producer_lock]
    test eax, eax
    jz .acquired
.spin:
    pause
    cmp dword [producer_lock], 0
    jne .spin
    jmp .try_acquire
.acquired:
    ret

release_producer_lock:
    mov dword [producer_lock], 0
    ret

; =============================================================================
; THE CONSUMER: WRITER THREAD MAIN LOOP
; =============================================================================
writer_entry_point:
.writer_poll:
    mov rax, [queue_head]
    mov rbx, [queue_tail]
    cmp rax, rbx
    je .writer_wait           ; Empty queue: sleep on queue_tail

    mov rdx, rax
    and rdx, QUEUE_MASK
    imul rdx, JOB_SIZE
    lea r14, [job_queue + rdx]

    mov rdx, [r14]            ; FD
    mov r12, [r14 + 8]        ; Opcode

    ; Concrete-origin jobs carry key+value inline and answer via KVR2.
    cmp qword [r14 + JOB_OFF_SOURCE], 1
    je .shm_job

    lea rsi, [r14 + 16]       ; Buffer

    cmp r12, 1
    je .do_set
    cmp r12, 2
    je .do_del
    jmp .job_done

.shm_job:
    mov rdi, r14
    cmp r12, 1
    jne .shm_del
    call handle_set_shm
    jmp .job_done
.shm_del:
    call handle_del_shm
    jmp .job_done

.do_set:
    call handle_set
    jmp .job_done

.do_del:
    call handle_del

.job_done:
    lock inc qword [queue_head]
    ; Wake any producer blocked on a full queue (waiting on queue_head).
    mov rax, SYS_FUTEX
    lea rdi, [queue_head]
    mov rsi, FUTEX_WAKE
    mov rdx, 1
    xor r10, r10
    syscall

    ; 🛡️ GROUP COMMIT: batch-flush the shard mmaps every FLUSH_EVERY writes.
    inc qword [dirty_count]
    cmp qword [dirty_count], FLUSH_EVERY
    jb .skip_flush
    call flush_all_shards
    mov qword [dirty_count], 0
.skip_flush:

    jmp .writer_poll

.writer_wait:
    ; Sleep until a producer wakes us on queue_tail. RBX still holds the tail
    ; value we observed; if a producer advances tail before we sleep, FUTEX_WAIT
    ; returns EAGAIN immediately (no lost wakeup). The timeout bounds the wait
    ; and gives a periodic idle wakeup (we re-check the queue either way).
    mov rax, SYS_FUTEX
    lea rdi, [queue_tail]
    mov rsi, FUTEX_WAIT
    mov rdx, rbx              ; expected value = current tail
    lea r10, [wait_timeout]   ; bounded wait (1s)
    syscall
    jmp .writer_poll

; =============================================================================
; THE PRODUCER: ENQUEUE FUNCTION (Called concurrently by Reader Threads)
; =============================================================================
enqueue_job:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14

    mov r12, rdi              ; FD
    mov r13, rsi              ; Opcode
    mov r14, rdx              ; Buffer

.enqueue_retry:
    call acquire_producer_lock

    mov rax, [queue_tail]
    mov rbx, [queue_head]
    mov rcx, rax
    sub rcx, rbx
    cmp rcx, QUEUE_CAPACITY
    jb .slot_ready

    ; Queue is full: release lock before sleeping to avoid blocking other producers
    call release_producer_lock

    ; Bounded wait (5ms). Never block the event loop indefinitely on a full ring.
    mov rax, SYS_FUTEX
    lea rdi, [queue_head]
    mov rsi, FUTEX_WAIT
    mov rdx, rbx              ; expected value = current head
    lea r10, [wait_timeout_5ms]
    syscall

    ; One more chance after the bounded wait.
    call acquire_producer_lock
    mov rax, [queue_tail]
    mov rbx, [queue_head]
    mov rcx, rax
    sub rcx, rbx
    cmp rcx, QUEUE_CAPACITY
    jb .slot_ready
    call release_producer_lock

    ; Still saturated: deterministic load shedding (503) or legacy drop.
    cmp byte [http_shed_on_full], 0
    je .give_up

    TELEM_INC kvm2_err_5xx
    mov rax, 1
    mov rdi, r12
    lea rsi, [msg_503_shed]
    mov rdx, len_503_shed
    syscall
    ; Leave the socket to the reader loop, which closes it (no handoff, no KA).
    mov byte [fs:TLS_KA_FLAG], 0
    jmp .exit_shed

.give_up:
    ; Do NOT set TLS_ASYNC_HANDOFF: the reader sees 0 and closes the socket
    ; itself instead of waiting on a writer that is no longer draining.
.exit_shed:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.slot_ready:
    ; RAX = current queue_tail
    mov rdx, rax
    and rdx, QUEUE_MASK
    imul rdx, JOB_SIZE
    lea rbx, [job_queue + rdx]

    mov [rbx], r12            ; FD
    mov [rbx + 8], r13        ; Opcode
    mov qword [rbx + JOB_OFF_SOURCE], 0  ; HTTP origin

    lea rdi, [rbx + 16]
    mov rsi, r14
    mov rcx, 1024             ; 1024 qwords = 8192 bytes
    cld
    rep movsq

    lock inc qword [queue_tail]

    ; Release producer lock now that slot is populated and tail is updated
    call release_producer_lock

    ; Wake the writer (it may be sleeping on queue_tail).
    mov rax, SYS_FUTEX
    lea rdi, [queue_tail]
    mov rsi, FUTEX_WAKE
    mov rdx, 1
    xor r10, r10
    syscall

    mov byte [fs:TLS_ASYNC_HANDOFF], 1

    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

; =============================================================================
; enqueue_job_shm: non-blocking producer used by the "KVC2" data plane.
; Input:  RDI = req_id, RSI = opcode (1=SET, 2=DEL), RDX = key ptr,
;         RCX = key_len, R8 = value ptr, R9 = value_len
; Output: RAX = 0 enqueued, 1 ring full (caller answers KVR2 BACKPRESSURE)
; Never sleeps on FUTEX_WAIT: the 1ms scanner thread must stay non-blocking.
; =============================================================================
enqueue_job_shm:
    push rbp
    mov rbp, rsp
    sub rsp, 16
    mov [rbp - 8], r8            ; value pointer
    mov [rbp - 16], r9           ; value length
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r12, rdi                ; req_id
    mov r13, rsi                ; opcode
    mov r14, rdx                ; key pointer
    mov r15, rcx                ; key length

    call acquire_producer_lock

    mov rax, [queue_tail]
    mov rbx, [queue_head]
    mov rcx, rax
    sub rcx, rbx
    cmp rcx, QUEUE_CAPACITY
    jb .slot_ready

    call release_producer_lock
    mov rax, 1                  ; ring full -> backpressure
    jmp .exit

.slot_ready:
    mov rdx, rax
    and rdx, QUEUE_MASK
    imul rdx, JOB_SIZE
    lea rbx, [job_queue + rdx]

    mov qword [rbx], 0          ; no socket
    mov [rbx + 8], r13

    ; Key area: zero 32 bytes, then copy key_len bytes.
    lea rdi, [rbx + 16]
    xor eax, eax
    mov rcx, 4
    cld
    rep stosq
    lea rdi, [rbx + 16]
    mov rsi, r14
    mov rcx, r15
    rep movsb

    ; Value area.
    lea rdi, [rbx + 48]
    mov rsi, [rbp - 8]
    mov rcx, [rbp - 16]
    rep movsb

    mov qword [rbx + JOB_OFF_SOURCE], 1
    mov [rbx + JOB_OFF_REQ_ID], r12
    mov [rbx + JOB_OFF_KEYLEN], r15
    mov rax, [rbp - 16]
    mov [rbx + JOB_OFF_VALLEN], rax

    lock inc qword [queue_tail]
    call release_producer_lock

    mov rax, SYS_FUTEX
    lea rdi, [queue_tail]
    mov rsi, FUTEX_WAKE
    mov rdx, 1
    xor r10, r10
    syscall

    xor rax, rax
.exit:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
