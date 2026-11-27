// whisk_uv_fs.c — libuv's file operations for wasm (natively src/unix/fs.c).
//
// Every operation is the POSIX call of the wasm libc, which reaches the host through
// WASI, and runs inside its uv_fs_* call: with one thread there is no pool to run it on.
// A request with a callback (FileWatching polls files that way) differs only in how the
// result is delivered: by the loop, on its next turn.
//
// The numbers differ on both sides of each call: Base passes the host's `open` flags
// and expects the host's error codes (gen/host_constants.h), while the libc has its own.
// Declarations: jlgen/uv.h.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include "uv.h"
#include "whisk_uv.h"

int uv_translate_sys_error(int sys_errno)
{
    switch (sys_errno) {
    case 0: return 0;
#include "uv_errno_cases.inc"
    // WASI's "this file descriptor may not do that"
    case ENOTCAPABLE: return UV_EPERM;
    default: return UV_UNKNOWN;
    }
}

const char *uv_err_name(int err)
{
    switch (err) {
#define XX(code, message) case UV_##code: return #code;
    WHISK_UV_ERRNO_MAP(XX)
#undef XX
    default: return "UNKNOWN";
    }
}

const char *uv_strerror(int err)
{
    switch (err) {
#define XX(code, message) case UV_##code: return message;
    WHISK_UV_ERRNO_MAP(XX)
#undef XX
    default: return "unknown error";
    }
}

// --- requests -----------------------------------------------------------------------------
#define WHISK_UV_REQ_TYPES(XX)                                                             \
    XX(UV_REQ, uv_req_t) XX(UV_CONNECT, uv_connect_t) XX(UV_WRITE, uv_write_t)            \
    XX(UV_SHUTDOWN, uv_shutdown_t) XX(UV_UDP_SEND, uv_udp_send_t) XX(UV_FS, uv_fs_t)      \
    XX(UV_WORK, uv_work_t) XX(UV_GETADDRINFO, uv_getaddrinfo_t)                           \
    XX(UV_GETNAMEINFO, uv_getnameinfo_t)

size_t uv_req_size(uv_req_type type)
{
    switch (type) {
#define XX(code, struct_type) case code: return sizeof(struct_type);
    WHISK_UV_REQ_TYPES(XX)
#undef XX
    default: return (size_t)-1;
    }
}
void *uv_req_get_data(const uv_req_t *req) { return req->data; }
void uv_req_set_data(uv_req_t *req, void *data) { req->data = data; }

static void fs_begin(uv_fs_t *req, uv_loop_t *loop, const char *path, uv_fs_cb cb)
{
    req->type = UV_FS;
    req->loop = loop;
    req->result = 0;
    req->ptr = NULL;
    // the callback runs after the call returned: it gets a path of its own, as in libuv
    req->owned_path = cb != NULL && path != NULL ? strdup(path) : NULL;
    req->path = req->owned_path != NULL ? req->owned_path : path;
    req->directory = NULL;
    req->owned = NULL;
    req->cb = cb;
    req->next_finished = NULL;
}

// Finish a request with `result`, a count or a libuv error. A request with a callback
// is handed to the loop, in the order the requests were made.
static int fs_finish(uv_fs_t *req, ssize_t result)
{
    req->result = result;
    if (req->cb == NULL)
        return (int)result;
    uv_fs_t **link = &req->loop->finished_fs;
    while (*link != NULL)
        link = &(*link)->next_finished;
    *link = req;
    return 0;
}

// Finish a request with the result of a POSIX call (-1 and errno on failure).
static int fs_end(uv_fs_t *req, ssize_t result)
{
    return fs_finish(req, result < 0 ? uv_translate_sys_error(errno) : result);
}

int whisk_uv_fs_pending(const uv_loop_t *loop) { return loop->finished_fs != NULL; }

void whisk_uv_fs_run(uv_loop_t *loop)
{
    uv_fs_t *req = loop->finished_fs;
    loop->finished_fs = NULL;
    while (req != NULL) {
        uv_fs_t *next = req->next_finished;
        req->cb(req);                    // usually cleans up and frees the request
        req = next;
    }
}

