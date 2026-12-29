/* Dos instancias del mismo bucle CPU-bound. x0=ProbeState, x1=1 o 2.
 * Sin llamadas, yield, WFI (salvo fallo) ni acceso a heap. Cada hilo
 * instala patrones propios de GPR, FPCR, FPSR, Q0/Q31 y una palabra en pila.
 */
.arch_extension fp
.arch_extension simd
.section .text.scheduler_probe, "ax", %progbits
.balign 4
.global nano_worker_probe
.type nano_worker_probe, %function
nano_worker_probe:
    mov x9, x1
    mov x19, x1
    mov x20, x0
    add x28, x1, #256
    mvn x26, x28
    lsl x23, x1, #22
    msr fpcr, x23
    msr fpsr, x1
    dup v0.2d, x28
    dup v31.2d, x26
    .irp r,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30
    add x10,x28,#\r
    dup v\r\().2d,x10
    .endr
    sub sp, sp, #16
    mov x21, sp
    stp x28, x26, [sp]
.global nano_worker_loop
nano_worker_loop:
    ldr x10, [x0, #16]
    cmp x1, x10
    b.ne 2f
    cmp x9, x10
    b.ne 2f
    cmp x19, x10
    b.ne 2f
    cmp x0, x20
    b.ne 2f
    add x10, x10, #256
    cmp x28, x10
    b.ne 2f
    mvn x10, x10
    cmp x26, x10
    b.ne 2f
    mov x10, sp
    cmp x10, x21
    b.ne 2f
    ldp x10, x11, [sp]
    cmp x10, x28
    b.ne 2f
    cmp x11, x26
    b.ne 2f
    mrs x10, fpcr
    cmp x10, x23
    b.ne 2f
    mrs x10, fpsr
    cmp x10, x1
    b.ne 2f
    umov x10, v0.d[0]
    cmp x10, x28
    b.ne 2f
    umov x10, v0.d[1]
    cmp x10, x28
    b.ne 2f
    umov x10, v31.d[0]
    cmp x10, x26
    b.ne 2f
    umov x10, v31.d[1]
    cmp x10, x26
    b.ne 2f
    .irp r,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30
    add x11,x28,#\r
    umov x10,v\r\().d[0]
    cmp x10,x11
    b.ne 2f
    umov x10,v\r\().d[1]
    cmp x10,x11
    b.ne 2f
    .endr
    ldr x10, [x0]
    add x10, x10, #1
    str x10, [x0]
    b nano_worker_loop
2:
    mov x10, #1
    str x10, [x0, #8]
3:
    wfi
    b 3b
.global nano_worker_end
nano_worker_end:
.size nano_worker_probe, . - nano_worker_probe

/* Observación no destructiva, solo FPCR/FPSR y las dos mitades de q31. */
.section .text.scheduler_probe_fp,"ax",%progbits
.balign 4
.global nano_probe_fp_tail
.type nano_probe_fp_tail,%function
nano_probe_fp_tail:
    mrs x1,fpcr
    mrs x2,fpsr
    stp x1,x2,[x0]
    str q31,[x0,#16]
    ret
.size nano_probe_fp_tail,.-nano_probe_fp_tail
