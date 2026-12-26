/*
 * The entry point. Firmware expects a driver to preserve RSI and RDI, but the startup code of gnu-efi (_start) destroys them.
 * So keep them here. RCX and RDX, the arguments, pass through untouched.
 */
	.globl efi_start
	.type efi_start, @function
efi_start:
	push %rsi
	push %rdi
	sub $8, %rsp
	call _start
	add $8, %rsp
	pop %rdi
	pop %rsi
	ret

	.section .note.GNU-stack, "", @progbits
