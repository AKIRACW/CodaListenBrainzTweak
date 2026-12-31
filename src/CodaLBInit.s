// CodaListenBrainz.dylib load-time constructor.
// Pure Swift cannot declare a Mach-O constructor in __DATA,__mod_init_func
// directly, so this tiny assembly stub places the Swift @_cdecl function
// pointer in the module initializer section. No Objective-C is involved.

.section __DATA,__mod_init_func,mod_init_funcs
.p2align 3
.quad _CodaLBInit
// Swift instance-method call trampolines.
// Swift passes `self` in x20 (callee-saved), explicit arguments in
// x0, x1, ... -- unlike C/ObjC where the first argument is x0. Calling
// a resolved Swift method through a plain C function pointer therefore
// hands it garbage as self and crashes. These stubs shuffle registers:
// save caller x20/lr, put self in x20, argument (if any) in x0, branch.
.text
.p2align 2
.globl _LBSWCallVoid
.private_extern _LBSWCallVoid
_LBSWCallVoid:            // x0 = fn, x1 = self
    stp x20, x30, [sp, #-16]!
    mov x16, x0
    mov x20, x1
    mov x0, #0
    blr x16
    ldp x20, x30, [sp], #16
    ret
.globl _LBSWCallBool
.private_extern _LBSWCallBool
_LBSWCallBool:            // x0 = fn, x1 = self, x2 = Bool arg
    stp x20, x30, [sp, #-16]!
    mov x16, x0
    mov x20, x1
    mov x0, x2
    blr x16
    ldp x20, x30, [sp], #16
    ret
.globl _LBSWGetBool
.private_extern _LBSWGetBool
_LBSWGetBool:            // x0 = fn, x1 = self; returns Bool in x0
    stp x20, x30, [sp, #-16]!
    mov x16, x0
    mov x20, x1
    mov x0, #0
    blr x16
    ldp x20, x30, [sp], #16
    ret
