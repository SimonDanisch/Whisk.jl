// whisk_uv_fs_event.c — libuv's file change notifications for wasm (natively inotify,
// src/unix/linux.c).
//
// Nothing tells a wasm module that a file changed, so the loop looks for itself: while
// a watcher is started, it compares what the watched path looks like with what it saw
// before, at most every FS_EVENT_INTERVAL milliseconds. A watched file reports its own
// changes, a watched directory those of its entries, by name.
//
// The events are libuv's: UV_RENAME when something appeared, disappeared or was
// replaced, UV_CHANGE when its content or its times changed. A change is recognized by
// the times of the file, so the file system has to give every change a time of its
// own (js/whisk.mjs does).
// Declarations: jlgen/uv.h.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include "uv.h"
#include "whisk_uv.h"

#define FS_EVENT_INTERVAL 50    // milliseconds

// What a file looked like; all zero if there was none.
typedef struct {
    uint64_t inode, mode, size;
    struct timespec modified, changed;
} status_t;

typedef struct { char *name; status_t status; } entry_t;

// A watched path as the loop saw it: the path itself and, if it is a directory, its
// entries ordered by name.
typedef struct {
    status_t status;
    size_t count;
    entry_t *entries;
} view_t;

// Of a directory only its identity counts: its times change with its entries, which a
// watcher of the directory reports one by one and a watcher of its parent not at all.
static status_t status_from(int rc, const struct stat *st)
{
    status_t status;
    memset(&status, 0, sizeof(status));
    if (rc != 0)
        return status;
    status.inode = st->st_ino;
    status.mode = st->st_mode;
    if (!S_ISDIR(st->st_mode)) {
        status.size = (uint64_t)st->st_size;
        status.modified = st->st_mtim;
        status.changed = st->st_ctim;
    }
    return status;
}

static int same_time(const struct timespec *a, const struct timespec *b)
{
    return a->tv_sec == b->tv_sec && a->tv_nsec == b->tv_nsec;
}

// The event that turns `before` into `after`; 0 if they are the same.
static int event_between(const status_t *before, const status_t *after)
{
    if (before->inode != after->inode || (before->mode & S_IFMT) != (after->mode & S_IFMT))
        return UV_RENAME;
    if (before->mode != after->mode || before->size != after->size ||
        !same_time(&before->modified, &after->modified) || !same_time(&before->changed, &after->changed))
        return UV_CHANGE;
    return 0;
}

static void free_view(view_t *view)
{
    if (view == NULL)
        return;
    for (size_t i = 0; i < view->count; i++)
        free(view->entries[i].name);
    free(view->entries);
    free(view);
}

static int by_name(const void *a, const void *b)
{
    return strcmp(((const entry_t*)a)->name, ((const entry_t*)b)->name);
}

// What `path` looks like now; NULL if there is no memory to remember it.
static view_t *look_at(const char *path)
{
    view_t *view = (view_t*)calloc(1, sizeof(view_t));
    if (view == NULL)
        return NULL;
    struct stat st;
    int rc = stat(path, &st);
    view->status = status_from(rc, &st);
    DIR *directory = rc == 0 && S_ISDIR(st.st_mode) ? opendir(path) : NULL;
    if (directory == NULL)
        return view;
    size_t capacity = 0;
    struct dirent *entry;
    while ((entry = readdir(directory)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0)
            continue;
        if (view->count == capacity) {
            capacity = capacity == 0 ? 16 : 2 * capacity;
            entry_t *grown = (entry_t*)realloc(view->entries, capacity * sizeof(entry_t));
            if (grown == NULL)
                break;
            view->entries = grown;
        }
        char *name = strdup(entry->d_name);
        if (name == NULL)
            break;
        rc = fstatat(dirfd(directory), name, &st, 0);
        view->entries[view->count++] = (entry_t){ name, status_from(rc, &st) };
    }
    int complete = entry == NULL;
    closedir(directory);
    if (!complete) {
        free_view(view);
        return NULL;
    }
    qsort(view->entries, view->count, sizeof(entry_t), by_name);
    return view;
}

// A callback may stop its watcher, after which the watcher reports nothing more.
static void report(uv_fs_event_t *handle, const char *name, int events)
{
    if (events != 0 && uv_is_active((uv_handle_t*)handle))
        handle->cb(handle, name, events, 0);
}

static const char *last_component(const char *path)
{
    const char *slash = strrchr(path, '/');
    return slash != NULL ? slash + 1 : path;
}

