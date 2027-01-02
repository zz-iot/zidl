/* Passes anon.idl's anonymous maps through its Zig provider
 * (anon_provider.zig) in every direction, with every block the C ABI
 * allocates counted: the export must free the native maps it builds. */
#include <assert.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#include "anon.h"
#include "zidl_cdr.h"

extern An_Bag test_anon_bag(void);
extern bool test_anon_native_is_clean(void);

static size_t live_blocks, live_bytes;

static void *count_alloc(void *ctx, size_t len, size_t alignment) {
    (void)ctx, (void)alignment;
    void *p = malloc(len ? len : 1);
    if (p) ++live_blocks, live_bytes += len;
    return p;
}

static bool count_resize(void *ctx, void *p, size_t old_len, size_t new_len, size_t alignment) {
    (void)ctx, (void)p, (void)old_len, (void)new_len, (void)alignment;
    return false;
}

static void count_free(void *ctx, void *p, size_t len, size_t alignment) {
    (void)ctx, (void)alignment;
    if (!p) return;
    assert(live_blocks > 0 && live_bytes >= len);
    --live_blocks, live_bytes -= len;
    free(p);
}

static const ZidlAllocator counting = {NULL, count_alloc, count_resize, count_free};

typedef zidl_map_string_int32_t_map Map;

static Map make_map(void) {
    Map m = {2, 2, zidl_cdr_alloc(2 * sizeof(zidl_map_string_int32_t_map_entry)), true};
    assert(m._buffer != NULL);
    m._buffer[0] = (zidl_map_string_int32_t_map_entry){zidl_cdr_strdup("a"), 1};
    m._buffer[1] = (zidl_map_string_int32_t_map_entry){zidl_cdr_strdup("b"), 2};
    return m;
}

/* An anonymous map has no generated `_free`: its keys, then its buffer. */
static void free_map(Map *m) {
    for (uint32_t i = 0; i < m->_length; ++i) zidl_cdr_free_str(m->_buffer[i].key);
    if (m->_release) zidl_cdr_free(m->_buffer, (size_t)m->_maximum * sizeof(*m->_buffer));
    *m = (Map){0};
}

static int32_t lookup(const Map *m, const char *key) {
    for (uint32_t i = 0; i < m->_length; ++i)
        if (strcmp(m->_buffer[i].key, key) == 0) return m->_buffer[i].value;
    return -1;
}

int main(void) {
    zidl_cdr_set_allocator(&counting);
    An_Bag bag = test_anon_bag();
    assert(bag != NULL);
    {
        Map in = make_map(), io = make_map(), out = {0};
        Map r = An_Bag_swap(bag, &in, &io, &out);
        assert(r._length == 2 && lookup(&r, "a") == 1 && lookup(&r, "b") == 2);
        assert(out._length == 2 && lookup(&out, "b") == 2);
        assert(io._length == 3 && lookup(&io, "added") == 1);
        free_map(&r);
        free_map(&out);
        free_map(&io);
        free_map(&in);
    }
    assert(test_anon_native_is_clean());
    assert(live_blocks == 0 && live_bytes == 0);
    return 0;
}
