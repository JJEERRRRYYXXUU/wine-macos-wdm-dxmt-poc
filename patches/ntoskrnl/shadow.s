.intel_syntax noprefix
.section .text.shadow,"ax",@progbits

.set SECBASE,                 0x180067000
.set PSGETCURRENTPROCESSID,   0x18001a120
.set IAT_OPENPROCESS,         0x180048110
.set IAT_CLOSEHANDLE,         0x180047fd0
.set IAT_HEAPALLOC,           0x1800480b0
.set IAT_HEAPFREE,            0x1800480c8
.set IAT_NTREADVIRTUALMEMORY, 0x1800485f0
.set IAT_GETMODULEHANDLEW,    0x180048070
.set IAT_GETPROCADDRESS,      0x180048078
.set SHADOW_MAGIC,            0x3831574f44414853   /* "SHADOW18" in memory */

.macro CALLABS target
    .byte 0xe8
    .long \target - SECBASE - . - 4
.endm

.macro CALLIAT target
    .byte 0xff, 0x15
    .long \target - SECBASE - . - 4
.endm

.macro JMPIAT target
    .byte 0xff, 0x25
    .long \target - SECBASE - . - 4
.endm

/* ------------------------------------------------------------------------- */
/* PVOID shadow_map(MDL *mdl)                                                */
/*                                                                            */
/* The caller has already done the original trace logging; this replaces the  */
/* inline StartVa+ByteOffset mapping with a client-process shadow buffer.     */
/*                                                                            */
/* mdl layout (Wine x64): +0x0a MdlFlags, +0x18 MappedSystemVa,               */
/* +0x20 StartVa, +0x28 ByteCount, +0x2c ByteOffset.                          */
/* ------------------------------------------------------------------------- */
.p2align 4
shadow_map:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    push    rdi
    push    rsi
    sub     rsp, 0x48
    mov     rbx, rcx

    /* Already mapped and non-NULL: return the existing mapping directly. */
    test    word ptr [rbx+0x0a], 1
    jz      .Lm_compute
    mov     rdx, qword ptr [rbx+0x18]
    test    rdx, rdx
    jz      .Lm_compute
    mov     rax, rdx
    jmp     .Lm_ret

.Lm_compute:
    mov     r12, qword ptr [rbx+0x20]        /* r12 = StartVa */
    mov     eax, dword ptr [rbx+0x2c]        /* eax = ByteOffset */
    add     r12, rax                         /* r12 = orig_va */
    mov     r13d, dword ptr [rbx+0x28]       /* r13 = len (zero extended) */

    CALLABS PSGETCURRENTPROCESSID            /* patched: client pid on request thread */
    mov     edi, eax                         /* edi = client_pid (DWORD) */
    test    edi, edi
    jz      .Lm_fallback
    test    r13d, r13d
    jz      .Lm_fallback

    /* Actual current process id, same as GetCurrentProcessId():
       TEB->ClientId.UniqueProcess (x64 TEB ClientId is at +0x40). */
    mov     rax, qword ptr gs:[0x30]
    mov     eax, dword ptr [rax+0x40]
    cmp     edi, eax
    je      .Lm_fallback

    /* OpenProcess(PROCESS_VM_READ|PROCESS_VM_WRITE|PROCESS_VM_OPERATION, FALSE, client_pid) */
    mov     ecx, 0x38
    xor     edx, edx
    mov     r8d, edi
    CALLIAT IAT_OPENPROCESS
    mov     r14, rax
    test    r14, r14
    jnz     .Lm_opened

    /* Fallback rights: PROCESS_VM_READ only. */
    mov     ecx, 0x10
    xor     edx, edx
    mov     r8d, edi
    CALLIAT IAT_OPENPROCESS
    mov     r14, rax
    test    r14, r14
    jz      .Lm_fallback

.Lm_opened:
    /* ProcessHeap = TEB->ProcessEnvironmentBlock->ProcessHeap */
    mov     rax, qword ptr gs:[0x30]
    mov     rax, qword ptr [rax+0x60]
    mov     rbp, qword ptr [rax+0x30]

    /* work allocation: 32 + 2 * len bytes */
    mov     rcx, rbp
    xor     edx, edx
    lea     r8, [r13 + r13 + 0x20]
    CALLIAT IAT_HEAPALLOC
    mov     r15, rax
    test    r15, r15
    jz      .Lm_close_fallback

    /* NtReadVirtualMemory(handle, orig_va, buf+32, len, &bytes_read) */
    mov     rcx, r14
    mov     rdx, r12
    lea     r8, [r15+0x20]
    mov     r9, r13
    lea     rax, [rsp+0x28]
    mov     qword ptr [rsp+0x20], rax
    mov     qword ptr [rsp+0x28], 0
    CALLIAT IAT_NTREADVIRTUALMEMORY
    test    eax, eax
    js      .Lm_read_fail
    cmp     qword ptr [rsp+0x28], r13
    jne     .Lm_read_fail

    /* 32-byte header: magic, orig_va, client_pid, len, reserved */
    mov     rax, SHADOW_MAGIC
    mov     qword ptr [r15+0x00], rax
    mov     qword ptr [r15+0x08], r12
    mov     dword ptr [r15+0x10], edi
    mov     dword ptr [r15+0x14], r13d
    mov     qword ptr [r15+0x18], 0

    /* orig_copy = work_buf + len */
    lea     rsi, [r15+0x20]
    lea     rdi, [rsi+r13]
    mov     rcx, r13
    cld
    rep     movsb

    mov     rcx, r14
    CALLIAT IAT_CLOSEHANDLE

    lea     rax, [r15+0x20]
    mov     qword ptr [rbx+0x18], rax
    or      word ptr [rbx+0x0a], 0x8001       /* MDL_INTERNAL | MDL_MAPPED_TO_SYSTEM_VA */
    jmp     .Lm_ret

