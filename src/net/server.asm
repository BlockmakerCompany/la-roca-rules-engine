; =============================================================================
; Module: src/net/server.asm
; Project: La Roca Rules Engine
; Responsibility: epoll TCP server with HTTP/1.1 keep-alive, socket timeouts,
;   request size limits, explicit 503 backpressure, graceful drain (SIGTERM),
;   SIGHUP cache flush and the optional Concrete SHM plane on the same loop.
; =============================================================================

%define MAX_FD              1024
%define CONN_BUF_SIZE       8192
%define HEADER_MAX          4096
%define BODY_MAX            4096
%define MAX_EVENTS          32
%define EPOLL_TIMEOUT_MS    1000
%define DRAIN_POLL_MS       100
%define IDLE_TIMEOUT_S      5
%define DRAIN_TIMEOUT_S     10

extern router_match
extern cache_clear
extern signals_install
extern listen_port
extern max_connections
extern draining
extern hup_pending
extern metrics_inc_request
extern metrics_inc_4xx
extern metrics_inc_5xx
extern metrics_conn_open
extern metrics_conn_close
extern metrics_latency_start
extern metrics_latency_end
extern metrics_tsc_calibrate
extern log_boot
extern log_shutdown
extern log_sighup
extern log_http_error
extern log_config_error
extern shm_init
extern mailbox_init
extern mailbox_on_event
extern mailbox_fd
extern reap_children

section .bss
    conn_len      resq MAX_FD
    conn_last     resq MAX_FD
    conn_100      resb MAX_FD
    conn_bufs     resb MAX_FD * CONN_BUF_SIZE

    active_conns  resq 1
    now_mono      resq 1
    drain_start   resq 1
    drain_deadline resq 1
    epoll_fd      resq 1
    listen_fd     resq 1
    ev_fd         resq 1
    ev_idx        resq 1
    ev_count      resq 1
    saved_byte    resb 1
    peek_byte     resb 1
    epoll_events  resb MAX_EVENTS * 12
    ev_ptr:
        dd 1                    ; EPOLLIN
        dq 0

section .data
    sockaddr:       dw 2        ; AF_INET
    sockaddr_port:  dw 0        ; filled at boot (network order)
    sockaddr_addr:  dd 0        ; INADDR_ANY
                    dq 0

    one             dd 1
    tv_in           dq 5, 0
    tv_out          dq 5, 0

    resp_100 db "HTTP/1.1 100 Continue", 0x0D, 0x0A, 0x0D, 0x0A
    resp_100_len equ $ - resp_100

    resp_400 db "HTTP/1.1 400 Bad Request", 0x0D, 0x0A
             db "Content-Length: 5", 0x0D, 0x0A
             db "Connection: close", 0x0D, 0x0A, 0x0D, 0x0A, "Error"
    resp_400_len equ $ - resp_400

    resp_413 db "HTTP/1.1 413 Payload Too Large", 0x0D, 0x0A
             db "Content-Length: 0", 0x0D, 0x0A
             db "Connection: close", 0x0D, 0x0A, 0x0D, 0x0A
    resp_413_len equ $ - resp_413

    resp_431 db "HTTP/1.1 431 Request Header Fields Too Large", 0x0D, 0x0A
             db "Content-Length: 0", 0x0D, 0x0A
             db "Connection: close", 0x0D, 0x0A, 0x0D, 0x0A
    resp_431_len equ $ - resp_431

    resp_503 db "HTTP/1.1 503 Service Unavailable", 0x0D, 0x0A
             db "Content-Length: 11", 0x0D, 0x0A
             db "Connection: close", 0x0D, 0x0A, 0x0D, 0x0A, "Unavailable"
    resp_503_len equ $ - resp_503

    err_bind        db "cannot bind listening socket", 0
    err_sockopt     db "setsockopt failed", 0
    err_shm_blocks  db "CONCRETE_REQ_BLOCK/CONCRETE_RESP_BLOCK must be 1..63 and distinct", 0

    ; Header needles (uppercase; matched case-insensitively).
    needle_conn   db "CONNECTION:"
    needle_close  db "CLOSE"
    needle_ka     db "KEEP-ALIVE"
    needle_http11 db "HTTP/1.1"
    needle_cl     db "CONTENT-LENGTH:"
    needle_te     db "TRANSFER-ENCODING:"
    needle_exp    db "EXPECT:"
    needle_100    db "100-CONTINUE"
    needle_tp     db "TRACEPARENT:"

