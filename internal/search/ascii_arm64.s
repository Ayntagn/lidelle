#include "textflag.h"

// NUL and non-ASCII are the signed bytes less than or equal to zero.
// Reduce the signed minimum after all complete 64-byte blocks.
TEXT ·asciiTextVectors(SB), NOSPLIT, $0-25
	MOVD data_base+0(FP), R0
	MOVD data_len+8(FP), R1
	VMOVI $0x7f, V4.B16
ascii:
	VLD1.P 64(R0), [V0.B16, V1.B16, V2.B16, V3.B16]
	VSMIN V0.B16, V1.B16, V0.B16
	VSMIN V2.B16, V3.B16, V2.B16
	VSMIN V0.B16, V2.B16, V0.B16
	VSMIN V0.B16, V4.B16, V4.B16
	SUBS $64, R1, R1
	BNE ascii
	VSMINV V4.B16, V0
	VMOV V0.B[0], R0
	MOVB R0, R0
	CMP $0, R0
	CSET GT, R0
	MOVB R0, ret+24(FP)
	RET

// Check the first and last letter at 32 successive candidate starts.
// The caller supplies the number of starts rounded down to a multiple of 32.
TEXT ·foldPairVectors(SB), NOSPLIT, $0-56
	MOVD data_base+0(FP), R0
	MOVD n+24(FP), R1
	MOVD distance+32(FP), R2
	MOVBU first+40(FP), R3
	MOVBU last+41(FP), R4
	MOVD R0, R5
	ADD R2, R0, R2
	VMOVI $0x20, V2.B16
	VDUP R3, V3.B16
	VDUP R4, V4.B16
pair:
	VLD1.P 32(R0), [V0.B16, V1.B16]
	VLD1.P 32(R2), [V5.B16, V6.B16]
	VORR V2.B16, V0.B16, V0.B16
	VORR V2.B16, V1.B16, V1.B16
	VORR V2.B16, V5.B16, V5.B16
	VORR V2.B16, V6.B16, V6.B16
	VCMEQ V3.B16, V0.B16, V0.B16
	VCMEQ V3.B16, V1.B16, V1.B16
	VCMEQ V4.B16, V5.B16, V5.B16
	VCMEQ V4.B16, V6.B16, V6.B16
	VAND V0.B16, V5.B16, V0.B16
	VAND V1.B16, V6.B16, V1.B16
	VORR V0.B16, V1.B16, V7.B16
	VUMAXV V7.B16, V8
	VMOV V8.B[0], R6
	CBNZ R6, found
	SUBS $32, R1, R1
	BNE pair
	MOVD $-1, R0
	MOVD R0, ret+48(FP)
	RET
found:
	SUB $32, R0, R0
	VMOV V0.D[0], R6
	CBNZ R6, low
	VMOV V0.D[1], R7
	CBNZ R7, high
	ADD $16, R0, R0
	VMOV V1.D[0], R6
	CBNZ R6, low
	VMOV V1.D[1], R7
high:
	ADD $8, R0, R0
	MOVD R7, R6
low:
	RBIT R6, R6
	CLZ R6, R6
	LSR $3, R6, R6
	SUB R5, R0, R0
	ADD R6, R0, R0
	MOVD R0, ret+48(FP)
	RET
