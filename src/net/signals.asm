; =============================================================================
; Module: src/net/signals.asm
; Responsibility: Install rt_sigaction handlers for lifecycle signals.
;   SIGTERM / SIGINT -> draining flag (graceful shutdown)
;   SIGHUP           -> flush the JIT plan cache
;   SIGPIPE          -> ignored (a dead peer must not kill the engine)
; =============================================================================

SA_RESTORER equ 0x04000000

section .bss
    global draining
    draining     resb 1
    global hup_pending
    hup_pending  resb 1

extern child_pids
extern child_count

section .data
    align 8
    ; struct sigaction (x86_64): [handler 8][flags 8][restorer 8][mask 8]
    act_hup:   dq sig_handler_hup, SA_RESTORER, sig_restorer, 0
    act_term:  dq sig_handler_term, SA_RESTORER, sig_restorer, 0
    act_int:   dq sig_handler_term, SA_RESTORER, sig_restorer, 0
    act_pipe:  dq 1, 0, 0, 0       ; SIG_IGN

section .text
    global signals_install

; -----------------------------------------------------------------------------
; Function: signals_install
; -----------------------------------------------------------------------------
signals_install:
    ; SIGHUP (1)
    mov rax, 13
    mov rdi, 1
    lea rsi, [act_hup]
    xor rdx, rdx
    mov r10, 8
    syscall

    ; SIGINT (2)
    mov rax, 13
    mov rdi, 2
    lea rsi, [act_int]
    xor rdx, rdx
    mov r10, 8
    syscall

    ; SIGTERM (15)
    mov rax, 13
    mov rdi, 15
    lea rsi, [act_term]
    xor rdx, rdx
    mov r10, 8
    syscall

    ; SIGPIPE (13) -> SIG_IGN
    mov rax, 13
    mov rdi, 13
    lea rsi, [act_pipe]
    xor rdx, rdx
    mov r10, 8
    syscall
    ret

; --- Async-signal-safe handlers: only touch flags and forward to workers. ---
sig_handler_term:
    mov byte [draining], 1
    mov rsi, 15                 ; SIGTERM
    jmp forward_to_children

sig_handler_hup:
    mov byte [hup_pending], 1
    mov rsi, 1                  ; SIGHUP

; In: RSI = signal to forward to every worker.
forward_to_children:
    xor rcx, rcx
.loop:
    cmp rcx, [child_count]
    jae .done
    mov rdi, [child_pids + rcx * 8]
    mov rax, 62                 ; sys_kill (clobbers RCX, so save the index)
    push rcx
    syscall
    pop rcx
    inc rcx
    jmp .loop
.done:
    ret

; Return trampoline required on x86_64 (SA_RESTORER).
sig_restorer:
    mov rax, 15                 ; rt_sigreturn
    syscall