.Lm_read_fail:
    mov     rcx, rbp
    xor     edx, edx
    mov     r8, r15
    CALLIAT IAT_HEAPFREE
.Lm_close_fallback:
    mov     rcx, r14
    CALLIAT IAT_CLOSEHANDLE
.Lm_fallback:
    mov     qword ptr [rbx+0x18], r12
    or      word ptr [rbx+0x0a], 1
    mov     rax, r12
.Lm_ret:
    add     rsp, 0x48
    pop     rsi
    pop     rdi
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

/* ------------------------------------------------------------------------- */
/* void shadow_unmap(MDL *mdl)                                                */
/* ------------------------------------------------------------------------- */
.p2align 4
shadow_unmap:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    push    rdi
    push    rsi
    sub     rsp, 0x48
    mov     rbx, rcx

    test    word ptr [rbx+0x0a], 0x8000
    jz      .Lu_clear_only

    mov     r12, qword ptr [rbx+0x18]
    test    r12, r12
    jz      .Lu_clear_only
    lea     r13, [r12-0x20]                  /* r13 = header */
    mov     rax, SHADOW_MAGIC
    cmp     qword ptr [r13], rax
    jne     .Lu_clear_only

    mov     r14, qword ptr [r13+0x08]        /* orig_va */
    mov     edi, dword ptr [r13+0x10]        /* client_pid */
    mov     r15d, dword ptr [r13+0x14]       /* len */

    /* Compare work_buf against orig_copy. */
    lea     rsi, [r13+0x20]
    lea     rdx, [rsi+r15]
    xor     ecx, ecx
.Lu_cmp_loop:
    cmp     rcx, r15
    jae     .Lu_free
    mov     al, byte ptr [rsi+rcx]
    cmp     al, byte ptr [rdx+rcx]
    jne     .Lu_dirty
    inc     rcx
    jmp     .Lu_cmp_loop

.Lu_dirty:
    /* NtWriteVirtualMemory is not in ntoskrnl's IAT: resolve it in ntdll. */
    lea     rcx, [rip + .Lu_dll_name]
    CALLIAT IAT_GETMODULEHANDLEW
    test    rax, rax
    jz      .Lu_free
    mov     rcx, rax
    lea     rdx, [rip + .Lu_write_name]
    CALLIAT IAT_GETPROCADDRESS
    test    rax, rax
    jz      .Lu_free
    mov     qword ptr [rsp+0x30], rax

    /* OpenProcess(PROCESS_VM_WRITE|PROCESS_VM_OPERATION, FALSE, client_pid) */
    mov     ecx, 0x28
    xor     edx, edx
    mov     r8d, edi
    CALLIAT IAT_OPENPROCESS
    mov     qword ptr [rsp+0x38], rax
    test    rax, rax
    jz      .Lu_free

    /* call NtWriteVirtualMemory(handle, orig_va, work_buf, len, &written) */
    mov     rcx, rax
    mov     rdx, r14
    lea     r8, [r13+0x20]
    mov     r9d, r15d
    lea     rax, [rsp+0x28]
    mov     qword ptr [rsp+0x20], rax
    mov     qword ptr [rsp+0x28], 0
    call    qword ptr [rsp+0x30]

    mov     rcx, qword ptr [rsp+0x38]
    CALLIAT IAT_CLOSEHANDLE

.Lu_free:
    and     word ptr [rbx+0x0a], 0x7ffe       /* clear MDL_INTERNAL and MDL_MAPPED_TO_SYSTEM_VA */
    mov     rax, qword ptr gs:[0x30]
    mov     rax, qword ptr [rax+0x60]
    mov     rcx, qword ptr [rax+0x30]
    xor     edx, edx
    mov     r8, r13
    CALLIAT IAT_HEAPFREE
    jmp     .Lu_ret

.Lu_clear_only:
    and     word ptr [rbx+0x0a], 0x7ffe
.Lu_ret:
    add     rsp, 0x48
    pop     rsi
    pop     rdi
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

.Lu_dll_name:
    .short  'n','t','d','l','l','.','d','l','l',0
.Lu_write_name:
    .asciz  "NtWriteVirtualMemory"

/* ------------------------------------------------------------------------- */
/* Tail stubs: jump here from inside the original function frames.            */
/* ------------------------------------------------------------------------- */
.p2align 4
shadow_tail_map:                           /* entered after MmMapLockedPages trace */
    mov     rcx, rsi
    call    shadow_map
    add     rsp, 0x30
    pop     rsi
    ret

.p2align 4
shadow_tail_specify:                       /* entered after MmMapLockedPagesSpecifyCache trace */
    mov     rcx, rsi
    call    shadow_map
    add     rsp, 0x50
    pop     rbx
    pop     rdi
    pop     rsi
    ret

.p2align 4
shadow_tail_unmap:                         /* entered after MmUnmapLockedPages trace */
    mov     rcx, rsi
    call    shadow_unmap
    add     rsp, 0x30
    pop     rsi
    ret

.p2align 4
shadow_tail_free:                          /* entered after IoFreeMdl trace */
    mov     rcx, rsi
    call    shadow_unmap
    mov     rax, qword ptr gs:[0x30]
    mov     rax, qword ptr [rax+0x60]
    mov     rcx, qword ptr [rax+0x30]
    xor     edx, edx
    mov     r8, rsi
    add     rsp, 0x30
    pop     rsi
    JMPIAT  IAT_HEAPFREE
