// whisk_messages.c — messages between Julia and its host.
//
// A program that keeps running (a notebook kernel, a UI) does not return to the host
// between events: it sits in Julia's event loop, inside one call that never ends. The
// host then cannot call exported Julia functions, and Julia could not call into the
// page anyway. They exchange messages instead, which are byte strings:
//
//   host -> Julia   The host copies a message into the module and queues it
//                   (whisk_message_buffer, whisk_message_deliver). That wakes the
//                   event loop through the libuv handle Julia registered
//                   (whisk_message_listen), and a Julia task takes the message off
//                   the queue (whisk_message_take).
//   Julia -> host   whisk_message_post hands the bytes to the host import `whisk.post`.
//
// Bytes that the page is to load itself (a script, a style sheet, a font, an image) do
// not travel as a message: whisk_object_url gives them to the host and gets the URL
// under which the host publishes them.
//
// The two functions the host calls run while the module is suspended in the event
// loop's wait. They touch the queue and the wake-up flags and nothing else: no Julia
// object, no other part of the runtime.
// The Julia side of this is src/host/WhiskHost.jl; the host's side is js/whisk.mjs.
#include <stdlib.h>
#include <string.h>
#include "uv.h"
#include "whisk_host.h"

typedef struct message {
    struct message *next;
    size_t length;
    char data[];
} message_t;

static message_t *first, *last;
static uv_async_t *listener;

#define MESSAGE_OF(data_pointer) ((message_t*)((char*)(data_pointer) - offsetof(message_t, data)))

// --- called by the host -----------------------------------------------------------------
// Memory for a message of `length` bytes; the host fills it and delivers it.
__attribute__((export_name("whisk_message_buffer")))
void *whisk_message_buffer(size_t length)
{
    message_t *message = (message_t*)malloc(sizeof(message_t) + length);
    if (message == NULL)
        return NULL;
    message->next = NULL;
    message->length = length;
    return message->data;
}

__attribute__((export_name("whisk_message_deliver")))
void whisk_message_deliver(void *data)
{
    message_t *message = MESSAGE_OF(data);
    if (last != NULL)
        last->next = message;
    else
        first = message;
    last = message;
    if (listener != NULL)
        uv_async_send(listener);
}

// --- called by Julia ----------------------------------------------------------------------
// The handle to signal when a message arrives (NULL: none). Messages that arrived
// before are signalled right away.
void whisk_message_listen(uv_async_t *handle)
{
    listener = handle;
    if (handle != NULL && first != NULL)
        uv_async_send(handle);
}

// The oldest message, or NULL if there is none. It belongs to the caller, who gives
// it back with whisk_message_free.
void *whisk_message_take(size_t *length)
{
    message_t *message = first;
    if (message == NULL)
        return NULL;
    first = message->next;
    if (first == NULL)
        last = NULL;
    *length = message->length;
    return message->data;
}

void whisk_message_free(void *data) { free(MESSAGE_OF(data)); }

WHISK_IMPORT("post") void whisk_host_post(const void *data, size_t length);
void whisk_message_post(const void *data, size_t length) { whisk_host_post(data, length); }

// The host publishes `length` bytes of the media type `type` and writes their URL to
// `url`. Returns the length of the URL; one longer than `capacity` is not written.
WHISK_IMPORT("url") size_t whisk_host_url(const void *data, size_t length, const char *type, size_t type_length,
                                          char *url, size_t capacity);
size_t whisk_object_url(const void *data, size_t length, const char *type, size_t type_length,
                        char *url, size_t capacity)
{
    return whisk_host_url(data, length, type, type_length, url, capacity);
}
