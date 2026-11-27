// <link.h> for wasm: the dynamic-loader introspection API sys.c is written against.
// A wasm module is one statically linked object: there are no program headers and no
// loaded objects to walk (src/whisk_posix.c: dl_iterate_phdr visits nothing).
#ifndef WHISK_LINK_H
#define WHISK_LINK_H
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint32_t p_type;
    uintptr_t p_vaddr;
    uintptr_t p_memsz;
} Elf_Phdr;
#define ElfW(type) Elf_##type
#define PT_LOAD 1

struct dl_phdr_info {
    uintptr_t dlpi_addr;
    const char *dlpi_name;
    const Elf_Phdr *dlpi_phdr;
    uint16_t dlpi_phnum;
};
int dl_iterate_phdr(int (*callback)(struct dl_phdr_info *info, size_t size, void *data), void *data);

struct link_map {
    uintptr_t l_addr;
    char *l_name;
};
#define RTLD_DI_LINKMAP 2
int dlinfo(void *handle, int request, void *info);
#endif
