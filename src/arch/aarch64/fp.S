/* Parte del contexto SIMD/FP que el kernel nunca toca: q4-q31, FPCR y FPSR.
 * El kernel se compila sin NEON y su ensamblador solo usa q0-q3, que viajan en
 * el frame de excepción. x0 = fp.State (464 bytes, alineado a 16).
 */
.arch_extension fp
.arch_extension simd
.macro FP_REGISTERS op, base=x0
    \op q4,q5,[\base,#16]
    \op q6,q7,[\base,#48]
    \op q8,q9,[\base,#80]
    \op q10,q11,[\base,#112]
    \op q12,q13,[\base,#144]
    \op q14,q15,[\base,#176]
    \op q16,q17,[\base,#208]
    \op q18,q19,[\base,#240]
    \op q20,q21,[\base,#272]
    \op q22,q23,[\base,#304]
    \op q24,q25,[\base,#336]
    \op q26,q27,[\base,#368]
    \op q28,q29,[\base,#400]
    \op q30,q31,[\base,#432]
.endm

.section .text.nano_fp_save,"ax",%progbits
.balign 4
.global nano_fp_save
.type nano_fp_save,%function
nano_fp_save:
    mrs x1,fpcr
    mrs x2,fpsr
    stp x1,x2,[x0]
    FP_REGISTERS stp
    ret
.size nano_fp_save,.-nano_fp_save

.section .text.nano_fp_load,"ax",%progbits
.balign 4
.global nano_fp_load
.type nano_fp_load,%function
nano_fp_load:
    ldp x1,x2,[x0]
    msr fpcr,x1
    msr fpsr,x2
    FP_REGISTERS ldp
    ret
.size nano_fp_load,.-nano_fp_load


/* x0 = previous State, x1 = next State, disjoint, IRQ masked.
 * The register set and order are identical to save + load; one call boundary.
 */
.section .text.nano_fp_switch,"ax",%progbits
.balign 4
.global nano_fp_switch
.type nano_fp_switch,%function
nano_fp_switch:
    mrs x2,fpcr
    mrs x3,fpsr
    stp x2,x3,[x0]
    FP_REGISTERS stp,x0
    ldp x2,x3,[x1]
    msr fpcr,x2
    msr fpsr,x3
    FP_REGISTERS ldp,x1
    ret
.size nano_fp_switch,.-nano_fp_switch