section .text
    global server_start

; -----------------------------------------------------------------------------
; Function: server_start
; -----------------------------------------------------------------------------
server_start:
    ; --- Boot-time subsystems ---
    call metrics_tsc_calibrate
    call shm_init               ; validates block config; exits on error
    call signals_install

    ; --- Listening socket ---
    mov rax, 41                 ; sys_socket
    mov rdi, 2                  ; AF_INET
    mov rsi, 0x801              ; SOCK_STREAM | SOCK_NONBLOCK
    xor rdx, rdx
    syscall
    test rax, rax
    js .fatal_socket
    mov [listen_fd], rax

    ; SO_REUSEADDR
    mov rax, 54
    mov rdi, [listen_fd]
    mov rsi, 1
    mov rdx, 2
    lea r10, [one]
    mov r8, 4
    syscall

    ; SO_REUSEPORT (multi-core scaling: N instances share the port)
    mov rax, 54
    mov rdi, [listen_fd]
    mov rsi, 1
    mov rdx, 15
    lea r10, [one]
    mov r8, 4
    syscall

    ; Port (host -> network byte order)
    mov ax, word [listen_port]
    xchg al, ah
    mov [sockaddr_port], ax

    ; bind
    mov rax, 49
    mov rdi, [listen_fd]
    lea rsi, [sockaddr]
    mov rdx, 16
    syscall
    test rax, rax
    js .fatal_bind

    ; listen
    mov rax, 50
    mov rdi, [listen_fd]
    mov rsi, 128
    syscall

    ; --- epoll ---
    mov rax, 291                ; sys_epoll_create1
    xor rdi, rdi
    syscall
    mov [epoll_fd], rax

    mov dword [ev_ptr], 1       ; EPOLLIN
    mov rax, [listen_fd]
    mov [ev_ptr + 4], rax
    mov rax, 233                ; sys_epoll_ctl
    mov rdi, [epoll_fd]
    mov rsi, 1                  ; EPOLL_CTL_ADD
    mov rdx, [listen_fd]
    lea r10, [ev_ptr]
    syscall

    ; --- Optional Concrete SHM mailbox (same epoll instance) ---
    mov rdi, [epoll_fd]
    call mailbox_init

    ; --- Lifecycle log ---
    call log_boot

    jmp epoll_loop

.fatal_socket:
    lea rsi, [err_sockopt]
    jmp log_fatal
.fatal_bind:
    lea rsi, [err_bind]
    jmp log_fatal

; -----------------------------------------------------------------------------
; Function: log_fatal (RSI = message). Logs and exits 1.
; -----------------------------------------------------------------------------
log_fatal:
    call log_config_error
    mov rax, 60
    mov rdi, 1
    syscall

epoll_loop:
    call check_control_flags

    mov r10, EPOLL_TIMEOUT_MS
    cmp byte [draining], 0
    je .wait
    mov r10, DRAIN_POLL_MS
.wait:
    mov rax, 232               ; sys_epoll_wait
    mov rdi, [epoll_fd]
    lea rsi, [epoll_events]
    mov rdx, MAX_EVENTS
    syscall

    test rax, rax
    js epoll_loop              ; EINTR (signal) or transient error -> re-check flags
    jz .timeout

    mov [ev_count], rax
    mov qword [ev_idx], 0

    call get_mono
    mov [now_mono], rax

