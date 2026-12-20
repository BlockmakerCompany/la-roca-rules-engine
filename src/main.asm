; =============================================================================
; Module: src/main.asm
; Responsibility: Bootstrapper. Parses the environment, optionally forks
;   RULES_WORKERS independent workers (SO_REUSEPORT distributes the load) and
;   starts the server in every process.
; =============================================================================

extern config_parse
extern server_start
extern rules_workers

section .bss
    global child_pids
    child_pids  resq 64
    global child_count
    child_count resq 1

section .text
    global _start
    global reap_children

_start:
    cld
    ; argc at [rsp]; envp = rsp + 16 + argc * 8
    mov rax, [rsp]
    lea rdi, [rsp + 16 + rax * 8]
    call config_parse

    ; --- Optional multi-process workers ---
    mov rcx, [rules_workers]
    cmp rcx, 1
    jbe .serve
    dec rcx
.fork:
    push rcx
    mov rax, 57                 ; sys_fork
    syscall
    test rax, rax
    jz .child
    ; Parent: record the worker pid
    mov rcx, [child_count]
    cmp rcx, 64
    jae .skip_record
    mov [child_pids + rcx * 8], rax
    inc qword [child_count]
.skip_record:
    pop rcx
    dec rcx
    jnz .fork
    jmp .serve
.child:
    pop rcx
    mov qword [child_count], 0  ; a worker has no children of its own
.serve:
    call server_start

    mov rax, 60
    xor rdi, rdi
    syscall

; -----------------------------------------------------------------------------
; Function: reap_children
; Responsibility: Wait for every forked worker to exit before terminating the
;                 supervising process (keeps the drain budget in a container).
; -----------------------------------------------------------------------------
reap_children:
    cmp qword [child_count], 0
    je .done
.loop:
    mov rax, 61                 ; sys_wait4
    mov rdi, -1
    xor rsi, rsi
    xor rdx, rdx
    xor r10, r10
    syscall
    cmp rax, -4                 ; EINTR
    je .loop
    cmp rax, -10                ; ECHILD
    je .done
    test rax, rax
    js .done
    jmp .loop
.done:
    ret
