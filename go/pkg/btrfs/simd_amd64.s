//go:build amd64

#include "textflag.h"

// func isAllZeroAVX2(p *byte, n int) bool
TEXT ·isAllZeroAVX2(SB), NOSPLIT, $0-17
	MOVQ p+0(FP), DI
	MOVQ n+8(FP), CX

loop128:
	CMPQ CX, $128
	JL   loop32
	VMOVDQU 0(DI), Y0
	VPOR    32(DI), Y0, Y0
	VPOR    64(DI), Y0, Y0
	VPOR    96(DI), Y0, Y0
	VPTEST  Y0, Y0
	JNZ  not_zero_avx
	ADDQ $128, DI
	SUBQ $128, CX
	JMP  loop128

loop32:
	CMPQ CX, $32
	JL   done_avx
	VMOVDQU 0(DI), Y0
	VPTEST  Y0, Y0
	JNZ  not_zero_avx
	ADDQ $32, DI
	SUBQ $32, CX
	JMP  loop32

done_avx:
	VZEROUPPER

loop8:
	CMPQ CX, $8
	JL   loop1
	CMPQ 0(DI), $0
	JNE  ret_false
	ADDQ $8, DI
	SUBQ $8, CX
	JMP  loop8

loop1:
	TESTQ CX, CX
	JZ    ret_true
	CMPB  0(DI), $0
	JNE   ret_false
	INCQ  DI
	DECQ  CX
	JMP   loop1

not_zero_avx:
	VZEROUPPER
ret_false:
	MOVB $0, ret+16(FP)
	RET

ret_true:
	MOVB $1, ret+16(FP)
	RET