static void report_changes(uv_fs_event_t *handle, const char *path, const view_t *before, const view_t *after)
{
    report(handle, last_component(path), event_between(&before->status, &after->status));
    size_t i = 0, j = 0;
    while (i < before->count || j < after->count) {
        int order = i == before->count ? 1 : j == after->count ? -1 :
                    strcmp(before->entries[i].name, after->entries[j].name);
        if (order < 0) {
            report(handle, before->entries[i++].name, UV_RENAME);       // removed
        } else if (order > 0) {
            report(handle, after->entries[j++].name, UV_RENAME);        // new
        } else {
            report(handle, after->entries[j].name, event_between(&before->entries[i].status, &after->entries[j].status));
            i++;
            j++;
        }
    }
}

static void look(uv_fs_event_t *handle)
{
    // The callbacks may stop the watcher (which frees its path and its view) and start
    // it again, so what is compared here belongs to this function meanwhile.
    char *path = strdup(handle->path);
    view_t *after = path != NULL ? look_at(path) : NULL;
    if (after == NULL) {
        free(path);
        handle->cb(handle, NULL, 0, UV_ENOMEM);
        return;
    }
    view_t *before = (view_t*)handle->seen;
    handle->seen = NULL;
    report_changes(handle, path, before, after);
    free_view(before);
    free(path);
    if (uv_is_active((uv_handle_t*)handle) && handle->seen == NULL)
        handle->seen = after;
    else
        free_view(after);
}

int uv_fs_event_init(uv_loop_t *loop, uv_fs_event_t *handle)
{
    whisk_uv_handle_init(loop, (uv_handle_t*)handle, UV_FS_EVENT);
    handle->cb = NULL;
    handle->path = NULL;
    handle->seen = NULL;
    handle->next_event = NULL;
    return 0;
}

int uv_fs_event_start(uv_fs_event_t *handle, uv_fs_event_cb cb, const char *path, unsigned int flags)
{
    (void)flags;                         // they select what Linux does not offer either
    if (uv_is_active((uv_handle_t*)handle) || cb == NULL)
        return UV_EINVAL;
    struct stat st;
    if (stat(path, &st) != 0)
        return uv_translate_sys_error(errno);
    char *copy = strdup(path);
    view_t *seen = copy != NULL ? look_at(path) : NULL;
    if (seen == NULL) {
        free(copy);
        return UV_ENOMEM;
    }
    uv_loop_t *loop = handle->loop;
    handle->cb = cb;
    handle->path = copy;
    handle->seen = seen;
    if (loop->fs_events == NULL)
        loop->fs_events_due = loop->time + FS_EVENT_INTERVAL;
    handle->next_event = loop->fs_events;
    loop->fs_events = handle;
    whisk_uv_handle_start((uv_handle_t*)handle);
    return 0;
}

int uv_fs_event_stop(uv_fs_event_t *handle)
{
    if (!uv_is_active((uv_handle_t*)handle))
        return 0;
    uv_fs_event_t **link = &handle->loop->fs_events;
    while (*link != handle)
        link = &(*link)->next_event;
    *link = handle->next_event;
    handle->next_event = NULL;
    free(handle->path);
    free_view((view_t*)handle->seen);
    handle->path = NULL;
    handle->seen = NULL;
    whisk_uv_handle_stop((uv_handle_t*)handle);
    return 0;
}

int uv_fs_event_getpath(uv_fs_event_t *handle, char *buffer, size_t *size)
{
    if (!uv_is_active((uv_handle_t*)handle)) {
        *size = 0;
        return UV_EINVAL;
    }
    size_t length = strlen(handle->path);
    if (length >= *size) {
        *size = length + 1;
        return UV_ENOBUFS;
    }
    memcpy(buffer, handle->path, length + 1);
    *size = length;
    return 0;
}

void whisk_uv_fs_events_run(uv_loop_t *loop)
{
    if (loop->fs_events == NULL || loop->time < loop->fs_events_due)
        return;
    loop->fs_events_due = loop->time + FS_EVENT_INTERVAL;
    // A callback may stop any watcher, so the list is copied first. A stopped watcher
    // stays allocated until its close callback, which the loop calls later in its turn.
    size_t count = 0;
    for (uv_fs_event_t *handle = loop->fs_events; handle != NULL; handle = handle->next_event)
        count++;
    uv_fs_event_t **watchers = (uv_fs_event_t**)malloc(count * sizeof(uv_fs_event_t*));
    if (watchers == NULL)
        return;
    count = 0;
    for (uv_fs_event_t *handle = loop->fs_events; handle != NULL; handle = handle->next_event)
        watchers[count++] = handle;
    for (size_t i = 0; i < count; i++)
        if (uv_is_active((uv_handle_t*)watchers[i]))
            look(watchers[i]);
    free(watchers);
}

double whisk_uv_fs_events_timeout(const uv_loop_t *loop)
{
    if (loop->fs_events == NULL)
        return -1;
    return loop->fs_events_due > loop->time ? (double)(loop->fs_events_due - loop->time) : 0;
}
