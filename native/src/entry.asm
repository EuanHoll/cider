; The boundary between Mac code (System V calling convention, its own stack, thread data in FS)
; and Windows code (Win64 convention, the thread's Windows stack, GS = TEB always).
EXTERN host_dispatch:PROC
EXTERN tls_offset:DWORD                 ; offset of our TLS slot inside the TEB
EXTERN ns_per_tick:QWORD                ; nanoseconds per processor clock tick, 32.32 fixed point
EXTERN realtime_offset:QWORD            ; Unix time minus monotonic time, in ns

T_HOSTRSP EQU 00h
T_RAX EQU 08h
T_RIP EQU 10h
T_RBX EQU 18h
T_RDX EQU 20h
T_RSI EQU 28h
T_RDI EQU 30h
T_RBP EQU 38h
T_RSP EQU 40h
T_R8  EQU 48h
T_R9  EQU 50h
T_R10 EQU 58h
T_R12 EQU 60h
T_R13 EQU 68h
T_R14 EQU 70h
T_R15 EQU 78h
T_FS  EQU 80h
T_CARRY EQU 88h
T_XMM EQU 90h

.code
; Same contract as the `syscall` instruction: rax = number, rcx = return address, r11 is lost.
; Nothing is written to the Mac stack, because leaf functions keep data below rsp there.
host_entry PROC
    mov r11d, tls_offset
    mov r11, gs:[r11]
    mov [r11+T_RAX], rax
    mov [r11+T_RIP], rcx
    mov [r11+T_RBX], rbx
    mov [r11+T_RDX], rdx
    mov [r11+T_RSI], rsi
    mov [r11+T_RDI], rdi
    mov [r11+T_RBP], rbp
    mov [r11+T_RSP], rsp
    mov [r11+T_R8], r8
    mov [r11+T_R9], r9
    mov [r11+T_R10], r10
    mov [r11+T_R12], r12
    mov [r11+T_R13], r13
    mov [r11+T_R14], r14
    mov [r11+T_R15], r15
    movaps [r11+T_XMM], xmm0
    movaps [r11+T_XMM+10h], xmm1
    movaps [r11+T_XMM+20h], xmm2
    movaps [r11+T_XMM+30h], xmm3
    movaps [r11+T_XMM+40h], xmm4
    movaps [r11+T_XMM+50h], xmm5
    mov rsp, [r11+T_HOSTRSP]
    mov rcx, r11
    mov rbx, r11
    sub rsp, 20h
    cld
    call host_dispatch
    mov r11, rbx
resume_mac::
    mov rax, [r11+T_FS]
    wrfsbase rax
    mov rax, [r11+T_RAX]
    mov rbx, [r11+T_RBX]
    mov rdx, [r11+T_RDX]
    mov rsi, [r11+T_RSI]
    mov rdi, [r11+T_RDI]
    mov rbp, [r11+T_RBP]
    mov r8, [r11+T_R8]
    mov r9, [r11+T_R9]
    mov r10, [r11+T_R10]
    mov r12, [r11+T_R12]
    mov r13, [r11+T_R13]
    mov r14, [r11+T_R14]
    mov r15, [r11+T_R15]
    movaps xmm0, [r11+T_XMM]
    movaps xmm1, [r11+T_XMM+10h]
    movaps xmm2, [r11+T_XMM+20h]
    movaps xmm3, [r11+T_XMM+30h]
    movaps xmm4, [r11+T_XMM+40h]
    movaps xmm5, [r11+T_XMM+50h]
    mov rcx, [r11+T_RIP]
    mov rsp, [r11+T_RSP]
    bt dword ptr [r11+T_CARRY], 0
    jmp rcx
host_entry ENDP

; void enter_mac(Thread *t): saves the host's registers and runs Mac code. May nest.
enter_mac PROC
    push rbx
    push rbp
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    sub rsp, 0A0h
    movups [rsp], xmm6
    movups [rsp+10h], xmm7
    movups [rsp+20h], xmm8
    movups [rsp+30h], xmm9
    movups [rsp+40h], xmm10
    movups [rsp+50h], xmm11
    movups [rsp+60h], xmm12
    movups [rsp+70h], xmm13
    movups [rsp+80h], xmm14
    movups [rsp+90h], xmm15
    push qword ptr [rcx+T_HOSTRSP]      ; now rsp is 16-byte aligned
    mov [rcx+T_HOSTRSP], rsp
    mov r11, rcx
    jmp resume_mac
enter_mac ENDP

; void leave_mac(Thread *t): returns from the innermost enter_mac.
leave_mac PROC
    mov rsp, [rcx+T_HOSTRSP]
    pop qword ptr [rcx+T_HOSTRSP]
    movups xmm6, [rsp]
    movups xmm7, [rsp+10h]
    movups xmm8, [rsp+20h]
    movups xmm9, [rsp+30h]
    movups xmm10, [rsp+40h]
    movups xmm11, [rsp+50h]
    movups xmm12, [rsp+60h]
    movups xmm13, [rsp+70h]
    movups xmm14, [rsp+80h]
    movups xmm15, [rsp+90h]
    add rsp, 0A0h
    pop r15
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbp
    pop rbx
    cld
    ret
leave_mac ENDP

; u64 call_slots(u64 function, const u64 *slots, u64 n): calls a Windows function whose arguments are 8 bytes each. The first
; four go into both kinds of registers, so it does not matter which of them are floating point.
call_slots PROC FRAME
    push rbp
    .pushreg rbp
    push rsi
    .pushreg rsi
    push rdi
    .pushreg rdi
    mov rbp, rsp
    .setframe rbp, 0
    .endprolog
    mov rax, rcx
    mov rsi, rdx
    lea rcx, [r8+5]                     ; at least 4, and an even number: rsp is 16-byte aligned here
    and rcx, -2
    mov r9, rcx
    shl r9, 3
    sub rsp, r9
    mov rdi, rsp
    mov rcx, r8
    rep movsq
    mov rcx, [rdx]
    mov r8, [rdx+10h]
    mov r9, [rdx+18h]
    mov rdx, [rdx+8]
    movq xmm0, rcx
    movq xmm1, rdx
    movq xmm2, r8
    movq xmm3, r9
    call rax
    lea rsp, [rbp]
    pop rdi
    pop rsi
    pop rbp
    ret
call_slots ENDP

; int fast_clock_gettime(int clock, struct timespec *): System V convention, called by Mac code without
; entering the host. mach_absolute_time ends up here, so it has to be fast. -1: use the system call.
fast_clock_gettime PROC
    xor r8d, r8d
    test edi, edi
    cmovz r8, realtime_offset
    jz go
    cmp edi, 1                          ; MONOTONIC
    je go
    cmp edi, 4                          ; MONOTONIC_RAW
    je go
    cmp edi, 7                          ; BOOTTIME
    je go
    or eax, -1
    ret
go: rdtsc
    shl rdx, 32
    or rax, rdx
    mul ns_per_tick
    shrd rax, rdx, 32
    add rax, r8
    xor edx, edx
    mov ecx, 1000000000
    div rcx
    mov [rsi], rax
    mov [rsi+8], rdx
    xor eax, eax
    ret
fast_clock_gettime ENDP
; u64 peek(const u64 *): the fault handler goes on at the RET with 0.
PUBLIC peek_at
peek PROC
peek_here::
    mov rax, [rcx]
    ret
peek ENDP
.const
peek_at QWORD peek_here
END
