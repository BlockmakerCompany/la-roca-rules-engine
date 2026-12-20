; =============================================================================
; Module: src/net/metrics.asm
; Responsibility: Lock-free counters (single-writer process), coarse latency
;                 histogram based on the TSC, and the Prometheus text endpoint.
; =============================================================================

section .bss
    global metrics_http_requests
    metrics_http_requests  resq 1
    global metrics_http_4xx
    metrics_http_4xx       resq 1
    global metrics_http_5xx
    metrics_http_5xx       resq 1
    global metrics_active_conns
    metrics_active_conns   resq 1
    global metrics_shm_requests
    metrics_shm_requests   resq 1
    global metrics_cache_hits
    metrics_cache_hits     resq 1

    lat_thresholds resq 6       ; TSC cycles per bucket limit
    lat_buckets    resq 6       ; non-cumulative bucket counters
    lat_count      resq 1       ; all measured evaluations (+Inf)

    lat_tsc_start  resq 1
    metrics_body   resb 4096
    metrics_resp   resb 4352

section .data
    line_req     db "la_roca_http_requests_total ", 0
    line_err_h   db 'la_roca_http_errors_total{code="4xx"} ', 0
    line_err_5   db 'la_roca_http_errors_total{code="5xx"} ', 0
    line_conn    db "la_roca_active_connections ", 0
    line_shm     db "la_roca_shm_requests_total ", 0
    line_cache   db "la_roca_jit_cache_hits_total ", 0

    line_b10     db 'la_roca_eval_latency_us_bucket{le="10"} ', 0
    line_b50     db 'la_roca_eval_latency_us_bucket{le="50"} ', 0
    line_b100    db 'la_roca_eval_latency_us_bucket{le="100"} ', 0
    line_b500    db 'la_roca_eval_latency_us_bucket{le="500"} ', 0
    line_b1000   db 'la_roca_eval_latency_us_bucket{le="1000"} ', 0
    line_b5000   db 'la_roca_eval_latency_us_bucket{le="5000"} ', 0
    line_binf    db 'la_roca_eval_latency_us_bucket{le="+Inf"} ', 0
    line_count   db "la_roca_eval_latency_us_count ", 0

    line_help_1  db "# HELP la_roca_http_requests_total Total HTTP requests served.", 0x0A
                 db "# TYPE la_roca_http_requests_total counter", 0x0A, 0
    line_help_2  db "# HELP la_roca_http_errors_total Total HTTP error responses by class.", 0x0A
                 db "# TYPE la_roca_http_errors_total counter", 0x0A, 0
    line_help_3  db "# HELP la_roca_active_connections Currently open client connections.", 0x0A
                 db "# TYPE la_roca_active_connections gauge", 0x0A, 0
    line_help_4  db "# HELP la_roca_shm_requests_total Total Concrete SHM mailbox requests.", 0x0A
                 db "# TYPE la_roca_shm_requests_total counter", 0x0A, 0
    line_help_5  db "# HELP la_roca_jit_cache_hits_total Total JIT plan cache hits.", 0x0A
                 db "# TYPE la_roca_jit_cache_hits_total counter", 0x0A, 0
    line_help_6  db "# HELP la_roca_eval_latency_us Evaluation latency histogram (µs).", 0x0A
                 db "# TYPE la_roca_eval_latency_us histogram", 0x0A, 0

    nl           db 0x0A, 0
    crlfcrlf     db 0x0D, 0x0A, 0x0D, 0x0A, 0

    resp_metrics_hdr db "HTTP/1.1 200 OK", 0x0D, 0x0A
                     db "Content-Type: text/plain; version=0.0.4; charset=utf-8", 0x0D, 0x0A
                     db "Content-Length: ", 0

section .text
    global handle_metrics
    global metrics_inc_request
    global metrics_inc_4xx
    global metrics_inc_5xx
    global metrics_conn_open
    global metrics_conn_close
    global metrics_inc_shm
    global metrics_inc_cache_hit
    global metrics_latency_start
    global metrics_latency_end
    global metrics_tsc_calibrate