.event_loop:
    mov rcx, [ev_idx]
    cmp rcx, [ev_count]
    jae epoll_loop

    imul rdx, rcx, 12
    lea rdx, [epoll_events + rdx]
    mov rax, [rdx + 4]          ; data.fd
    mov [ev_fd], rax

    cmp rax, [listen_fd]
    je .accept
    cmp rax, [mailbox_fd]
    je .mailbox

    call handle_client_read
    jmp .next
.accept:
    call handle_accept
    jmp .next
.mailbox:
    call mailbox_on_event
.next:
    inc qword [ev_idx]
    jmp .event_loop

.timeout:
    call get_mono
    mov [now_mono], rax
    call evict_idle
    jmp epoll_loop

; -----------------------------------------------------------------------------
; Function: check_control_flags
; Responsibility: SIGHUP -> cache flush. SIGTERM/SIGINT -> drain and exit.
; -----------------------------------------------------------------------------
check_control_flags:
    cmp byte [hup_pending], 0
    je .check_drain
    mov byte [hup_pending], 0
    call cache_clear
    call log_sighup

.check_drain:
    cmp byte [draining], 0
    je .done

    ; First pass after SIGTERM: arm the drain window and close idle keep-alive
    ; connections (a request in progress keeps its connection).
    cmp qword [drain_deadline], 0
    jne .drain_checks
    call get_mono
    mov [drain_start], rax
    add rax, DRAIN_TIMEOUT_S
    mov [drain_deadline], rax
    call close_idle_conns

.drain_checks:
    call get_mono
    ; Exit once every connection is gone and at least 1s has passed (gives
    ; readiness probes a window to observe the 503).
    cmp qword [active_conns], 0
    jne .deadline
    mov rcx, [drain_start]
    inc rcx
    cmp rax, rcx
    jae .exit
.deadline:
    cmp rax, [drain_deadline]
    jae .exit
.done:
    ret

.exit:
    call log_shutdown
    call reap_children
    mov rax, 60
    xor rdi, rdi
    syscall

; -----------------------------------------------------------------------------
; Function: close_idle_conns
; Responsibility: During drain, close keep-alive connections that have no
;   request in progress. A request may already sit in the socket receive queue
;   before the engine read it, so peek (MSG_PEEK | MSG_DONTWAIT) before closing:
;   only connections with no pending bytes (or a closed peer) are idle.
; -----------------------------------------------------------------------------
%define MSG_PEEK_DONTWAIT 0x42      ; MSG_PEEK (2) | MSG_DONTWAIT (0x40)

close_idle_conns:
    push rbx
    xor rbx, rbx
.loop:
    cmp rbx, MAX_FD
    jae .done
    cmp qword [conn_last + rbx * 8], 0
    je .next
    cmp qword [conn_len + rbx * 8], 0
    jne .next
    ; Pending unread request bytes? Keep the connection for the drain window.
    mov rax, 45                    ; sys_recvfrom (honors MSG_ flags)
    mov rdi, rbx
    lea rsi, [peek_byte]
    mov rdx, 1
    mov r10, MSG_PEEK_DONTWAIT
    xor r8, r8                     ; src_addr = NULL
    xor r9, r9                     ; addrlen = NULL
    syscall
    test rax, rax
    jg .next                       ; data waiting -> not idle
    ; rax == 0 (peer closed) or -EAGAIN (truly idle) -> safe to close
    mov rdi, rbx
    call close_conn
.next:
    inc rbx
    jmp .loop
.done:
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: evict_idle
; Responsibility: Close connections idle longer than IDLE_TIMEOUT_S.
; -----------------------------------------------------------------------------
evict_idle:
    push rbx
    push r12
    mov r12, [now_mono]
    xor rbx, rbx
.loop:
    cmp rbx, MAX_FD
    jae .done
    mov rax, [conn_last + rbx * 8]
    test rax, rax
    jz .next
    mov rcx, r12
    sub rcx, rax
    cmp rcx, IDLE_TIMEOUT_S
    jbe .next
    mov rdi, rbx
    call close_conn
.next:
    inc rbx
    jmp .loop
.done:
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: handle_accept
; Responsibility: Accept pending connections, apply socket options and
;                 enforce the connection ceiling with a deterministic 503.
; -----------------------------------------------------------------------------
handle_accept:
    push rbx
