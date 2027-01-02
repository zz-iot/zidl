/* Round-trips ifaces.idl's values through the Zig provider's exported C API
 * (provider.zig), in every parameter direction: handles inside struct
 * members, sequences, maps, arrays and union cases come back as the same
 * handles, and NULL comes back NULL. Values are built with the allocator
 * registered through zidl_cdr_set_allocator, which counts every block. */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "ifaces.h"
#include "zidl_cdr.h"

extern Ci_Registry test_ifaces_registry(void);
extern uint32_t test_ifaces_nils_seen(void);
extern bool test_ifaces_native_is_clean(void);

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

static void *alloc_n(size_t n, size_t size) {
    void *out = zidl_cdr_alloc(n * size);
    assert(out != NULL);
    memset(out, 0, n * size);
    return out;
}

static char *dup_str(const char *s) {
    char *out = zidl_cdr_strdup(s);
    assert(out != NULL);
    return out;
}

static Ci_Node lookup(const Ci_Nodes *m, const char *key) {
    for (uint32_t i = 0; i < m->_length; i++)
        if (strcmp(m->_buffer[i].key, key) == 0) return m->_buffer[i].value;
    assert(!"no such key");
    return NULL;
}

static Ci_Nodes make_nodes(Ci_Node a, Ci_Node b) {
    Ci_Nodes m = {3, 3, alloc_n(3, sizeof(zidl_map_string_Ci_Node_map_entry)), true};
    m._buffer[0] = (zidl_map_string_Ci_Node_map_entry){dup_str("a"), a};
    m._buffer[1] = (zidl_map_string_Ci_Node_map_entry){dup_str("b"), b};
    m._buffer[2] = (zidl_map_string_Ci_Node_map_entry){dup_str("none"), NULL};
    return m;
}

static Ci_Desc make_desc(Ci_Node a, Ci_Node b) {
    Ci_Desc d;
    memset(&d, 0, sizeof d);
    d.base = a;
    d.kids = (Ci_Node_seq){2, 2, alloc_n(2, sizeof(Ci_Node)), true};
    d.kids._buffer[0] = b;
    d.kids._buffer[1] = NULL;
    d.named = make_nodes(a, b);
    d.pair[0] = b;
    d.pair[1] = NULL;
    d.tag = 5;
    return d;
}

static void check_desc(const Ci_Desc *d, Ci_Node a, Ci_Node b) {
    assert(d->base == a);
    assert(d->kids._length == 2 && d->kids._buffer[0] == b && d->kids._buffer[1] == NULL);
    assert(d->named._length == 3);
    assert(lookup(&d->named, "a") == a && lookup(&d->named, "b") == b && lookup(&d->named, "none") == NULL);
    assert(d->pair[0] == b && d->pair[1] == NULL);
    assert(d->tag == 5);
}

int main(void) {
    zidl_cdr_set_allocator(&counting);
    Ci_Registry reg = test_ifaces_registry();
    Ci_Node a = Ci_Registry_make(reg, 1);
    Ci_Node b = Ci_Registry_make(reg, 2);
    assert(a != NULL && b != NULL && a != b);
    assert(Ci_Node_id(a) == 1 && Ci_Node_id(b) == 2);
    /* A NULL handle is the provider's nil. */
    assert(Ci_Node_id(NULL) == -1);

    {
        Ci_Desc d = make_desc(a, b), io = make_desc(a, b), o;
        memset(&o, 0, sizeof o);
        Ci_Desc r = Ci_Registry_echo_desc(reg, &d, &io, &o);
        check_desc(&r, a, b);
        check_desc(&o, a, b);
        /* The provider saw base's nil in none of them, the pair's and the
         * map's NULLs as nils. */
        assert(test_ifaces_nils_seen() == 2);
        assert(io.tag == 6);
        assert(io.kids._length == 3 && io.kids._buffer[2] == a);
        assert(io.named._length == 4 && lookup(&io.named, "base") == a);
        assert(io.pair[1] == b);
        /* A handle that came back works. */
        assert(Ci_Node_id(r.kids._buffer[0]) == 2);
        Ci_Desc_free(&d);
        Ci_Desc_free(&io);
        Ci_Desc_free(&o);
        Ci_Desc_free(&r);
    }

    {
        Ci_Nodes n = make_nodes(a, b), io = make_nodes(a, b), o = {0, 0, NULL, false};
        Ci_Nodes r = Ci_Registry_echo_nodes(reg, &n, &io, &o);
        assert(r._length == 3 && lookup(&r, "a") == a && lookup(&r, "b") == b && lookup(&r, "none") == NULL);
        assert(o._length == 3 && lookup(&o, "b") == b);
        assert(io._length == 4 && Ci_Node_id(lookup(&io, "made")) == 42);
        assert(test_ifaces_nils_seen() == 3);
        Ci_Nodes_free(&n);
        Ci_Nodes_free(&io);
        Ci_Nodes_free(&o);
        Ci_Nodes_free(&r);
    }

    {
        Ci_Pick one = {._d = 1, ._u.one = a}, io = one, o;
        memset(&o, 0, sizeof o);
        Ci_Pick r = Ci_Registry_echo_pick(reg, &one, &io, &o);
        assert(r._d == 1 && r._u.one == a && o._d == 1 && o._u.one == a);
        assert(io._d == 1 && Ci_Node_id(io._u.one) == 101);
        Ci_Pick_free(&r);
        Ci_Pick_free(&o);
        Ci_Pick_free(&io);

        Ci_Pick many = {._d = 2}, mio = {._d = 2};
        many._u.many = (Ci_Node_seq){2, 2, alloc_n(2, sizeof(Ci_Node)), true};
        many._u.many._buffer[0] = a;
        many._u.many._buffer[1] = b;
        memset(&o, 0, sizeof o);
        r = Ci_Registry_echo_pick(reg, &many, &mio, &o);
        assert(r._d == 2 && r._u.many._length == 2 && r._u.many._buffer[1] == b);
        assert(o._d == 2 && o._u.many._buffer[0] == a);
        assert(mio._d == 2 && mio._u.many._length == 1 && Ci_Node_id(mio._u.many._buffer[0]) == 7);
        Ci_Pick_free(&many);
        Ci_Pick_free(&mio);
        Ci_Pick_free(&o);
        Ci_Pick_free(&r);

        Ci_Pick none = {._d = 9, ._u.none = 41}, nio = none;
        memset(&o, 0, sizeof o);
        r = Ci_Registry_echo_pick(reg, &none, &nio, &o);
        assert(r._d == 9 && r._u.none == 41 && o._u.none == 41 && nio._u.none == 42);
    }

    assert(live_blocks == 0 && live_bytes == 0);
    assert(test_ifaces_native_is_clean());
    return 0;
}
