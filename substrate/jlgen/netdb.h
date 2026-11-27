// <netdb.h> for wasm: WASI preview 1 has no name resolution. Julia's jl_uv.c is written
// against `struct addrinfo`; the lookups themselves report "not supported"
// (uv_getaddrinfo in src/whisk_uv_unsupported.c), so no value of this type ever exists.
#ifndef WHISK_NETDB_H
#define WHISK_NETDB_H
#include <sys/socket.h>

struct addrinfo {
    int ai_flags;
    int ai_family;
    int ai_socktype;
    int ai_protocol;
    socklen_t ai_addrlen;
    struct sockaddr *ai_addr;
    char *ai_canonname;
    struct addrinfo *ai_next;
};
#define AI_PASSIVE 0x01
#define AI_CANONNAME 0x02
#endif
