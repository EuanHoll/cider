; Helpers for faults.c: code that keeps data in the SysV red zone across a fault.
.code
; int redzone(void *newstack): fills 128 bytes below rsp on another stack, faults on fs:[0]
; (FS base 0), and returns how many of the 16 red-zone words changed.
redzone PROC
    push rbx
    mov rbx, rsp
    mov rsp, rcx
    mov rdx, 1122334455667788h
    mov rcx, 16
fill: mov rax, rcx
    neg rax
    mov [rsp+rax*8], rdx
    dec rcx
    jnz fill
    xor eax, eax
    wrfsbase rax
    mov r8, qword ptr fs:[0]
    xor eax, eax
    mov rcx, 16
chk: mov r9, rcx
    neg r9
    cmp [rsp+r9*8], rdx
    je same
    inc eax
same: dec rcx
    jnz chk
    mov rsp, rbx
    pop rbx
    ret
redzone ENDP
END
