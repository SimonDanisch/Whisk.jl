# whisk_stack.s — access to the stack pointer of the C stack in linear memory.
#
# `__stack_pointer` is a wasm global that only compiled code can read or write; C has
# no expression for it. Task switching (whisk_fiber.c) needs both.
	.text
	.globaltype	__stack_pointer, i64

	.globl	whisk_get_stack_pointer
	.type	whisk_get_stack_pointer,@function
whisk_get_stack_pointer:
	.functype	whisk_get_stack_pointer () -> (i64)
	global.get	__stack_pointer
	end_function

	.globl	whisk_set_stack_pointer
	.type	whisk_set_stack_pointer,@function
whisk_set_stack_pointer:
	.functype	whisk_set_stack_pointer (i64) -> ()
	local.get	0
	global.set	__stack_pointer
	end_function
