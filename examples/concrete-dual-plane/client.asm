; =============================================================================
; examples/concrete-dual-plane/client.asm
; Reference x86_64 Assembly client for the La Roca Concrete SHM Query Mailbox.
;
; Build: nasm -f elf64 client.asm -o client.o && ld -o client client.o
; Usage: ./client            (queries: 7>2)
; =============================================================================

%define SLAB_SIZE   4096
%define REQ_BLOCK   62
%define RESP_BLOCK  63
%define BELL_PORT   8082

section .data
    slab_path db "/dev/shm/concrete.data", 0
    rule      db "7>2", 0
    one       db 1
    msg_ok    db "verdict: true", 0x0A
    msg_ok_l  equ $ - msg_ok
    msg_no    db "verdict: false", 0x0A
    msg_no_l  equ $ - msg_no
    msg_err   db "status: error", 0x0A
    msg_err_l equ $ - msg_err

    bell_addr:
        dw 2                    ; AF_INET
        dw 0                    ; port (filled at runtime, network order)
        dd 0x0100007F           ; 127.0.0.1
        dq 0

section .bss
    slab_base resq 1
    bell_fd   resq 1

section .text
    global _start
_start:
    ; --- open(slab) ---
    mov rax, 2
    lea rdi, [slab_path]
    mov rsi, 2                  ; O_RDWR
    xor rdx, rdx
    syscall
    test rax, rax
    js .exit
    mov r8, rax                 ; fd

    ; --- mmap 4096 bytes, RW, MAP_SHARED ---
    mov rax, 9
    xor rdi, rdi
    mov rsi, SLAB_SIZE
    mov rdx, 3
    mov r10, 1
    xor r9, r9
    syscall
    test rax, rax
    js .exit
    mov [slab_base], rax

    ; --- UDP doorbell socket ---
    mov rax, 41
    mov rdi, 2
    mov rsi, 2                  ; SOCK_DGRAM
    xor rdx, rdx
    syscall
    mov [bell_fd], rax

    ; htons(8082): 8082 = 0x1F92 -> network-order bytes 0x1F, 0x92
    mov byte [bell_addr + 2], 0x1F
    mov byte [bell_addr + 3], 0x92

    ; connect(bell, 127.0.0.1:8082)
    mov rax, 42
    mov rdi, [bell_fd]
    lea rsi, [bell_addr]
    mov rdx, 16
    syscall

    ; --- Invalidate stale response, fill request block ---
    mov rax, [slab_base]
    add rax, RESP_BLOCK * 64
    mov qword [rax], 0          ; no stale resp_id can match
    mov rax, [slab_base]
    add rax, REQ_BLOCK * 64
    mov byte [rax + 8], 1       ; mode
    mov byte [rax + 9], '7'
    mov byte [rax + 10], '>'
    mov byte [rax + 11], '2'
    mov byte [rax + 12], 0
    mov qword [rax], 1         ; req_id written last

    ; --- Ring the doorbell ---
    mov rax, 44                ; sendto
    mov rdi, [bell_fd]
    lea rsi, [one]
    mov rdx, 1
    xor r10, r10
    xor r8, r8
    xor r9, r9
    syscall

    ; --- Spin until resp_id == 1 ---
    mov rcx, [slab_base]
    add rcx, RESP_BLOCK * 64
.spin:
    cmp qword [rcx], 1
    jne .spin

    mov al, [rcx + 8]           ; status
    test al, al
    jnz .error
    cmp byte [rcx + 9], 1       ; verdict
    jne .false
    mov rax, 1
    mov rdi, 1
    lea rsi, [msg_ok]
    mov rdx, msg_ok_l
    syscall
    jmp .exit
.false:
    mov rax, 1
    mov rdi, 1
    lea rsi, [msg_no]
    mov rdx, msg_no_l
    syscall
    jmp .exit
.error:
    mov rax, 1
    mov rdi, 1
    lea rsi, [msg_err]
    mov rdx, msg_err_l
    syscall
.exit:
    mov rax, 60
    xor rdi, rdi
    syscall
