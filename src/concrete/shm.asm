; =============================================================================
; Module: src/concrete/shm.asm
; Responsibility: Optional attachment to the Concrete POSIX SHM slab
;   (/dev/shm/concrete.data) plus the read-only DSL accessors:
;     shm_i64(block, slot)  -> Float64 (atomic 8-byte load)
;     shm_f64(block, slot)  -> Float64 (atomic 8-byte load)
;     shm_str(block)       -> String  (tear-safe 64-byte double read)
;   Block 0 (Concrete metadata) and blocks > 63 are strictly rejected.
; =============================================================================

%define SLAB_SIZE 4096

extern concrete_shm_enabled
extern concrete_shm_path
extern concrete_req_block
extern concrete_resp_block
extern concrete_mailbox_enabled
extern concrete_wake_port
extern rules_shm_port
extern log_config_error

section .bss
    global shm_base
    shm_base       resq 1
    shm_fd         resq 1
    shm_scratch_i  resq 1
    shm_scratch    resb 8 * 72   ; ring of 64-byte string copies (+NUL)
    shm_rule_buf   resb 4096     ; expanded @shm rules

section .data
    msg_bad_blocks db "CONCRETE_REQ_BLOCK/CONCRETE_RESP_BLOCK must be in 1..63 and distinct", 0
    msg_bad_ports  db "RULES_SHM_PORT/CONCRETE_WAKE_PORT out of range", 0
    msg_open_fail  db "cannot open CONCRETE_SHM slab", 0
    msg_map_fail   db "mmap of CONCRETE_SHM slab failed", 0
    prefix_shm     db "@shm:", 0

section .text
    global shm_init
    global shm_resolve
    global expand_shm_rules

; -----------------------------------------------------------------------------
; Function: shm_init
; Responsibility: Validate configuration and map the slab when enabled.
; -----------------------------------------------------------------------------
shm_init:
    cmp byte [concrete_shm_enabled], 0
    je .disabled

    ; --- Block validation (1..63, distinct) ---
    mov rax, [concrete_req_block]
    cmp rax, 1
    jb .bad_blocks
    cmp rax, 63
    ja .bad_blocks
    mov rcx, [concrete_resp_block]
    cmp rcx, 1
    jb .bad_blocks
    cmp rcx, 63
    ja .bad_blocks
    cmp rax, rcx
    je .bad_blocks

    ; --- Port validation ---
    mov rax, [rules_shm_port]
    cmp rax, 1
    jb .bad_ports
    cmp rax, 65535
    ja .bad_ports
    mov rax, [concrete_wake_port]
    cmp rax, 65535
    ja .bad_ports

    ; --- Open the slab (read-only in context-only mode) ---
    mov rsi, 0                  ; O_RDONLY
    cmp byte [concrete_mailbox_enabled], 0
    je .check_wake_open
    mov rsi, 2                  ; O_RDWR (mailbox writes)
.check_wake_open:
    cmp qword [concrete_wake_port], 0
    je .open
    mov rsi, 2
.open:
    mov rax, 2                  ; sys_open
    mov rdi, [concrete_shm_path]
    xor rdx, rdx
    syscall
    test rax, rax
    js .open_fail
    mov [shm_fd], rax

    ; --- mmap 4096 bytes, MAP_SHARED ---
    mov rax, 9                  ; sys_mmap
    xor rdi, rdi
    mov rsi, SLAB_SIZE
    mov rdx, 1                  ; PROT_READ (context-only base)
    cmp byte [concrete_mailbox_enabled], 0
    je .check_wake
    mov rdx, 3                  ; PROT_READ | PROT_WRITE
.check_wake:
    cmp qword [concrete_wake_port], 0
    je .prot_done
    mov rdx, 3
.prot_done:
    mov r10, 1                  ; MAP_SHARED
    mov r8, [shm_fd]
    xor r9, r9
    syscall
    test rax, rax
    js .map_fail
    mov [shm_base], rax
.disabled:
    ret

