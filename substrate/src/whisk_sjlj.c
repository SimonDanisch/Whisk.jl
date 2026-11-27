// whisk_sjlj.c — runtime support for setjmp/longjmp on wasm exception handling.
//
// With `-mllvm -wasm-enable-sjlj`, LLVM 18 rewrites every function that calls setjmp:
// the setjmp call registers its jmp_buf in a per-invocation table (saveSetjmp), and a
// catch block around the function's calls asks, for each longjmp that unwinds through
// it, whether the target jmp_buf was registered in this invocation (testSetjmp).
// longjmp itself is a wasm `throw` of the tag __c_longjmp (__wasm_longjmp, provided by
// the sysroot's libsetjmp). These three helpers are the part LLVM 18 expects from the
// C library; LLVM 19 replaced them with __wasm_setjmp/__wasm_setjmp_test.
//
// Reference: emscripten system/lib/compiler-rt/emscripten_setjmp.c.
#include <stdint.h>
#include <stdlib.h>

// The table's layout is fixed by the caller: LLVM allocates it as `malloc(40)`, stores
// a 32-bit zero at its start and passes a capacity of 4. That is room for four entries
// of two 32-bit fields plus the terminating entry, on wasm32 and wasm64 alike.
typedef struct {
    uint32_t id;        // nonzero id of a registered jmp_buf, 0 terminates the table
    uint32_t label;     // which setjmp call site of the function it belongs to
} TableEntry;

static uint32_t setjmp_id = 0;
static uint32_t temp_ret0 = 0;

// second return value of saveSetjmp (the possibly grown table size)
void setTempRet0(uint32_t value) { temp_ret0 = value; }
uint32_t getTempRet0(void) { return temp_ret0; }

TableEntry *saveSetjmp(uintptr_t *env, uint32_t label, TableEntry *table, uint32_t size)
{
    uint32_t i = 0;
    if (++setjmp_id == 0)                // 0 marks the end of a table
        setjmp_id = 1;
    *env = setjmp_id;                    // the jmp_buf carries its registration id
    while (i < size) {
        if (table[i].id == 0) {
            table[i].id = setjmp_id;
            table[i].label = label;
            table[i + 1].id = 0;         // keep the table terminated
            setTempRet0(size);
            return table;
        }
        i++;
    }
    size *= 2;
    table = (TableEntry*)realloc(table, sizeof(TableEntry) * (size + 1));
    if (table == NULL)
        abort();
    table = saveSetjmp(env, label, table, size);
    setTempRet0(size);
    return table;
}

// `id` is the word a longjmp found in its jmp_buf, as stored by saveSetjmp.
uint32_t testSetjmp(uintptr_t id, TableEntry *table, uint32_t size)
{
    for (uint32_t i = 0; i < size; i++) {
        uint32_t curr = table[i].id;
        if (curr == 0)
            break;
        if (curr == id)
            return table[i].label;
    }
    return 0;
}
