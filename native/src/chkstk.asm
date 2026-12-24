; Called by clang's code (the XNU kernel library) before taking rax bytes of stack: touches each page. Keeps all registers.
.CODE
___chkstk_ms PROC
    push rcx
    push rax
    cmp rax, 1000h
    lea rcx, [rsp+18h]
    jb last
again:
    sub rcx, 1000h
    or qword ptr [rcx], 0
    sub rax, 1000h
    cmp rax, 1000h
    ja again
last:
    sub rcx, rax
    or qword ptr [rcx], 0
    pop rax
    pop rcx
    ret
___chkstk_ms ENDP
END
