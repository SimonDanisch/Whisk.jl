// whisk_lbt.c — libblastrampoline's management API for a module with its BLAS linked in.
//
// Natively Julia calls BLAS and LAPACK through libblastrampoline (LBT): a library of
// trampolines, one per routine, that are pointed at a BLAS chosen at run time. In a
// wasm module the BLAS is linked in under the very names LBT exports (dgemm_64_, ...),
// so calls bind to it directly and there is nothing to forward. What remains of LBT is
// the small API LinearAlgebra uses to ask which BLAS is active and to configure it.
// It describes the one library there is.
//
// Layouts and constants: libblastrampoline.h, mirrored in LinearAlgebra/src/lbt.jl.
#include <stddef.h>
#include <stdint.h>

#define LBT_INTERFACE_ILP64           64
#define LBT_COMPLEX_RETSTYLE_NORMAL   0
#define LBT_F2C_PLAIN                 0
#define LBT_CBLAS_CONFORMANT          0

typedef struct {
    const char *libname;
    void *handle;
    const char *suffix;
    uint8_t *active_forwards;
    int32_t interface;
    int32_t complex_retstyle;
    int32_t f2c;
    int32_t cblas;
} lbt_library_info_t;

typedef struct {
    lbt_library_info_t **loaded_libs;
    uint32_t build_flags;
    const char **exported_symbols;
    uint32_t num_exported_symbols;
} lbt_config_t;

// LBT's list of exported symbols is its table of trampolines. There are none here, so
// the list is empty and so is each library's bit set of forwarded symbols.
static uint8_t no_forwards[1];
static const char *no_symbols[1];
static lbt_library_info_t linked_blas = {
    .libname = "libblis",
    .handle = NULL,
    .suffix = "64_",
    .active_forwards = no_forwards,
    .interface = LBT_INTERFACE_ILP64,
    .complex_retstyle = LBT_COMPLEX_RETSTYLE_NORMAL,
    .f2c = LBT_F2C_PLAIN,
    .cblas = LBT_CBLAS_CONFORMANT,
};
static lbt_library_info_t *loaded_libs[] = { &linked_blas, NULL };
static lbt_config_t config = {
    .loaded_libs = loaded_libs,
    .build_flags = 0,
    .exported_symbols = no_symbols,
    .num_exported_symbols = 0,
};

const lbt_config_t *lbt_get_config(void) { return &config; }

// Loading another BLAS is not possible. As for a library that cannot be opened, no
// symbol is forwarded and the configuration stays as it is.
int32_t lbt_forward(const char *libname, int32_t clear, int32_t verbose, const char *suffix_hint)
{
    (void)libname; (void)clear; (void)verbose; (void)suffix_hint;
    return 0;
}

// The linked BLAS is built without threading.
int32_t lbt_get_num_threads(void) { return 1; }
void lbt_set_num_threads(int32_t nthreads) { (void)nthreads; }
// OpenBLAS's own setting, which a package calls on the OpenBLAS it brings along
// (IntervalArithmetic, when it is loaded): every BLAS is the linked one.
void openblas_set_num_threads64_(int32_t nthreads) { (void)nthreads; }
int32_t openblas_get_num_threads64_(void) { return 1; }

// The function LBT calls for a routine that no library provides. Every routine a
// module calls is bound at link time, so it is only stored.
static const void *default_func;
const void *lbt_get_default_func(void) { return default_func; }
void lbt_set_default_func(const void *addr) { default_func = addr; }