void uv_fs_req_cleanup(uv_fs_t *req)
{
    if (req->directory != NULL)
        closedir((DIR*)req->directory);
    free(req->owned);
    free(req->owned_path);
    req->directory = NULL;
    req->owned = req->owned_path = NULL;
}
ssize_t uv_fs_get_result(const uv_fs_t *req) { return req->result; }
void *uv_fs_get_ptr(const uv_fs_t *req) { return req->ptr; }
const char *uv_fs_get_path(const uv_fs_t *req) { return req->path; }
uv_stat_t *uv_fs_get_statbuf(uv_fs_t *req) { return &req->statbuf; }

// --- open, read, write --------------------------------------------------------------------
static int libc_open_flags(int host)
{
    int flags;
    switch (host & (WHISK_HOST_O_WRONLY | WHISK_HOST_O_RDWR)) {
    case WHISK_HOST_O_WRONLY: flags = O_WRONLY; break;
    case WHISK_HOST_O_RDWR: flags = O_RDWR; break;
    default: flags = O_RDONLY;
    }
    // flags that are 0 on the host do not exist there and are never set
#define FLAG(name) if (WHISK_HOST_##name != 0 && (host & WHISK_HOST_##name) == WHISK_HOST_##name) flags |= name
    FLAG(O_APPEND); FLAG(O_CREAT); FLAG(O_EXCL); FLAG(O_TRUNC); FLAG(O_NONBLOCK);
    FLAG(O_SYNC); FLAG(O_DSYNC); FLAG(O_DIRECTORY); FLAG(O_NOFOLLOW); FLAG(O_CLOEXEC);
#undef FLAG
    return flags;
}

int uv_fs_open(uv_loop_t *loop, uv_fs_t *req, const char *path, int flags, int mode, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    return fs_end(req, open(path, libc_open_flags(flags), mode));
}

int uv_fs_close(uv_loop_t *loop, uv_fs_t *req, uv_file file, uv_fs_cb cb)
{
    fs_begin(req, loop, NULL, cb);
    return fs_end(req, close(file));
}

// offset < 0 means "at the file position"
int uv_fs_read(uv_loop_t *loop, uv_fs_t *req, uv_file file, const uv_buf_t bufs[],
               unsigned int nbufs, int64_t offset, uv_fs_cb cb)
{
    fs_begin(req, loop, NULL, cb);
    ssize_t total = 0;
    for (unsigned int i = 0; i < nbufs; i++) {
        ssize_t n = offset < 0 ? read(file, bufs[i].base, bufs[i].len)
                               : pread(file, bufs[i].base, bufs[i].len, offset + total);
        if (n < 0)
            return fs_end(req, total > 0 ? total : -1);
        total += n;
        if ((size_t)n < bufs[i].len)
            break;
    }
    return fs_end(req, total);
}

int uv_fs_write(uv_loop_t *loop, uv_fs_t *req, uv_file file, const uv_buf_t bufs[],
                unsigned int nbufs, int64_t offset, uv_fs_cb cb)
{
    fs_begin(req, loop, NULL, cb);
    ssize_t total = 0;
    for (unsigned int i = 0; i < nbufs; i++) {
        // stdout and stderr may have been redirected (dup2 in whisk_uv_pipe.c)
        if (whisk_uv_redirected_write(&file, bufs[i].base, bufs[i].len)) {
            total += (ssize_t)bufs[i].len;
            continue;
        }
        ssize_t n = offset < 0 ? write(file, bufs[i].base, bufs[i].len)
                               : pwrite(file, bufs[i].base, bufs[i].len, offset + total);
        if (n < 0)
            return fs_end(req, total > 0 ? total : -1);
        total += n;
        if ((size_t)n < bufs[i].len)
            break;
    }
    return fs_end(req, total);
}

int uv_fs_sendfile(uv_loop_t *loop, uv_fs_t *req, uv_file out_fd, uv_file in_fd,
                   int64_t in_offset, size_t length, uv_fs_cb cb)
{
    fs_begin(req, loop, NULL, cb);
    char buffer[65536];
    ssize_t total = 0;
    while ((size_t)total < length) {
        size_t want = length - (size_t)total < sizeof(buffer) ? length - (size_t)total : sizeof(buffer);
        ssize_t n = pread(in_fd, buffer, want, in_offset + total);
        if (n < 0)
            return fs_end(req, -1);
        if (n == 0)
            break;
        for (ssize_t written = 0; written < n;) {
            ssize_t w = write(out_fd, buffer + written, (size_t)(n - written));
            if (w < 0)
                return fs_end(req, -1);
            written += w;
        }
        total += n;
    }
    return fs_end(req, total);
}

