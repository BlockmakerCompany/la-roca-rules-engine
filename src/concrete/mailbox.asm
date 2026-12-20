; =============================================================================
; Module: src/concrete/mailbox.asm
; Responsibility: Native Concrete SHM Query Transport on the same epoll loop.
;   - Request block  (CONCRETE_REQ_BLOCK,  1..63): mode + inline query/span.
;   - Response block (CONCRETE_RESP_BLOCK, 1..63): status + verdict.
;   - 1-byte UDP doorbell on 127.0.0.1:RULES_SHM_PORT (zero busy-spin).
;   - Optional mesh relay: set the OFFSET_DIRTY bit and poke
;     CONCRETE_WAKE_PORT when a verdict block is written.
;
; Request block layout:
;   0x00  uint64 req_id   (written last by the caller, release)
;   0x08  uint8  mode     1 = inline expression, 2 = span descriptor
;   0x09  55 bytes payload
;          mode 1: NUL-terminated rule text
;          mode 2: [u8 start_block][u8 block_count]
;
; Response block layout:
;   0x00  uint64 resp_id  (echo of req_id, written last)
;   0x08  uint8  status   0 = OK, 1 = Parse/Eval error, 2 = Invalid block
;   0x09  uint8  verdict  1 = true, 0 = false
; =============================================================================

extern concrete_shm_enabled
extern concrete_mailbox_enabled
extern concrete_req_block
extern concrete_resp_block
extern concrete_wake_port
extern concrete_verdict_block
extern rules_shm_port
extern shm_base
extern parse_json_rule
extern metrics_inc_shm
extern log_config_error

section .bss
    global mailbox_fd
    mailbox_fd    resq 1
    mb_recv_buf   resb 64
    mb_cur_req    resq 1
    mb_synth      resb 8192     ; synthetic HTTP request + rule text

section .data
    mb_addr:      dw 2
    mb_addr_port: dw 0
    mb_addr_ip:   dd 0x0100007F  ; 127.0.0.1
                  dq 0
    wake_addr:    dw 2
    wake_port:    dw 0
    wake_ip:      dd 0x0100007F
                  dq 0

    mb_prefix db "POST /eval HTTP/1.1", 0x0D, 0x0A, 0x0D, 0x0A
    mb_prefix_len equ $ - mb_prefix

    mb_one db 1

    msg_mb_bind   db "cannot bind SHM doorbell UDP socket", 0
    msg_mb_blocks db "SHM mailbox blocks must be in 1..63", 0

section .text
    global mailbox_init
    global mailbox_on_event

; -----------------------------------------------------------------------------
; Function: mailbox_init
; In: RDI = epoll fd
; -----------------------------------------------------------------------------
mailbox_init:
    mov qword [mailbox_fd], -1
    cmp byte [concrete_shm_enabled], 0
    je .done
    cmp byte [concrete_mailbox_enabled], 0
    je .done

    push r12
    mov r12, rdi               ; epoll fd

    ; UDP doorbell socket (non-blocking so the drain loop terminates)
    mov rax, 41                ; sys_socket
    mov rdi, 2                 ; AF_INET
    mov rsi, 0x802             ; SOCK_DGRAM | SOCK_NONBLOCK
    xor rdx, rdx
    syscall
    test rax, rax
    js .pop_r12_done
    mov [mailbox_fd], rax

    ; bind 127.0.0.1:RULES_SHM_PORT
    mov ax, word [rules_shm_port]
    xchg al, ah
    mov [mb_addr_port], ax
    mov rax, 49                ; sys_bind
    mov rdi, [mailbox_fd]
    lea rsi, [mb_addr]
    mov rdx, 16
    syscall
    test rax, rax
    js .bind_fail

    ; Wake-port address for the optional mesh relay
    cmp qword [concrete_wake_port], 0
    je .no_wake
    mov ax, word [concrete_wake_port]
    xchg al, ah
    mov [wake_port], ax
.no_wake:

    ; Register the doorbell in the shared epoll instance
    sub rsp, 16
    mov dword [rsp], 1          ; EPOLLIN
    mov rax, [mailbox_fd]
    mov [rsp + 4], rax
    mov rax, 233               ; sys_epoll_ctl
    mov rdi, r12
    mov rsi, 1                 ; EPOLL_CTL_ADD
    mov rdx, [mailbox_fd]
    mov r10, rsp
    syscall
    add rsp, 16

    pop r12
.done:
    ret

.pop_r12_done:
    pop r12
    ret

.bind_fail:
    ; Close the socket and fall back to a disabled mailbox.
    mov rax, 3
    mov rdi, [mailbox_fd]
    syscall
    mov qword [mailbox_fd], -1
    lea rsi, [msg_mb_bind]
    call log_config_error
    jmp .pop_r12_done

; -----------------------------------------------------------------------------
; Function: mailbox_on_event
; Responsibility: Drain the doorbell socket, processing one mailbox request
;                 per datagram (burst batches before returning to epoll).
; -----------------------------------------------------------------------------
mailbox_on_event:
    push rbx