.loop:
    mov rax, 43                ; sys_accept
    mov rdi, [listen_fd]
    xor rsi, rsi
    xor rdx, rdx
    syscall
    test rax, rax
    js .done                   ; EAGAIN / transient error
    mov rbx, rax

    cmp rbx, MAX_FD
    jae .reject_close

    ; Backpressure ceiling
    mov rax, [active_conns]
    cmp rax, [max_connections]
    jae .reject

    ; TCP_NODELAY
    mov rax, 54
    mov rdi, rbx
    mov rsi, 6
    mov rdx, 1
    lea r10, [one]
    mov r8, 4
    syscall

    ; SO_RCVTIMEO / SO_SNDTIMEO (Slowloris protection)
    mov rax, 54
    mov rdi, rbx
    mov rsi, 1
    mov rdx, 20
    lea r10, [tv_in]
    mov r8, 16
    syscall
    mov rax, 54
    mov rdi, rbx
    mov rsi, 1
    mov rdx, 21
    lea r10, [tv_out]
    mov r8, 16
    syscall

    ; Reset per-connection state
    mov qword [conn_len + rbx * 8], 0
    mov rax, [now_mono]
    mov [conn_last + rbx * 8], rax
    mov byte [conn_100 + rbx], 0
    inc qword [active_conns]
    call metrics_conn_open

    ; epoll ADD
    mov dword [ev_ptr], 1
    mov [ev_ptr + 4], rbx
    mov rax, 233
    mov rdi, [epoll_fd]
    mov rsi, 1
    mov rdx, rbx
    lea r10, [ev_ptr]
    syscall
    jmp .loop

.reject:
    mov rax, 1
    mov rdi, rbx
    lea rsi, [resp_503]
    mov rdx, resp_503_len
    syscall
    call metrics_inc_5xx
.reject_close:
    mov rax, 3
    mov rdi, rbx
    syscall
    jmp .loop

.done:
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: handle_client_read
; -----------------------------------------------------------------------------
handle_client_read:
    push rbx
    mov rbx, [ev_fd]

    ; Buffer and free space
    mov rax, rbx
    imul rax, CONN_BUF_SIZE
    lea rsi, [conn_bufs + rax]
    add rsi, [conn_len + rbx * 8]
    mov rdx, CONN_BUF_SIZE
    sub rdx, [conn_len + rbx * 8]
    jz .close

    mov rax, 0                 ; sys_read
    mov rdi, rbx
    syscall
    cmp rax, -4                ; EINTR: keep the connection, retry next event
    je .done
    test rax, rax
    jle .close

    add [conn_len + rbx * 8], rax
    mov rcx, [now_mono]
    mov [conn_last + rbx * 8], rcx

    mov rdi, rbx
    call process_requests
    jmp .done
.close:
    mov rdi, rbx
    call close_conn
.done:
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: close_conn
; In: RDI = fd. Preserves RBX.
; -----------------------------------------------------------------------------
close_conn:
    mov rax, 3
    syscall                    ; close(fd); RDI still holds the fd
    mov qword [conn_len + rdi * 8], 0
    mov qword [conn_last + rdi * 8], 0
    mov byte [conn_100 + rdi], 0
    dec qword [active_conns]
    call metrics_conn_close
    ret

; -----------------------------------------------------------------------------
; Function: process_requests
; Responsibility: Frame complete HTTP requests out of the connection buffer,
;                 keep-alive aware, with HTTP pipelining support.
; In: RDI = fd
; -----------------------------------------------------------------------------
process_requests:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi
    mov rax, rbx
    imul rax, CONN_BUF_SIZE
    lea r12, [conn_bufs + rax]  ; R12 = connection buffer base

