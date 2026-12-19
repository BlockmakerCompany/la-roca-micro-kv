; -----------------------------------------------------------------------------
; Module: src/concrete/grid/grid_route.asm
; Project: La Roca Micro-KV
; Responsibility: Pressure-aware 307 Temporary Redirect routing, orphan-shard
;                 503 guard and GET /meta topology JSON (Story 3.3).
; -----------------------------------------------------------------------------
%include "config.inc"
%include "concrete.inc"

extern concrete_cfg
extern get_shard_index
extern rt_port
extern db_ptrs
extern kvm2_wal_lsn
extern grid_enabled, grid_draining, grid_self_state, grid_self_util
extern grid_peers_alive, grid_peers_state, grid_peers_shard
extern grid_peers_ip, grid_peers_port, grid_peers_util
extern grid_peers_keys, grid_peers_lsn

section .data
    s_307       db "HTTP/1.1 307 Temporary Redirect", 13, 10, 0
    s_location  db "Location: http://", 0
    s_colon     db ":", 0
    s_owner     db "X-Owner-Node: ", 0
    s_tp        db "traceparent: ", 0
    s_crlf      db 13, 10, 0
    s_crlf2     db 13, 10, 13, 10, 0
    s_cl0       db "Content-Length: 0", 13, 10, 13, 10, 0

    s_503       db "HTTP/1.1 503 Service Unavailable", 13, 10
                db "Connection: close", 13, 10
                db "Content-Type: application/json", 13, 10
                db "Content-Length: ", 0
    s_503_b1    db '{"error":"SHARD_UNAVAILABLE","shard":', 0
    s_503_b2    db "}", 0

    s_meta_hdr  db "HTTP/1.1 200 OK", 13, 10
                db "Content-Type: application/json", 13, 10
                db "Connection: close", 13, 10, 13, 10, 0
    s_meta_g    db '{"grid":true,"self":', 0
    s_meta_c    db ',"cluster_size":', 0
    s_meta_n    db ',"nodes":[', 0
    s_meta_s    db '{"grid":false,"self":0,"cluster_size":1,"shard_mask":"', 0
    s_meta_s2   db '","keys":', 0
    s_meta_s3   db ',"lsn":', 0
    s_meta_s4   db ',"util":', 0
    s_meta_end_g db ']}', 0x0A, 0
    s_meta_end_s db '}', 0x0A, 0
    s_node_id   db '{"id":', 0
    s_node_st   db ',"state":"', 0
    s_node_ip   db '","ip":"', 0
    s_node_port db '","port":', 0
    s_node_mask db ',"shard_mask":"', 0
    s_node_sh   db '","shards":"', 0
    s_node_keys db '","keys":', 0
    s_node_lsn  db ',"lsn":', 0
    s_node_util db ',"util":', 0
    s_node_close db '}', 0
    s_state_on  db "online", 0
    s_state_dr  db "draining", 0
    s_state_pr  db "pressure", 0
    s_misc      db "misc", 0

section .bss
    grid_rr resd 1

section .text
    global grid_route_request
    global grid_select_owner
    global handle_meta

; -----------------------------------------------------------------------------
; grid_route_request: RDI = socket fd, RSI = raw request buffer.
; Returns RAX = 1 when it answered (307/503) and closed the socket, 0 to
; continue local handling.
; -----------------------------------------------------------------------------
grid_route_request:
    cmp byte [grid_enabled], 0
    je .continue
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 2112                  ; [0..1023] URI, [1024..1535] body, [1536..] response
    mov r12, rdi                   ; socket
    mov r13, rsi                   ; request

    mov rdi, r13
    call gr_extract_key
    test rax, rax
    jz .not_handled
    mov rsi, rax
    call get_shard_index
    mov r14, rax                   ; shard index

    bt dword [concrete_cfg + CFG_SHARD_MASK], r14d
    jnc .need_owner
    cmp byte [grid_draining], 0
    jne .need_owner
    xor eax, eax                   ; owned and healthy: serve locally
    jmp .exit

.need_owner:
    mov edi, r14d
    call grid_select_owner
    cmp rax, -1
    je .send_503
    mov r15, rax                   ; owner node id

    ; --- copy the original URI (verb-delimited) ---
    mov rsi, r13
.find_uri:
    mov al, [rsi]
    test al, al
    jz .not_handled
    cmp al, ' '
    je .uri_start
    inc rsi
    jmp .find_uri
.uri_start:
    inc rsi
    lea rdi, [rsp]
    xor rcx, rcx
.copy_uri:
    mov al, [rsi]
    test al, al
    jz .uri_done
    cmp al, ' '
    je .uri_done
    cmp rcx, 1023
    jae .uri_done
    mov [rdi + rcx], al
    inc rcx
    inc rsi
    jmp .copy_uri