.bad_blocks:
    lea rsi, [msg_bad_blocks]
    jmp .fatal
.bad_ports:
    lea rsi, [msg_bad_ports]
    jmp .fatal
.open_fail:
    lea rsi, [msg_open_fail]
    jmp .fatal
.map_fail:
    lea rsi, [msg_map_fail]
.fatal:
    call log_config_error
    mov rax, 60
    mov rdi, 1
    syscall

; -----------------------------------------------------------------------------
; Function: shm_resolve
; Responsibility: Evaluate a shm_* accessor. Called from get_operand /
;                 parse_and_store_value with RDI at '('.
; In:  RDI = '(' pointer, RDX = 1 (i64), 2 (f64), 3 (str)
; Out: RAX = 1 (Float in XMM0) | 2 (String in R12) | 3 (error)
;      RDI advanced past the closing ')'.
; Preserves: RBX, RBP, R14.
; -----------------------------------------------------------------------------
shm_resolve:
    push rbx
    push r8
    push r9
    mov rbx, rdx

    inc rdi                     ; skip '('
    call .skip_sp
    call .parse_u64
    mov r8, rax                 ; block
    call .skip_sp

    cmp rbx, 3
    je .str_arg

    ; scalar: expect ", slot)"
    cmp byte [rdi], ','
    jne .err
    inc rdi
    call .skip_sp
    call .parse_u64
    mov r9, rax                 ; slot
    call .skip_sp
    cmp byte [rdi], ')'
    jne .err
    inc rdi

    ; bounds: block 1..63, slot 0..7
    cmp r8, 1
    jb .err
    cmp r8, 63
    ja .err
    cmp r9, 7
    ja .err

    mov rax, r8
    shl rax, 6
    lea rax, [rax + r9 * 8]
    add rax, [shm_base]

    cmp rbx, 1
    je .i64
    movq xmm0, [rax]            ; f64: single 8-byte load
    mov rax, 1
    jmp .out
.i64:
    mov rax, [rax]              ; i64: single 8-byte load
    cvtsi2sd xmm0, rax
    mov rax, 1
    jmp .out

.str_arg:
    ; string: expect ")"
    cmp byte [rdi], ')'
    jne .err
    inc rdi
    cmp r8, 1
    jb .err
    cmp r8, 63
    ja .err

    mov rax, r8
    shl rax, 6
    add rax, [shm_base]
    call shm_stable_string     ; -> R12
    mov rax, 2
    jmp .out

.err:
    mov rax, 3
.out:
    pop r9
    pop r8
    pop rbx
    ret

; --- local helpers (scoped to shm_resolve) ---
.skip_sp:
    cmp byte [rdi], ' '
    jne .sp_done
    inc rdi
    jmp .skip_sp
.sp_done:
    ret

.parse_u64:
    xor rax, rax
.loop:
    movzx rcx, byte [rdi]
    sub rcx, '0'
    cmp rcx, 9
    ja .parse_done
    imul rax, rax, 10
    add rax, rcx
    inc rdi
    jmp .loop
.parse_done:
    ret

; -----------------------------------------------------------------------------
; Function: shm_stable_string
; Responsibility: Tear-safe 64-byte read: double movdqu + lfence + pcmpeqb
;                 retry, then copy into a rotating scratch slot (NUL kept).
; In:  RAX = block address
; Out: R12 = pointer to the stabilized, NUL-terminated copy
; -----------------------------------------------------------------------------
shm_stable_string:
    push rax
    push rbx
    push rcx
    push rdx
    push rdi

    ; Scratch slot (ring of 8 x 72 bytes)
    mov rcx, [shm_scratch_i]
    and rcx, 7
    inc qword [shm_scratch_i]
    imul rcx, rcx, 72
    lea rdx, [shm_scratch]
    add rdx, rcx

    xor r10, r10