.loop:
    mov r13, [conn_len + rbx * 8]
    test r13, r13
    jz .finish

    ; --- Locate end of headers ---
    mov rdi, r12
    mov rsi, r13
    call find_header_end
    test rax, rax
    jz .need_more
    mov r14, rax               ; R14 = header end offset

    ; --- Content-Length ---
    mov rdi, r12
    lea rsi, [r12 + r14]
    call parse_content_length
    cmp rax, -1
    je .bad_request
    cmp rax, BODY_MAX
    ja .payload_too_large
    mov r15, rax
    add r15, r14               ; R15 = total request size
    cmp r15, CONN_BUF_SIZE
    jae .header_too_large
    cmp r13, r15
    jb .wait_body

    ; --- NUL-terminate and route ---
    ; Save the byte at the boundary so a pipelined request is not clobbered.
    mov al, [r12 + r15]
    mov [saved_byte], al
    mov byte [r12 + r15], 0

    ; The engine layer is not ABI-clean with callee-saved registers, so the
    ; framing state is preserved explicitly around the call.
    push rbx
    push r12
    push r13
    push r14
    push r15

    call metrics_latency_start
    mov rdi, r12
    call router_match          ; RSI = response, RDX = length
    call metrics_latency_end

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx

    ; Restore the byte overwritten by the NUL terminator.
    mov al, [saved_byte]
    mov [r12 + r15], al

    test rsi, rsi
    jz .close_conn

    ; Count request + classify status (response starts "HTTP/1.1 NNN")
    call metrics_inc_request
    mov al, [rsi + 9]
    cmp al, '4'
    je .error_4
    cmp al, '5'
    je .error_5
    jmp .write
.error_4:
    call metrics_inc_4xx
    jmp .log_resp_error
.error_5:
    call metrics_inc_5xx
.log_resp_error:
    ; Structured error log with optional W3C traceparent correlation.
    movzx eax, byte [rsi + 9]
    sub eax, '0'
    imul eax, eax, 100
    movzx ecx, byte [rsi + 10]
    sub ecx, '0'
    imul ecx, ecx, 10
    add eax, ecx
    movzx ecx, byte [rsi + 11]
    sub ecx, '0'
    add eax, ecx
    push rsi
    push rdx
    mov rdi, r12
    lea rsi, [r12 + r14]
    mov rdx, rax
    call log_request_error
    pop rdx
    pop rsi

.write:
    ; Write the full response: retry on EINTR and continue partial writes.
.write_loop:
    mov rax, 1                 ; sys_write
    mov rdi, rbx
    syscall
    cmp rax, -4
    je .write_loop             ; EINTR
    test rax, rax
    js .close_conn
    cmp rax, rdx
    jae .write_done
    add rsi, rax
    sub rdx, rax
    jmp .write_loop
.write_done:

    ; --- Keep-alive? ---
    mov rdi, r12
    lea rsi, [r12 + r14]
    call request_keep_alive    ; RAX = 1 keep, 0 close
    cmp byte [draining], 0
    je .keep_check
    xor rax, rax               ; draining: never keep-alive
.keep_check:
    mov r8, rax

    ; --- Consume the request (memmove of pipelined bytes) ---
    mov rcx, r13
    sub rcx, r15
    mov [conn_len + rbx * 8], rcx   ; rep movsb leaves rcx at 0
    test rcx, rcx
    jz .no_remaining
    lea rsi, [r12 + r15]
    mov rdi, r12
    cld
    rep movsb
.no_remaining:
    mov byte [conn_100 + rbx], 0

    test r8, r8
    jz .close_conn
    jmp .loop

.wait_body:
    ; Send "100 Continue" once if the client asked for it.
    mov rdi, r12
    lea rsi, [r12 + r14]
    call request_expects_100
    test rax, rax
    jz .finish
    cmp byte [conn_100 + rbx], 0
    jne .finish
    mov byte [conn_100 + rbx], 1
    mov rax, 1
    mov rdi, rbx
    lea rsi, [resp_100]
    mov rdx, resp_100_len
    syscall
    jmp .finish

.need_more:
    cmp r13, HEADER_MAX
    jb .finish
    ; fall through: header without terminator and at the limit