.recv:
    mov rax, 45                ; sys_recvfrom
    mov rdi, [mailbox_fd]
    lea rsi, [mb_recv_buf]
    mov rdx, 64
    xor r10, r10
    xor r8, r8
    xor r9, r9
    syscall
    test rax, rax
    js .done                   ; EAGAIN: queue drained
    call mailbox_process
    jmp .recv
.done:
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: mailbox_process
; Responsibility: Evaluate the request block and publish the response block.
; -----------------------------------------------------------------------------
mailbox_process:
    ; REQ block address
    mov rax, [concrete_req_block]
    shl rax, 6
    add rax, [shm_base]

    mov rdx, [rax]             ; req_id
    test rdx, rdx
    jz .done

    ; Already answered? (the doorbell may be rung more than once per request)
    mov rcx, [concrete_resp_block]
    shl rcx, 6
    add rcx, [shm_base]
    cmp [rcx], rdx
    je .done
    mov [mb_cur_req], rdx

    movzx r9, byte [rax + 8]    ; mode

    ; Build the synthetic HTTP request: prefix + payload.
    lea rdi, [mb_synth]
    lea rsi, [mb_prefix]
    mov rcx, mb_prefix_len
    cld
    rep movsb                  ; RDI now points after the prefix

    cmp r9, 1
    je .inline
    cmp r9, 2
    je .span
    jmp .bad_block

.inline:
    lea rsi, [rax + 9]
    mov rcx, 55
.copy_inline:
    mov dl, [rsi]
    test dl, dl
    jz .inline_done
    mov [rdi], dl
    inc rsi
    inc rdi
    dec rcx
    jnz .copy_inline
.inline_done:
    mov byte [rdi], 0
    jmp .eval

.span:
    ; [start_block][block_count]
    movzx rdx, byte [rax + 9]
    movzx rcx, byte [rax + 10]
    cmp rdx, 1
    jb .bad_block
    cmp rdx, 63
    ja .bad_block
    test rcx, rcx
    jz .bad_block
    add rdx, rcx
    cmp rdx, 64                ; start + count <= 64
    ja .bad_block

    ; Copy count * 64 bytes into the synthetic buffer.
    movzx rdx, byte [rax + 9]
    shl rdx, 6
    mov rsi, [shm_base]
    add rsi, rdx
    movzx rcx, byte [rax + 10]
    shl rcx, 6
    ; Cap to the buffer (8192 - prefix - 1)
    mov rdx, 8192
    sub rdx, mb_prefix_len
    dec rdx
    cmp rcx, rdx
    jbe .span_ok
    mov rcx, rdx
.span_ok:
    rep movsb
    mov byte [rdi], 0

.eval:
    lea rdi, [mb_synth]
    call parse_json_rule       ; RAX = 0 true, 1 false, 3 error
    cmp rax, 3
    je .eval_error
    mov r9, rax                ; preserve the verdict across the req_id check

    ; Verify the caller has not moved on (req_id unchanged).
    mov rax, [concrete_req_block]
    shl rax, 6
    add rax, [shm_base]
    mov rdx, [mb_cur_req]
    cmp [rax], rdx
    jne .done

    ; status = 0, verdict = (result == true)
    xor ecx, ecx
    test r9, r9
    jnz .write_ok
    mov ecx, 1
.write_ok:
    mov rax, [concrete_resp_block]
    shl rax, 6
    add rax, [shm_base]
    mov byte [rax + 8], 0
    mov [rax + 9], cl
    mov rdx, [mb_cur_req]
    mov [rax], rdx             ; publish last (x86 stores are ordered)
    call metrics_inc_shm
    call maybe_relay_verdict
    jmp .done

.eval_error:
    mov rax, [concrete_resp_block]
    shl rax, 6
    add rax, [shm_base]
    mov byte [rax + 8], 1
    mov byte [rax + 9], 0
    mov rdx, [mb_cur_req]
    mov [rax], rdx
    call metrics_inc_shm
    jmp .done

.bad_block:
    mov rax, [concrete_resp_block]
    shl rax, 6
    add rax, [shm_base]
    mov byte [rax + 8], 2
    mov byte [rax + 9], 0
    mov rdx, [mb_cur_req]
    mov [rax], rdx
.done:
    ret

; -----------------------------------------------------------------------------
; Function: maybe_relay_verdict
; Responsibility: Opt-in mesh relay: set the OFFSET_DIRTY bit for the verdict
;                 block with lock bts and poke Concrete's wake port.
; -----------------------------------------------------------------------------
maybe_relay_verdict:
    cmp qword [concrete_wake_port], 0
    je .done
    cmp qword [mailbox_fd], 0
    jle .done

    ; Block 0, byte 8: OFFSET_DIRTY bitmap.
    mov rax, [shm_base]
    mov rcx, [concrete_verdict_block]
    lock bts qword [rax + 8], rcx

    ; Non-blocking 1-byte datagram to Concrete's wake port.
    mov rax, 44                ; sys_sendto
    mov rdi, [mailbox_fd]
    lea rsi, [mb_one]
    mov rdx, 1
    mov r10, 0x40              ; MSG_DONTWAIT
    lea r8, [wake_addr]
    mov r9, 16
    syscall
.done:
    ret