; --- Counter helpers ---------------------------------------------------------
metrics_inc_request:
    inc qword [metrics_http_requests]
    ret
metrics_inc_4xx:
    inc qword [metrics_http_4xx]
    ret
metrics_inc_5xx:
    inc qword [metrics_http_5xx]
    ret
metrics_conn_open:
    inc qword [metrics_active_conns]
    ret
metrics_conn_close:
    dec qword [metrics_active_conns]
    ret
metrics_inc_shm:
    inc qword [metrics_shm_requests]
    ret
metrics_inc_cache_hit:
    inc qword [metrics_cache_hits]
    ret

; --- Latency (TSC) -----------------------------------------------------------
metrics_latency_start:
    push rax
    push rdx
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [lat_tsc_start], rax
    pop rdx
    pop rax
    ret

metrics_latency_end:
    push rax
    push rdx
    push rcx
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [lat_tsc_start]
    inc qword [lat_count]
    xor rcx, rcx
.find:
    cmp rcx, 6
    jae .done
    cmp rax, [lat_thresholds + rcx * 8]
    jbe .bump
    inc rcx
    jmp .find
.bump:
    inc qword [lat_buckets + rcx * 8]
.done:
    pop rcx
    pop rdx
    pop rax
    ret

; -----------------------------------------------------------------------------
; Function: metrics_tsc_calibrate
; Responsibility: Derive TSC cycles per microsecond against CLOCK_MONOTONIC and
;                 precompute histogram thresholds. Runs once at boot.
; -----------------------------------------------------------------------------
metrics_tsc_calibrate:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32

    ; t0
    mov rax, 228
    mov rdi, 1
    mov rsi, rsp
    syscall
    mov r12, [rsp]              ; sec
    mov r13, [rsp + 8]          ; nsec
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r14, rax               ; c0

.wait:
    mov rax, 228
    mov rdi, 1
    mov rsi, rsp
    syscall
    mov rax, [rsp]
    sub rax, r12
    imul rax, rax, 1000000000
    add rax, [rsp + 8]
    sub rax, r13               ; elapsed ns
    cmp rax, 2000000           ; 2 ms window
    jb .wait

    mov r15, rax               ; elapsed ns
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r14               ; elapsed cycles
    mov rbx, rax

    ; cycles per us = cycles / (ns / 1000)
    mov rax, r15
    xor rdx, rdx
    mov rcx, 1000
    div rcx
    test rax, rax
    jnz .have_us
    mov rax, 1
.have_us:
    mov rcx, rax               ; elapsed us
    mov rax, rbx
    xor rdx, rdx
    div rcx                    ; cycles per us
    test rax, rax
    jnz .have_cpu
    mov rax, 1
.have_cpu:
    mov r8, rax
    imul rax, r8, 10
    mov [lat_thresholds], rax
    mov rax, r8
    imul rax, 50
    mov [lat_thresholds + 8], rax
    mov rax, r8
    imul rax, 100
    mov [lat_thresholds + 16], rax
    mov rax, r8
    imul rax, 500
    mov [lat_thresholds + 24], rax
    mov rax, r8
    imul rax, 1000
    mov [lat_thresholds + 32], rax
    mov rax, r8
    imul rax, 5000
    mov [lat_thresholds + 40], rax

    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
