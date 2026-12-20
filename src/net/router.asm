; =============================================================================
; Module: src/net/router.asm
; Responsibility: HTTP routing with strict method+path matching.
;   GET  /live, /ready, /metrics
;   POST /eval, /v1/eval
; =============================================================================

extern handle_live
extern handle_ready
extern handle_eval
extern handle_metrics

section .data
    route_live    db "GET /live "
    len_r_live    equ $ - route_live

    route_ready   db "GET /ready "
    len_r_ready   equ $ - route_ready

    route_metrics db "GET /metrics "
    len_r_metrics equ $ - route_metrics

    route_eval    db "POST /eval "
    len_r_eval    equ $ - route_eval

    route_v1_eval db "POST /v1/eval "
    len_r_v1_eval equ $ - route_v1_eval

    msg_404       db "HTTP/1.1 404 Not Found", 0x0D, 0x0A, "Content-Length: 9", 0x0D, 0x0A, 0x0D, 0x0A, "Not Found"
    len_404       equ $ - msg_404

section .text
    global router_match

; -----------------------------------------------------------------------------
; Function: router_match
; In:  RDI = HTTP request buffer
; Out: RSI = response pointer, RDX = response length
; -----------------------------------------------------------------------------
router_match:
    cld

    push rdi
    lea rsi, [route_live]
    mov rcx, len_r_live
    repe cmpsb
    pop rdi
    je .go_live

    push rdi
    lea rsi, [route_ready]
    mov rcx, len_r_ready
    repe cmpsb
    pop rdi
    je .go_ready

    push rdi
    lea rsi, [route_metrics]
    mov rcx, len_r_metrics
    repe cmpsb
    pop rdi
    je .go_metrics

    push rdi
    lea rsi, [route_v1_eval]
    mov rcx, len_r_v1_eval
    repe cmpsb
    pop rdi
    je .go_eval

    push rdi
    lea rsi, [route_eval]
    mov rcx, len_r_eval
    repe cmpsb
    pop rdi
    je .go_eval

    lea rsi, [msg_404]
    mov rdx, len_404
    ret

.go_live:
    call handle_live
    ret
.go_ready:
    call handle_ready
    ret
.go_metrics:
    call handle_metrics
    ret
.go_eval:
    call handle_eval
    ret