.retry:
    movdqu xmm0, [rax]
    movdqu xmm1, [rax + 16]
    movdqu xmm2, [rax + 32]
    movdqu xmm3, [rax + 48]
    lfence
    movdqu xmm4, [rax]
    movdqu xmm5, [rax + 16]
    movdqu xmm6, [rax + 32]
    movdqu xmm7, [rax + 48]
    pcmpeqb xmm4, xmm0
    pcmpeqb xmm5, xmm1
    pcmpeqb xmm6, xmm2
    pcmpeqb xmm7, xmm3
    pand xmm4, xmm5
    pand xmm6, xmm7
    pand xmm4, xmm6
    pmovmskb ecx, xmm4
    cmp ecx, 0xFFFF
    je .stable
    inc r10
    cmp r10, 1000
    jb .retry
.stable:
    movdqu [rdx], xmm0
    movdqu [rdx + 16], xmm1
    movdqu [rdx + 32], xmm2
    movdqu [rdx + 48], xmm3
    mov byte [rdx + 64], 0      ; force terminator past the block
    mov r12, rdx

    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; -----------------------------------------------------------------------------
; Function: expand_shm_rules
; Responsibility: Replace lines of the form "@shm:<block>" by the stabilized
;                 content of the Concrete block. Returns the original pointer
;                 untouched when there is nothing to expand.
; In:  RDI = rules region
; Out: RAX = pointer to use (original or shm_rule_buf)
; -----------------------------------------------------------------------------
expand_shm_rules:
    cmp byte [concrete_shm_enabled], 0
    je .passthrough

    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r12, rdi                ; source
    mov r13, r12
    mov r14, 1                  ; at line start

    ; --- Detection pass: any line starting with '@'? ---
.detect:
    mov al, [r13]
    test al, al
    jz .no_expand
    cmp al, 0x0A
    jne .not_nl
    mov r14, 1
    inc r13
    jmp .detect
.not_nl:
    cmp r14, 1
    jne .advance
    cmp al, '@'
    je .expand
.advance:
    xor r14, r14
    inc r13
    jmp .detect

.no_expand:
    mov rax, r12
    jmp .ret

    ; --- Expansion pass ---
.expand:
    lea rbx, [shm_rule_buf]     ; destination
    mov r13, r12               ; source cursor
.line:
    cmp byte [r13], 0
    je .end
    cmp byte [r13], '@'
    jne .copy_plain

    ; Try "@shm:<n>" at the line start.
    mov rdi, r13
    lea rsi, [prefix_shm]
    mov rcx, 5
    push rdi
    cld
    repe cmpsb
    pop rdi
    jne .copy_plain

    ; Parse block number from r13+5.
    lea rdi, [r13 + 5]
    xor r15, r15
    xor rcx, rcx
.parse:
    movzx rax, byte [rdi]
    sub rax, '0'
    cmp rax, 9
    ja .parsed
    imul r15, r15, 10
    add r15, rax
    inc rdi
    inc rcx
    jmp .parse
.parsed:
    test rcx, rcx
    jz .copy_plain
    cmp r15, 1
    jb .copy_plain
    cmp r15, 63
    ja .copy_plain

    ; Read the block and append its content.
    mov rax, r15
    shl rax, 6
    add rax, [shm_base]
    push rdi
    call shm_stable_string     ; R12 used as output -> save it first
    pop rdi
    ; NOTE: shm_stable_string clobbers R12; the source cursor was saved in R13.
    mov rsi, r12
.append_block:
    mov al, [rsi]
    test al, al
    jz .skip_line
    mov [rbx], al
    inc rsi
    inc rbx
    jmp .append_block

.skip_line:
    ; Advance the source to the end of this line.
.skip_loop:
    mov al, [r13]
    test al, al
    jz .end
    inc r13
    cmp al, 0x0A
    jne .skip_loop
    jmp .line

.copy_plain:
    mov al, [r13]
    mov [rbx], al
    test al, al
    jz .end
    inc r13
    inc rbx
    cmp al, 0x0A
    jne .copy_plain
    jmp .line

.end:
    mov byte [rbx], 0
    lea rax, [shm_rule_buf]
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

.passthrough:
    mov rax, rdi
    ret