.uri_done:
    mov byte [rdi + rcx], 0

    ; --- 307 response ---
    lea rdi, [rsp + 1536]
    lea rsi, [s_307]
    call gr_append_z
    lea rsi, [s_location]
    call gr_append_z
    mov esi, [grid_peers_ip + r15*4]
    call gr_append_ip
    lea rsi, [s_colon]
    call gr_append_z
    movzx esi, word [grid_peers_port + r15*2]
    mov eax, esi
    xchg al, ah
    movzx esi, ax
    call gr_append_u64
    lea rsi, [rsp]
    call gr_append_z
    lea rsi, [s_crlf]
    call gr_append_z
    lea rsi, [s_owner]
    call gr_append_z
    mov rsi, r15
    call gr_append_u64
    lea rsi, [s_crlf]
    call gr_append_z

    ; W3C traceparent echo on grid redirects (validated in the reader loop).
    mov r11, [fs:TLS_SELF]
    cmp byte [r11 + TLS_TP_VALID], 0
    je .no_tp
    lea rsi, [s_tp]
    call gr_append_z
    mov rsi, [fs:TLS_SELF]
    add rsi, TLS_TRACEPARENT
    call gr_append_z
    lea rsi, [s_crlf]
    call gr_append_z
.no_tp:

    lea rsi, [s_cl0]
    call gr_append_z
    jmp .write_and_close

.send_503:
    ; body first (to know Content-Length), then header + body
    lea rdi, [rsp + 1024]
    lea rsi, [s_503_b1]
    call gr_append_z
    mov rsi, r14
    call gr_append_u64
    lea rsi, [s_503_b2]
    call gr_append_z
    mov r15, rdi
    sub r15, rsp
    sub r15, 1024                  ; body length

    lea rdi, [rsp + 1536]
    lea rsi, [s_503]
    call gr_append_z
    mov rsi, r15
    call gr_append_u64
    lea rsi, [s_crlf2]
    call gr_append_z
    lea rsi, [rsp + 1024]
    mov rcx, r15
    rep movsb

.write_and_close:
    mov rdx, rdi
    lea rax, [rsp + 1536]
    sub rdx, rax
    mov rax, 1
    mov rdi, r12
    lea rsi, [rsp + 1536]
    syscall

    mov byte [fs:TLS_KA_FLAG], 0    ; handler owns the close: stop keep-alive
    mov rax, 3
    mov rdi, r12
    syscall
    mov eax, 1
.exit:
    add rsp, 2112
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.not_handled:
    xor eax, eax
    jmp .exit
.continue:
    xor eax, eax
    ret

; -----------------------------------------------------------------------------
; gr_extract_key: RDI = request. RAX = key/prefix pointer or 0.
; -----------------------------------------------------------------------------
gr_extract_key:
    mov rsi, rdi
.find_space:
    mov al, [rsi]
    test al, al
    jz .none
    cmp al, ' '
    je .after
    inc rsi
    jmp .find_space
.after:
    inc rsi
    cmp dword [rsi], 0x79656B2F     ; "/key"
    jne .none
    mov al, [rsi + 5]
    cmp al, '/'
    je .key_path
    cmp al, '?'
    jne .none
    add rsi, 6
.param:
    mov al, [rsi]
    test al, al
    jz .none
    cmp al, ' '
    je .none
    mov rax, [rsi]
    mov rcx, 0x00FFFFFFFFFFFFFF
    and rax, rcx
    mov rcx, 0x3D786966657270      ; "prefix="
    cmp rax, rcx
    je .prefix
    cmp al, '&'
    je .amp
    inc rsi
    jmp .param
.amp:
    inc rsi
    jmp .param
.prefix:
    lea rax, [rsi + 7]
    cmp byte [rax], 0
    je .none
    cmp byte [rax], ' '
    je .none
    cmp byte [rax], '&'
    je .none
    ret
.key_path:
    lea rax, [rsi + 6]
    cmp byte [rax], 0
    je .none
    cmp byte [rax], ' '
    je .none
    ret
.none:
    xor rax, rax
    ret

; -----------------------------------------------------------------------------
; grid_select_owner: EDI = shard idx. RAX = best live owner node or -1.
; Filters ALIVE + ONLINE + not DRAINING + shard advertised; scores
; util + (PRESSURE ? 1000 : 0); round-robin tie-break.
; -----------------------------------------------------------------------------
grid_select_owner:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13d, edi
    mov eax, [grid_rr]
    inc dword [grid_rr]
    mov r14d, eax                  ; request counter
    mov r15, -1                    ; best node
    mov ebx, 0x7FFFFFFF            ; best score
    xor r12, r12