int uv_fs_ftruncate(uv_loop_t *loop, uv_fs_t *req, uv_file file, int64_t offset, uv_fs_cb cb)
{
    fs_begin(req, loop, NULL, cb);
    return fs_end(req, ftruncate(file, offset));
}

// --- status -------------------------------------------------------------------------------
static int stat_end(uv_fs_t *req, int rc, const struct stat *st)
{
    if (rc != 0)
        return fs_end(req, -1);
    uv_stat_t *out = &req->statbuf;
    memset(out, 0, sizeof(*out));
    out->st_dev = st->st_dev;
    out->st_mode = st->st_mode;
    out->st_nlink = st->st_nlink;
    out->st_ino = st->st_ino;
    out->st_size = (uint64_t)st->st_size;
    out->st_blksize = (uint64_t)st->st_blksize;
    out->st_blocks = (uint64_t)st->st_blocks;
    out->st_atim = (uv_timespec_t){ st->st_atim.tv_sec, st->st_atim.tv_nsec };
    out->st_mtim = (uv_timespec_t){ st->st_mtim.tv_sec, st->st_mtim.tv_nsec };
    out->st_ctim = (uv_timespec_t){ st->st_ctim.tv_sec, st->st_ctim.tv_nsec };
    out->st_birthtim = out->st_ctim;
    req->ptr = out;
    return fs_end(req, 0);
}

int uv_fs_stat(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    struct stat st;
    return stat_end(req, stat(path, &st), &st);
}

int uv_fs_lstat(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    struct stat st;
    return stat_end(req, lstat(path, &st), &st);
}

int uv_fs_fstat(uv_loop_t *loop, uv_fs_t *req, uv_file file, uv_fs_cb cb)
{
    fs_begin(req, loop, NULL, cb);
    struct stat st;
    return stat_end(req, fstat(file, &st), &st);
}

int uv_fs_statfs(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    struct statvfs vfs;
    if (statvfs(path, &vfs) != 0)
        return fs_end(req, -1);
    uv_statfs_t *out = (uv_statfs_t*)calloc(1, sizeof(uv_statfs_t));
    if (out == NULL)
        return fs_finish(req, UV_ENOMEM);
    out->f_bsize = vfs.f_bsize;
    out->f_blocks = vfs.f_blocks;
    out->f_bfree = vfs.f_bfree;
    out->f_bavail = vfs.f_bavail;
    out->f_files = vfs.f_files;
    out->f_ffree = vfs.f_ffree;
    req->ptr = req->owned = (char*)out;
    return fs_end(req, 0);
}

int uv_fs_access(uv_loop_t *loop, uv_fs_t *req, const char *path, int mode, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    return fs_end(req, access(path, mode));
}

// WASI has neither permissions nor owners
int uv_fs_chmod(uv_loop_t *loop, uv_fs_t *req, const char *path, int mode, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    (void)mode;
    return fs_finish(req, UV_ENOSYS);
}

int uv_fs_chown(uv_loop_t *loop, uv_fs_t *req, const char *path, unsigned uid, unsigned gid, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    (void)uid; (void)gid;
    return fs_finish(req, UV_ENOSYS);
}

int uv_fs_futime(uv_loop_t *loop, uv_fs_t *req, uv_file file, double atime, double mtime, uv_fs_cb cb)
{
    fs_begin(req, loop, NULL, cb);
    struct timespec times[2];
    times[0].tv_sec = (time_t)atime;
    times[0].tv_nsec = (long)((atime - (double)times[0].tv_sec) * 1e9);
    times[1].tv_sec = (time_t)mtime;
    times[1].tv_nsec = (long)((mtime - (double)times[1].tv_sec) * 1e9);
    return fs_end(req, futimens(file, times));
}

// --- names --------------------------------------------------------------------------------
int uv_fs_unlink(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    return fs_end(req, unlink(path));
}