.header_too_large:
    call metrics_inc_4xx
    mov rdi, r12
    lea rsi, [r12 + r13]
    mov rdx, 431
    call log_request_error
    mov rax, 1
    mov rdi, rbx
    lea rsi, [resp_431]
    mov rdx, resp_431_len
    syscall
    jmp .close_conn

.payload_too_large:
    call metrics_inc_4xx
    mov rdi, r12
    lea rsi, [r12 + r14]
    mov rdx, 413
    call log_request_error
    mov rax, 1
    mov rdi, rbx
    lea rsi, [resp_413]
    mov rdx, resp_413_len
    syscall
    jmp .close_conn

.bad_request:
    call metrics_inc_4xx
    mov rdi, r12
    lea rsi, [r12 + r14]
    mov rdx, 400
    call log_request_error
    mov rax, 1
    mov rdi, rbx
    lea rsi, [resp_400]
    mov rdx, resp_400_len
    syscall

.close_conn:
    mov rdi, rbx
    call close_conn

.finish:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; -----------------------------------------------------------------------------
; Function: log_request_error
; In: RDI = buf, RSI = header end, RDX = HTTP status
; -----------------------------------------------------------------------------
log_request_error:
    push rbx
    mov rbx, rdx
    call find_traceparent      ; RAX = value ptr or 0, RDX = length
    mov rdi, rbx
    mov rsi, rax
    call log_http_error
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: find_traceparent
; In: RDI = buf, RSI = header end
; Out: RAX = value pointer (or 0), RDX = value length
; -----------------------------------------------------------------------------
find_traceparent:
    push rbx
    push r12
    push r13
    mov r12, rsi
    lea rdx, [needle_tp]
    mov rcx, 12
    call ci_find
    test rax, rax
    jz .none
    lea rbx, [rax + 12]
.skip:
    cmp byte [rbx], ' '
    jne .start
    inc rbx
    jmp .skip
.start:
    mov r13, rbx
.scan:
    cmp r13, r12
    jae .end
    mov al, [r13]
    cmp al, 13
    je .end
    cmp al, 10
    je .end
    inc r13
    jmp .scan
.end:
    mov rax, rbx
    mov rdx, r13
    sub rdx, rbx
.trim:
    test rdx, rdx
    jz .none
    cmp byte [rax + rdx - 1], ' '
    jne .ret
    dec rdx
    jmp .trim
.none:
    xor rax, rax
    xor rdx, rdx
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: request_keep_alive
; In: RDI = buf, RSI = header end
; Out: RAX = 1 (keep) / 0 (close)
; -----------------------------------------------------------------------------
request_keep_alive:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi

    lea rdx, [needle_conn]
    mov rcx, 11
    call ci_find
    test rax, rax
    jz .default

    lea rbx, [rax + 11]
.skip:
    cmp byte [rbx], ' '
    jne .check
    inc rbx
    jmp .skip
.check:
    mov rdi, rbx
    lea rsi, [needle_close]
    mov rcx, 5
    call ci_prefix
    test rax, rax
    jnz .close

    mov rdi, rbx
    lea rsi, [needle_ka]
    mov rcx, 10
    call ci_prefix
    test rax, rax
    jnz .keep

.default:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [needle_http11]
    mov rcx, 8
    call ci_find
    test rax, rax
    jz .close
.keep:
    mov rax, 1
    jmp .ret
.close:
    xor rax, rax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: request_expects_100
; In: RDI = buf, RSI = header end
; Out: RAX = 1 if "Expect: 100-continue"
; -----------------------------------------------------------------------------
request_expects_100:
    push rbx
    lea rdx, [needle_exp]
    mov rcx, 7
    call ci_find
    test rax, rax
    jz .no
    lea rbx, [rax + 7]
.skip:
    cmp byte [rbx], ' '
    jne .check
    inc rbx
    jmp .skip
.check:
    mov rdi, rbx
    lea rsi, [needle_100]
    mov rcx, 12
    call ci_prefix
    jmp .ret
.no:
    xor rax, rax
