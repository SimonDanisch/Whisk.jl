// whisk_nofrontend.c — the runtime's view of a parser and lowering pass that are not
// there. Natively ast.c hosts them (the flisp front end). A Whisk module runs code
// that was lowered when its image was built; turning new source text or expressions
// into code at run time needs the front end, which is not part of this runtime yet.
// The flisp-free parts of ast.c are compiled from jlgen/gen/ast_subset.c.
#include "julia.h"
#include "julia_internal.h"

static _Noreturn void no_frontend(const char *what)
{
    jl_errorf("%s is not available: this wasm runtime has no parser/lowering front end", what);
}

JL_DLLEXPORT jl_value_t *jl_parse(const char *text, size_t text_len, jl_value_t *filename,
                                  size_t lineno, size_t offset, jl_value_t *options)
{
    (void)text; (void)text_len; (void)filename; (void)lineno; (void)offset; (void)options;
    no_frontend("parsing");
}
JL_DLLEXPORT jl_value_t *jl_expand_with_loc_warn(jl_value_t *expr, jl_module_t *inmodule,
                                                 const char *file, int line)
{
    (void)expr; (void)inmodule; (void)file; (void)line;
    no_frontend("lowering");
}
JL_DLLEXPORT jl_value_t *jl_expand_stmt_with_loc(jl_value_t *expr, jl_module_t *inmodule,
                                                 const char *file, int line)
{
    (void)expr; (void)inmodule; (void)file; (void)line;
    no_frontend("lowering");
}
// default constructors are synthesized by lowering when a struct is defined
jl_code_info_t *jl_outer_ctor_body(jl_value_t *thistype, size_t nfields, size_t nsparams,
                                   jl_module_t *inmodule, const char *file, int line)
{
    (void)thistype; (void)nfields; (void)nsparams; (void)inmodule; (void)file; (void)line;
    no_frontend("defining constructors");
}
jl_code_info_t *jl_inner_ctor_body(jl_array_t *fieldkinds, jl_module_t *inmodule, const char *file, int line)
{
    (void)fieldkinds; (void)inmodule; (void)file; (void)line;
    no_frontend("defining constructors");
}

void jl_init_flisp(void) {}

// Lexical classification (flisp/julia_extensions.c). Used when printing symbols: an
// "operator" or "identifier" verdict only changes how a name is quoted in output.
JL_DLLEXPORT int jl_is_operator(const char *sym) { (void)sym; return 0; }
JL_DLLEXPORT int jl_id_start_char(uint32_t wc) JL_NOTSAFEPOINT
{
    return (wc >= 'A' && wc <= 'Z') || (wc >= 'a' && wc <= 'z') || wc == '_' || wc >= 0xA1;
}
JL_DLLEXPORT int jl_id_char(uint32_t wc) JL_NOTSAFEPOINT
{
    return jl_id_start_char(wc) || (wc >= '0' && wc <= '9') || wc == '!';
}