int uv_fs_mkdir(uv_loop_t *loop, uv_fs_t *req, const char *path, int mode, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    return fs_end(req, mkdir(path, (mode_t)mode));
}

int uv_fs_rmdir(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    return fs_end(req, rmdir(path));
}

int uv_fs_rename(uv_loop_t *loop, uv_fs_t *req, const char *path, const char *new_path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    return fs_end(req, rename(path, new_path));
}

int uv_fs_link(uv_loop_t *loop, uv_fs_t *req, const char *path, const char *new_path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    return fs_end(req, link(path, new_path));
}

int uv_fs_symlink(uv_loop_t *loop, uv_fs_t *req, const char *path, const char *new_path,
                  int flags, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    (void)flags;                         // they select the kind of link on Windows
    return fs_end(req, symlink(path, new_path));
}

int uv_fs_readlink(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    char *target = (char*)malloc(PATH_MAX + 1);
    if (target == NULL)
        return fs_finish(req, UV_ENOMEM);
    ssize_t length = readlink(path, target, PATH_MAX);
    if (length < 0) {
        free(target);
        return fs_end(req, -1);
    }
    target[length] = '\0';
    req->ptr = req->owned = target;
    return fs_end(req, 0);
}

int uv_fs_realpath(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    char *resolved = realpath(path, NULL);
    if (resolved == NULL)
        return fs_end(req, -1);
    req->ptr = req->owned = resolved;
    return fs_end(req, 0);
}

// The template ends in "XXXXXX", which is replaced until the name is free.
int uv_fs_mkdtemp(uv_loop_t *loop, uv_fs_t *req, const char *tpl, uv_fs_cb cb)
{
    fs_begin(req, loop, NULL, cb);
    static const char alphabet[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    size_t length = strlen(tpl);
    if (length < 6 || strcmp(tpl + length - 6, "XXXXXX") != 0)
        return fs_finish(req, UV_EINVAL);
    char *path = strdup(tpl);
    if (path == NULL)
        return fs_finish(req, UV_ENOMEM);
    req->path = req->owned = path;
    for (int attempt = 0; attempt < 100; attempt++) {
        unsigned char random[6];
        if (getentropy(random, sizeof(random)) != 0)
            return fs_end(req, -1);
        for (int i = 0; i < 6; i++)
            path[length - 6 + (size_t)i] = alphabet[random[i] % (sizeof(alphabet) - 1)];
        if (mkdir(path, 0700) == 0)
            return fs_end(req, 0);
        if (errno != EEXIST)
            return fs_end(req, -1);
    }
    errno = EEXIST;
    return fs_end(req, -1);
}

// --- directories --------------------------------------------------------------------------
// libuv reads the whole directory in uv_fs_scandir and returns the number of entries.
// Julia only tests the result for an error and then iterates, so the directory is
// read while iterating instead.
int uv_fs_scandir(uv_loop_t *loop, uv_fs_t *req, const char *path, int flags, uv_fs_cb cb)
{
    fs_begin(req, loop, path, cb);
    (void)flags;
    DIR *directory = opendir(path);
    if (directory == NULL)
        return fs_end(req, -1);
    req->directory = directory;
    return fs_end(req, 0);
}

int uv_fs_scandir_next(uv_fs_t *req, uv_dirent_t *ent)
{
    if (req->result < 0)
        return (int)req->result;
    if (req->directory == NULL)
        return UV_EOF;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir((DIR*)req->directory);
        if (entry == NULL)
            return errno != 0 ? uv_translate_sys_error(errno) : UV_EOF;
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0)
            continue;
        ent->name = entry->d_name;       // valid until the next call, as in libuv
        switch (entry->d_type) {
        case DT_DIR: ent->type = UV_DIRENT_DIR; break;
        case DT_REG: ent->type = UV_DIRENT_FILE; break;
        case DT_LNK: ent->type = UV_DIRENT_LINK; break;
        case DT_FIFO: ent->type = UV_DIRENT_FIFO; break;
        case DT_CHR: ent->type = UV_DIRENT_CHAR; break;
        case DT_BLK: ent->type = UV_DIRENT_BLOCK; break;
        default: ent->type = UV_DIRENT_UNKNOWN;
        }
        return 0;
    }
}