; Function: handle_metrics
; Use Case: Router target for GET /metrics.
; Out: RSI = response pointer, RDX = response length.
; -----------------------------------------------------------------------------
handle_metrics:
    push rbx

    ; --- Build the exposition body ---
    lea rdi, [metrics_body]

    lea rsi, [line_help_1]
    call append_str
    lea rsi, [line_req]
    call append_str
    mov rax, [metrics_http_requests]
    call append_u64
    lea rsi, [nl]
    call append_str

    lea rsi, [line_help_2]
    call append_str
    lea rsi, [line_err_h]
    call append_str
    mov rax, [metrics_http_4xx]
    call append_u64
    lea rsi, [nl]
    call append_str
    lea rsi, [line_err_5]
    call append_str
    mov rax, [metrics_http_5xx]
    call append_u64
    lea rsi, [nl]
    call append_str

    lea rsi, [line_help_3]
    call append_str
    lea rsi, [line_conn]
    call append_str
    mov rax, [metrics_active_conns]
    call append_u64
    lea rsi, [nl]
    call append_str

    lea rsi, [line_help_4]
    call append_str
    lea rsi, [line_shm]
    call append_str
    mov rax, [metrics_shm_requests]
    call append_u64
    lea rsi, [nl]
    call append_str

    lea rsi, [line_help_5]
    call append_str
    lea rsi, [line_cache]
    call append_str
    mov rax, [metrics_cache_hits]
    call append_u64
    lea rsi, [nl]
    call append_str

    lea rsi, [line_help_6]
    call append_str

    ; Cumulative histogram buckets: b0, b0+b1, ...
    xor rbx, rbx               ; running sum
    mov rax, [lat_buckets]
    add rbx, rax
    lea rsi, [line_b10]
    call append_str
    mov rax, rbx
    call append_u64
    lea rsi, [nl]
    call append_str

    mov rax, [lat_buckets + 8]
    add rbx, rax
    lea rsi, [line_b50]
    call append_str
    mov rax, rbx
    call append_u64
    lea rsi, [nl]
    call append_str

    mov rax, [lat_buckets + 16]
    add rbx, rax
    lea rsi, [line_b100]
    call append_str
    mov rax, rbx
    call append_u64
    lea rsi, [nl]
    call append_str

    mov rax, [lat_buckets + 24]
    add rbx, rax
    lea rsi, [line_b500]
    call append_str
    mov rax, rbx
    call append_u64
    lea rsi, [nl]
    call append_str

    mov rax, [lat_buckets + 32]
    add rbx, rax
    lea rsi, [line_b1000]
    call append_str
    mov rax, rbx
    call append_u64
    lea rsi, [nl]
    call append_str

    mov rax, [lat_buckets + 40]
    add rbx, rax
    lea rsi, [line_b5000]
    call append_str
    mov rax, rbx
    call append_u64
    lea rsi, [nl]
    call append_str

    lea rsi, [line_binf]
    call append_str
    mov rax, [lat_count]
    call append_u64
    lea rsi, [nl]
    call append_str

    lea rsi, [line_count]
    call append_str
    mov rax, [lat_count]
    call append_u64
    lea rsi, [nl]
    call append_str

    ; RDX = body length
    lea rdx, [metrics_body]
    mov rax, rdi
    sub rax, rdx
    mov rbx, rax               ; RBX = body length

    ; --- Build the HTTP response ---
    lea rdi, [metrics_resp]
    lea rsi, [resp_metrics_hdr]
    call append_str
    mov rax, rbx
    call append_u64
    lea rsi, [crlfcrlf]
    call append_str

    ; Append the body
    lea rsi, [metrics_body]
    mov rcx, rbx
    cld
    rep movsb

    ; RSI = start, RDX = total length
    lea rsi, [metrics_resp]
    mov rdx, rdi
    sub rdx, rsi

    pop rbx
    ret

; -----------------------------------------------------------------------------
; Helpers: append_str / append_u64
; In: RSI = source (NUL-terminated), RDI = destination
; Out: RDI advanced past the written bytes.
; -----------------------------------------------------------------------------
append_str:
    cld
.loop:
    lodsb
    test al, al
    jz .done
    stosb
    jmp .loop
.done:
    ret

; In: RAX = value, RDI = destination
append_u64:
    push rbx
    push rcx
    push rdx
    sub rsp, 32
    lea rbx, [rsp + 32]
    mov rcx, 10
    xor r8, r8
.loop:
    xor rdx, rdx
    div rcx
    add dl, '0'
    dec rbx
    mov [rbx], dl
    inc r8
    test rax, rax
    jnz .loop
.copy:
    mov al, [rbx]
    mov [rdi], al
    inc rbx
    inc rdi
    dec r8
    jnz .copy
    add rsp, 32
    pop rdx
    pop rcx
    pop rbx
    ret
