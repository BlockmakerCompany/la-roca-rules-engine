; =============================================================================
; Module: src/utils/logger.asm
; Responsibility: Trace logging (gated by LOG_LEVEL) and structured JSON
;   lifecycle/error events on stderr. Never allocates.
; =============================================================================

extern log_level
extern listen_port
extern concrete_shm_enabled

section .bss
    json_buf resb 1024

section .data
    j_boot_a    db '{"level":"info","event":"boot","port":', 0
    j_boot_b    db ',"shm":', 0
    j_boot_end  db '}', 0x0A, 0
    j_true      db 'true', 0
    j_false     db 'false', 0

    j_shutdown  db '{"level":"info","event":"shutdown"}', 0x0A, 0
    j_sighup    db '{"level":"info","event":"sighup","action":"cache_flush"}', 0x0A, 0

    j_err_a     db '{"level":"error","event":"http_error","status":', 0
    j_err_tp    db ',"traceparent":"', 0
    j_err_end   db '}', 0x0A, 0
    j_err_end_tp db '"}', 0x0A, 0

    j_fatal_a   db '{"level":"fatal","event":"config_error","message":"', 0
    j_fatal_end db '"}', 0x0A, 0

section .text
    global log_internal_str
    global log_internal_char
    global log_msg_with_char
    global log_error_str
    global log_boot
    global log_shutdown
    global log_sighup
    global log_http_error
    global log_config_error

; -----------------------------------------------------------------------------
; Function: log_internal_str (RSI = string)
; Debug/trace only: emitted when LOG_LEVEL=trace.
; Preserves RAX, RDX and RDI like the original logger contract.
; -----------------------------------------------------------------------------
log_internal_str:
    cmp byte [log_level], 2
    jb .skip
    push rdi
    push rdx
    push rax
    mov rdi, 1
    call write_cstr
    pop rax
    pop rdx
    pop rdi
.skip:
    ret

; -----------------------------------------------------------------------------
; Function: log_error_str (RSI = string) - always written to stderr.
; -----------------------------------------------------------------------------
log_error_str:
    mov rdi, 2
    call write_cstr
    ret

; -----------------------------------------------------------------------------
; Function: log_internal_char (AL = char) - trace only.
; -----------------------------------------------------------------------------
log_internal_char:
    cmp byte [log_level], 2
    jb .skip
    push rax
    mov rdx, 1
    mov rdi, 1
    mov rsi, rsp
    mov rax, 1
    syscall
    pop rax
.skip:
    ret

; -----------------------------------------------------------------------------
; Function: log_msg_with_char (RSI = msg, AL = char) - trace only.
; -----------------------------------------------------------------------------
log_msg_with_char:
    push rax
    call log_internal_str
    pop rax
    call log_internal_char
    ret

; -----------------------------------------------------------------------------
; Lifecycle events (always on stderr).
; -----------------------------------------------------------------------------
log_boot:
    lea rdi, [json_buf]
    lea rsi, [j_boot_a]
    call jappend_str
    mov rax, [listen_port]
    call jappend_u64
    lea rsi, [j_boot_b]
    call jappend_str
    cmp byte [concrete_shm_enabled], 0
    je .no_shm
    lea rsi, [j_true]
    jmp .shm
.no_shm:
    lea rsi, [j_false]
.shm:
    call jappend_str
    lea rsi, [j_boot_end]
    call jappend_str
    jmp json_flush

log_shutdown:
    lea rsi, [j_shutdown]
    mov rdi, 2
    jmp write_cstr

log_sighup:
    lea rsi, [j_sighup]
    mov rdi, 2
    jmp write_cstr

; -----------------------------------------------------------------------------
; Function: log_http_error
; In: RDI = HTTP status, RSI = traceparent value ptr (or 0), RDX = value length
; -----------------------------------------------------------------------------
log_http_error:
    push rbx
    push r12
    push r13
    mov rbx, rdi               ; status
    mov r12, rsi               ; traceparent ptr
    mov r13, rdx               ; traceparent len

    lea rdi, [json_buf]
    lea rsi, [j_err_a]
    call jappend_str
    mov rax, rbx
    call jappend_u64

    test r12, r12
    jz .close
    lea rsi, [j_err_tp]
    call jappend_str
    mov rcx, r13
    cld
.copy:
    test rcx, rcx
    jz .copied
    mov al, [r12]
    mov [rdi], al
    inc r12
    inc rdi
    dec rcx
    jmp .copy
.copied:
    lea rsi, [j_err_end_tp]
    jmp .finish
.close:
    lea rsi, [j_err_end]
.finish:
    call jappend_str

    pop r13
    pop r12
    pop rbx
    jmp json_flush

; -----------------------------------------------------------------------------
; Function: log_config_error (RSI = message). Does not exit; caller decides.
; -----------------------------------------------------------------------------
log_config_error:
    push rsi
    lea rdi, [json_buf]
    lea rsi, [j_fatal_a]
    call jappend_str
    pop rsi
    call jappend_str
    lea rsi, [j_fatal_end]
    call jappend_str
    jmp json_flush

; -----------------------------------------------------------------------------
; Internal helpers
; -----------------------------------------------------------------------------

; write_cstr: RSI = string, RDI = fd
write_cstr:
    push rdi
    xor rdx, rdx
.len:
    cmp byte [rsi + rdx], 0
    je .write
    inc rdx
    jmp .len
.write:
    mov rax, 1
    pop rdi
    syscall
    ret

; jappend_str: RSI = source (NUL), RDI = destination
jappend_str:
    cld
.loop:
    lodsb
    test al, al
    jz .done
    stosb
    jmp .loop
.done:
    ret

; jappend_u64: RAX = value, RDI = destination
jappend_u64:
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

; json_flush: RDI = end of the JSON line
json_flush:
    lea rsi, [json_buf]
    mov rdx, rdi
    sub rdx, rsi
    mov rax, 1
    mov rdi, 2
    syscall
    ret