.loop:
    cmp r12, 16
    jae .done
    ; Never redirect onto ourselves: if we owned it we already served locally.
    movzx eax, byte [concrete_cfg + CFG_NODE_ID]
    cmp r12, rax
    je .next
    cmp byte [grid_peers_alive + r12], 0
    je .next
    movzx r8d, byte [grid_peers_state + r12]
    test r8d, KVGR_STATE_ONLINE
    jz .next
    test r8d, KVGR_STATE_DRAINING
    jnz .next
    bt dword [grid_peers_shard + r12*4], r13d
    jnc .next
    movzx eax, word [grid_peers_util + r12*2]
    test r8d, KVGR_STATE_PRESSURE
    jz .score
    add eax, 1000
.score:
    cmp eax, ebx
    jb .better
    jne .next
    cmp r15, -1
    je .better
    ; tie-break: (node_id + req_counter) & 15
    mov ecx, r12d
    add ecx, r14d
    and ecx, 15
    mov edx, r15d
    add edx, r14d
    and edx, 15
    cmp ecx, edx
    jae .next
.better:
    mov r15, r12
    mov ebx, eax
.next:
    inc r12
    jmp .loop
.done:
    mov rax, r15
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; handle_meta: GET /meta topology JSON. RDI = socket fd.
; -----------------------------------------------------------------------------
handle_meta:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 4096
    mov r12, rdi

    lea rdi, [rsp]
    lea rsi, [s_meta_hdr]
    call gr_append_z

    cmp byte [grid_enabled], 0
    je .standalone

    lea rsi, [s_meta_g]
    call gr_append_z
    movzx esi, byte [concrete_cfg + CFG_NODE_ID]
    call gr_append_u64
    lea rsi, [s_meta_c]
    call gr_append_z
    xor r13, r13
    xor rcx, rcx
.count:
    cmp rcx, 16
    jae .counted
    movzx eax, byte [concrete_cfg + CFG_NODE_ID]
    cmp rcx, rax
    je .count_it                   ; self is always part of the cluster
    cmp byte [grid_peers_alive + rcx], 0
    je .count_next
.count_it:
    inc r13
.count_next:
    inc rcx
    jmp .count
.counted:
    mov rsi, r13
    call gr_append_u64
    lea rsi, [s_meta_n]
    call gr_append_z

    movzx rsi, byte [concrete_cfg + CFG_NODE_ID]
    call gr_append_node

    xor r14, r14
.peers:
    cmp r14, 16
    jae .nodes_done
    cmp byte [grid_peers_alive + r14], 0
    je .peer_next
    movzx rax, byte [concrete_cfg + CFG_NODE_ID]
    cmp r14, rax
    je .peer_next
    mov byte [rdi], ','
    inc rdi
    mov rsi, r14
    call gr_append_node
.peer_next:
    inc r14
    jmp .peers
.nodes_done:
    lea rsi, [s_meta_end_g]
    call gr_append_z
    jmp .send

.standalone:
    lea rsi, [s_meta_s]
    call gr_append_z
    mov esi, [concrete_cfg + CFG_SHARD_MASK]
    call gr_append_hex32
    lea rsi, [s_meta_s2]
    call gr_append_z
    call gr_total_keys
    mov rsi, rax
    call gr_append_u64
    lea rsi, [s_meta_s3]
    call gr_append_z
    mov rsi, [kvm2_wal_lsn]
    call gr_append_u64
    lea rsi, [s_meta_s4]
    call gr_append_z
    movzx esi, word [grid_self_util]
    call gr_append_u64
    lea rsi, [s_meta_end_s]
    call gr_append_z

.send:
    mov rdx, rdi
    mov rax, rsp
    sub rdx, rax
    mov rax, 1
    mov rdi, r12
    mov rsi, rsp
    syscall
    mov rax, 3
    mov rdi, r12
    syscall

    add rsp, 4096
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; gr_append_node: RDI = cursor, RSI = node id. Appends one JSON node object.
; Reads the cached peer/self table. Preserves RDI's role as cursor (returns it).
; -----------------------------------------------------------------------------
gr_append_node:
    push rbx
    push r12
    mov r12, rsi
    lea rsi, [s_node_id]
    call gr_append_z
    mov rsi, r12
    call gr_append_u64
    lea rsi, [s_node_st]
    call gr_append_z
    movzx eax, byte [grid_peers_state + r12]
    test al, KVGR_STATE_DRAINING
    jnz .draining
    test al, KVGR_STATE_PRESSURE
    jnz .pressure
    lea rsi, [s_state_on]
    jmp .state
