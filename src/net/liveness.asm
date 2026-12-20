; =============================================================================
; Module: src/net/liveness.asm
; Responsibility: Kubernetes/Docker liveness and readiness HTTP probes.
;   /live  -> 200 while the process runs.
;   /ready -> 200 when initialized, 503 while draining after SIGTERM/SIGINT.
; =============================================================================

extern draining

section .data
    msg_live     db "HTTP/1.1 200 OK", 0x0D, 0x0A, "Content-Length: 5", 0x0D, 0x0A, 0x0D, 0x0A, "Alive"
    len_live     equ $ - msg_live

    msg_ready    db "HTTP/1.1 200 OK", 0x0D, 0x0A, "Content-Length: 5", 0x0D, 0x0A, 0x0D, 0x0A, "Ready"
    len_ready    equ $ - msg_ready

    msg_draining db "HTTP/1.1 503 Service Unavailable", 0x0D, 0x0A, "Content-Length: 8", 0x0D, 0x0A, 0x0D, 0x0A, "Draining"
    len_draining equ $ - msg_draining

section .text
    global handle_live
    global handle_ready

; Out: RSI = response pointer, RDX = response length
handle_live:
    lea rsi, [msg_live]
    mov rdx, len_live
    ret

handle_ready:
    cmp byte [draining], 0
    jne .drain
    lea rsi, [msg_ready]
    mov rdx, len_ready
    ret
.drain:
    lea rsi, [msg_draining]
    mov rdx, len_draining
    ret
