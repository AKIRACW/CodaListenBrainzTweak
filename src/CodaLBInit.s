// CodaListenBrainz.dylib load-time constructor.
// Pure Swift cannot declare a Mach-O constructor in __DATA,__mod_init_func
// directly, so this tiny assembly stub places the Swift @_cdecl function
// pointer in the module initializer section. No Objective-C is involved.

.section __DATA,__mod_init_func,mod_init_funcs
.p2align 3
.quad _CodaLBInit