.draining:
    lea rsi, [s_state_dr]
    jmp .state
.pressure:
    lea rsi, [s_state_pr]
.state:
    call gr_append_z
    lea rsi, [s_node_ip]
    call gr_append_z
    mov esi, [grid_peers_ip + r12*4]
    call gr_append_ip
    lea rsi, [s_node_port]
    call gr_append_z
    movzx esi, word [grid_peers_port + r12*2]
    mov eax, esi
    xchg al, ah
    movzx esi, ax
    call gr_append_u64
    lea rsi, [s_node_mask]
    call gr_append_z
    mov esi, [grid_peers_shard + r12*4]
    call gr_append_hex32
    lea rsi, [s_node_sh]
    call gr_append_z
    mov esi, [grid_peers_shard + r12*4]
    call gr_append_shards
    lea rsi, [s_node_keys]
    call gr_append_z
    mov rsi, [grid_peers_keys + r12*8]
    call gr_append_u64
    lea rsi, [s_node_lsn]
    call gr_append_z
    mov rsi, [grid_peers_lsn + r12*8]
    call gr_append_u64
    lea rsi, [s_node_util]
    call gr_append_z
    movzx esi, word [grid_peers_util + r12*2]
    call gr_append_u64
    lea rsi, [s_node_close]
    call gr_append_z
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; gr_append_shards: RDI = cursor, ESI = mask. Writes "a,b,...,misc".
; -----------------------------------------------------------------------------
gr_append_shards:
    push rbx
    push r12
    push r13
    mov r12d, esi
    xor ebx, ebx
    xor r13, r13
.loop:
    cmp rbx, 27
    jae .done
    bt r12d, ebx
    jnc .next
    test r13, r13
    jz .nocomma
    mov byte [rdi], ','
    inc rdi
.nocomma:
    mov r13, 1
    cmp rbx, 26
    je .misc
    mov eax, ebx
    add al, 'a'
    mov [rdi], al
    inc rdi
    jmp .next
.misc:
    lea rsi, [s_misc]
    call gr_append_z
.next:
    inc rbx
    jmp .loop
.done:
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; gr_total_keys: RAX = sum of the 27 shard key counters.
; -----------------------------------------------------------------------------
gr_total_keys:
    xor rax, rax
    xor rcx, rcx
.loop:
    cmp rcx, 27
    jae .done
    mov r8, [db_ptrs + rcx*8]
    test r8, r8
    jz .next
    add rax, [r8]
.next:
    inc rcx
    jmp .loop
.done:
    ret

; -----------------------------------------------------------------------------
; String/number appenders. RDI = cursor, advanced on return.
; Clobber RAX, RCX, RDX, R8-R11, RSI.
; -----------------------------------------------------------------------------
gr_append_z:
    mov al, [rsi]
    test al, al
    jz .done
    mov [rdi], al
    inc rsi
    inc rdi
    jmp gr_append_z
.done:
    ret

gr_append_u64:
    mov rax, rsi
    test rax, rax
    jnz .digits
    mov byte [rdi], '0'
    inc rdi
    ret
.digits:
    sub rsp, 24
    lea r9, [rsp + 24]
    mov r10, 10
.loop:
    xor edx, edx
    div r10
    add dl, '0'
    dec r9
    mov [r9], dl
    test rax, rax
    jnz .loop
    lea r11, [rsp + 24]
.copy:
    cmp r9, r11
    jae .done
    mov al, [r9]
    mov [rdi], al
    inc rdi
    inc r9
    jmp .copy
.done:
    add rsp, 24
    ret

gr_append_ip:
    ; ESI = big-endian u32 numeric value (10.20.0.13 -> 0x0A14000D)
    push rbx
    push r12
    mov r12d, esi
    xor ebx, ebx
.octet:
    mov eax, r12d
    shr eax, 24
    shl r12d, 8
    push rbx
    push r12
    mov esi, eax
    call gr_append_u64
    pop r12
    pop rbx
    cmp ebx, 3
    je .done
    mov byte [rdi], '.'
    inc rdi
    inc ebx
    jmp .octet
.done:
    pop r12
    pop rbx
    ret

gr_append_hex32:
    ; ESI = value
    mov byte [rdi], '0'
    mov byte [rdi + 1], 'x'
    add rdi, 2
    mov eax, esi
    mov r9d, 8
.hloop:
    rol eax, 4
    mov edx, eax
    and edx, 0xF
    cmp edx, 10
    jb .dec
    add edx, 'a' - 10
    jmp .store
.dec:
    add edx, '0'
.store:
    mov [rdi], dl
    inc rdi
    dec r9d
    jnz .hloop
    ret