.ret:
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: parse_content_length
; In: RDI = buf, RSI = header end
; Out: RAX = content length, or -1 (malformed / unsupported transfer encoding)
; -----------------------------------------------------------------------------
parse_content_length:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi               ; cursor
    mov r13, rsi               ; end
    mov r14, 0                 ; found value
    xor r11, r11               ; seen flag
    mov r15, rdi               ; original start

    ; Reject Transfer-Encoding (chunked not supported).
    mov rdi, r15
    mov rsi, r13
    lea rdx, [needle_te]
    mov rcx, 18
    call ci_find
    test rax, rax
    jnz .malformed

.find:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [needle_cl]
    mov rcx, 15
    call ci_find
    test rax, rax
    jz .done

    lea rdi, [rax + 15]
.skip_sp:
    cmp byte [rdi], ' '
    jne .digits
    inc rdi
    jmp .skip_sp
.digits:
    xor rbx, rbx
    xor rcx, rcx
.dloop:
    movzx rax, byte [rdi]
    sub rax, '0'
    cmp rax, 9
    ja .dend
    imul rbx, rbx, 10
    add rbx, rax
    inc rcx
    inc rdi
    jmp .dloop
.dend:
    test rcx, rcx
    jz .malformed
    movzx rax, byte [rdi]
    cmp al, 13
    je .delim_ok
    cmp al, ' '
    jne .malformed
.delim_ok:
    test r11, r11
    jz .store
    cmp r14, rbx
    jne .malformed            ; conflicting duplicates
.store:
    mov r14, rbx
    mov r11, 1
    mov r12, rdi
    jmp .find

.done:
    mov rax, r14
    jmp .ret
.malformed:
    mov rax, -1
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: find_header_end
; In: RDI = buf, RSI = len
; Out: RAX = offset just past \r\n\r\n, or 0 if not found
; -----------------------------------------------------------------------------
find_header_end:
    xor rax, rax
    cmp rsi, 4
    jb .not_found
    mov rcx, rsi
    sub rcx, 3
.loop:
    cmp byte [rdi + rax], 0x0D
    jne .next
    cmp byte [rdi + rax + 1], 0x0A
    jne .next
    cmp byte [rdi + rax + 2], 0x0D
    jne .next
    cmp byte [rdi + rax + 3], 0x0A
    jne .next
    add rax, 4
    ret
.next:
    inc rax
    cmp rax, rcx
    jb .loop
.not_found:
    xor rax, rax
    ret

; -----------------------------------------------------------------------------
; Function: ci_find
; In: RDI = haystack, RSI = end, RDX = needle (uppercase), RCX = needle len
; Out: RAX = match pointer or 0
; -----------------------------------------------------------------------------
ci_find:
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
.search:
    mov rax, rbx
    add rax, r14
    cmp rax, r12
    ja .not_found
    mov rdi, rbx
    mov rsi, r13
    mov rcx, r14
    call ci_prefix
    test rax, rax
    jnz .found
    inc rbx
    jmp .search
.found:
    mov rax, rbx
    jmp .ret
.not_found:
    xor rax, rax
.ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: ci_prefix
; In: RDI = haystack, RSI = needle (uppercase), RCX = length
; Out: RAX = 1 if equal ignoring ASCII case
; -----------------------------------------------------------------------------
ci_prefix:
.loop:
    test rcx, rcx
    jz .yes
    mov al, [rdi]
    cmp al, 'a'
    jb .up
    cmp al, 'z'
    ja .up
    sub al, 32
.up:
    cmp al, [rsi]
    jne .no
    inc rdi
    inc rsi
    dec rcx
    jmp .loop
.yes:
    mov rax, 1
    ret
.no:
    xor rax, rax
    ret

; -----------------------------------------------------------------------------
; Function: get_mono
; Out: RAX = CLOCK_MONOTONIC seconds
; -----------------------------------------------------------------------------
get_mono:
    sub rsp, 16
    mov rax, 228
    mov rdi, 1
    mov rsi, rsp
    syscall
    mov rax, [rsp]
    add rsp, 16
    ret
