// whisk_symbols.h — the module's symbols by name (whisk_dl.c).
#ifndef WHISK_SYMBOLS_H
#define WHISK_SYMBOLS_H

// One entry of the table Whisk links into modules that run code which was not compiled
// into them (src/symboltable.jl). `signature` is the type of a function: the letter of
// its result ('v' for none) and of each parameter, with 'i', 'j', 'f', 'd' for the wasm
// types i32, i64, f32, f64, and a final '.' for the pointer through which a variadic
// function takes its variable arguments. It is NULL for data.
typedef struct {
    const char *name;
    void *address;
    const char *signature;
} whisk_symbol_t;

// The symbol called `name` (also tried as the runtime's internal `i`-prefixed name),
// or NULL if the module has no such symbol or no symbol table.
const whisk_symbol_t *whisk_find_symbol(const char *name);
// The symbol at `address`, or NULL.
const whisk_symbol_t *whisk_symbol_at(void *address);
// The address of the symbol called `name`; an error that names it if there is none.
void *whisk_require_symbol(const char *name);

#endif
