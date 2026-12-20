; =============================================================================
; Module: src/utils/config.asm
; Responsibility: Parse environment variables into runtime configuration.
; Layout: table-driven ("KEY=", kind, target). No libc, no allocation.
; =============================================================================

section .bss
    global log_level
    log_level             resb 1

    global listen_port
    listen_port           resq 1

    global rules_workers
    rules_workers         resq 1

    global max_connections
    max_connections       resq 1

    global concrete_shm_enabled
    concrete_shm_enabled  resb 1

    global concrete_shm_path
    concrete_shm_path     resq 1

    global concrete_req_block
    concrete_req_block    resq 1

    global concrete_resp_block
    concrete_resp_block   resq 1

    global rules_shm_port
    rules_shm_port        resq 1

    global concrete_wake_port
    concrete_wake_port    resq 1

    global concrete_verdict_block
    concrete_verdict_block resq 1

    global concrete_mailbox_enabled
    concrete_mailbox_enabled resb 1

section .data
    default_shm_path db "/dev/shm/concrete.data", 0

    k_log_level   db "LOG_LEVEL="
    k_log_level_l equ $ - k_log_level
    k_port        db "PORT="
    k_port_l      equ $ - k_port
    k_workers     db "RULES_WORKERS="
    k_workers_l   equ $ - k_workers
    k_maxconn     db "MAX_CONNECTIONS="
    k_maxconn_l   equ $ - k_maxconn
    k_shm         db "CONCRETE_SHM="
    k_shm_l       equ $ - k_shm
    k_req         db "CONCRETE_REQ_BLOCK="
    k_req_l       equ $ - k_req
    k_resp        db "CONCRETE_RESP_BLOCK="
    k_resp_l      equ $ - k_resp
    k_shm_port    db "RULES_SHM_PORT="
    k_shm_port_l  equ $ - k_shm_port
    k_wake        db "CONCRETE_WAKE_PORT="
    k_wake_l      equ $ - k_wake
    k_verdict     db "CONCRETE_VERDICT_BLOCK="
    k_verdict_l   equ $ - k_verdict
    k_mailbox     db "CONCRETE_MAILBOX="
    k_mailbox_l   equ $ - k_mailbox

    ; Kinds
    KIND_LEVEL    equ 0
    KIND_U64      equ 1
    KIND_STR      equ 2
    KIND_SHM      equ 3

    ; Table entry: [key_ptr 8][key_len 8][kind 8][target 8]
    align 8
    key_table:
        dq k_log_level, k_log_level_l, KIND_LEVEL, log_level
        dq k_port,      k_port_l,      KIND_U64,   listen_port
        dq k_workers,   k_workers_l,   KIND_U64,   rules_workers
        dq k_maxconn,   k_maxconn_l,   KIND_U64,   max_connections
        dq k_shm,       k_shm_l,       KIND_SHM,   concrete_shm_path
        dq k_req,       k_req_l,       KIND_U64,   concrete_req_block
        dq k_resp,      k_resp_l,      KIND_U64,   concrete_resp_block
        dq k_shm_port,  k_shm_port_l,  KIND_U64,   rules_shm_port
        dq k_wake,      k_wake_l,      KIND_U64,   concrete_wake_port
        dq k_verdict,   k_verdict_l,   KIND_U64,   concrete_verdict_block
        dq k_mailbox,   k_mailbox_l,   KIND_U64,   concrete_mailbox_enabled
    key_table_end:
    KEY_COUNT equ (key_table_end - key_table) / 32

section .text
    global config_parse

; -----------------------------------------------------------------------------
; Function: config_parse
; In: RDI = envp (NULL-terminated array of "KEY=VALUE" strings)
; Out: Global configuration populated. Preserves nothing (boot-time).
; -----------------------------------------------------------------------------
config_parse:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15

    ; --- Defaults ---
    mov qword [listen_port], 8080
    mov qword [rules_workers], 1
    mov qword [max_connections], 128
    mov byte [concrete_shm_enabled], 0
    lea rax, [default_shm_path]
    mov [concrete_shm_path], rax
    mov qword [concrete_req_block], 62
    mov qword [concrete_resp_block], 63
    mov qword [rules_shm_port], 8082
    mov qword [concrete_wake_port], 0
    mov qword [concrete_verdict_block], 0
    mov byte [concrete_mailbox_enabled], 1

    mov r15, rdi            ; R15 = envp cursor

.env_loop:
    mov rsi, [r15]
    test rsi, rsi
    jz .done

    lea rbx, [key_table]
    mov r14, KEY_COUNT

.try_key:
    mov rdi, [rbx]          ; Key string
    mov rcx, [rbx + 8]      ; Key length
    push rsi
    cld
    repe cmpsb
    pop rsi
    je .matched

    add rbx, 32
    dec r14
    jnz .try_key

.next_env:
    add r15, 8
    jmp .env_loop

.matched:
    mov rax, rsi
    add rax, [rbx + 8]      ; RAX = value pointer
    mov rdx, [rbx + 24]     ; RDX = target
    mov rcx, [rbx + 16]     ; RCX = kind

    cmp rcx, KIND_LEVEL
    je .kind_level
    cmp rcx, KIND_U64
    je .kind_u64
    cmp rcx, KIND_SHM
    je .kind_shm

    ; KIND_STR
    mov [rdx], rax
    jmp .next_env

.kind_level:
    mov al, [rax]
    cmp al, 't'
    je .level_trace
    cmp al, 'e'
    je .level_error
    jmp .next_env
.level_trace:
    mov byte [log_level], 2
    jmp .next_env
.level_error:
    mov byte [log_level], 1
    jmp .next_env

.kind_u64:
    xor r10, r10           ; accumulator
.digits:
    movzx rcx, byte [rax]
    sub rcx, '0'
    cmp rcx, 9
    ja .store_u64
    imul r10, r10, 10
    add r10, rcx
    inc rax
    jmp .digits
.store_u64:
    mov [rdx], r10
    jmp .next_env

.kind_shm:
    ; CONCRETE_SHM=1 (or empty) selects the default slab path; otherwise the
    ; value is the slab path itself.
    mov byte [concrete_shm_enabled], 1
    cmp byte [rax], 0
    je .shm_default
    cmp byte [rax], '1'
    jne .shm_path
    cmp byte [rax + 1], 0
    jne .shm_path
.shm_default:
    lea rdx, [default_shm_path]
    mov [concrete_shm_path], rdx
    jmp .next_env
.shm_path:
    mov [concrete_shm_path], rax
    jmp .next_env

.done:
    ; Verdict block defaults to the response block when not configured.
    cmp qword [concrete_verdict_block], 0
    jne .ret
    mov rax, [concrete_resp_block]
    mov [concrete_verdict_block], rax

.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
