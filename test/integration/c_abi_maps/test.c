/* Round-trips maps.idl's maps through the Zig provider's exported C API
 * (provider.zig), in every parameter direction. Values are built with the
 * allocator registered through zidl_cdr_set_allocator, which counts every
 * block: a conversion that leaks, or frees what it didn't allocate, fails
 * the final check. */
#include <assert.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#include "maps.h"
#include "zidl_cdr.h"

extern Mp_Echo test_maps_echo(void);
extern bool test_maps_native_is_clean(void);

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

static char *dup_str(const char *s) {
    char *out = zidl_cdr_strdup(s);
    assert(out != NULL);
    return out;
}

static void *alloc_n(size_t n, size_t size) {
    void *out = zidl_cdr_alloc(n * size);
    assert(out != NULL);
    memset(out, 0, n * size);
    return out;
}

/* ── Builders ─────────────────────────────────────────────────────────────── */

static Mp_Dict make_dict(void) {
    Mp_Dict d = {2, 2, alloc_n(2, sizeof(zidl_map_string_string_map_entry)), true};
    d._buffer[0] = (zidl_map_string_string_map_entry){dup_str("a"), dup_str("1")};
    d._buffer[1] = (zidl_map_string_string_map_entry){dup_str("b"), dup_str("two")};
    return d;
}

static Mp_People make_people(void) {
    Mp_People p = {1, 1, alloc_n(1, sizeof(zidl_map_int32_t_Mp_Person_map_entry)), true};
    p._buffer[0].key = 5;
    p._buffer[0].value.name = dup_str("ann");
    p._buffer[0].value.age = 40;
    return p;
}

static zidl_map_int32_t_int32_t_map make_counts(void) {
    zidl_map_int32_t_int32_t_map c = {3, 3, alloc_n(3, sizeof(zidl_map_int32_t_int32_t_map_entry)), true};
    for (int32_t i = 0; i < 3; ++i) c._buffer[i] = (zidl_map_int32_t_int32_t_map_entry){i, i * i};
    return c;
}

static Mp_Holder make_holder(void) {
    Mp_Holder h = {make_dict(), make_people(), make_counts()};
    return h;
}

/* ── Lookups ──────────────────────────────────────────────────────────────── */

static const char *dict_get(const Mp_Dict *d, const char *key) {
    for (uint32_t i = 0; i < d->_length; ++i)
        if (strcmp(d->_buffer[i].key, key) == 0) return d->_buffer[i].value;
    return NULL;
}

static const Mp_Person *people_get(const Mp_People *p, int32_t key) {
    for (uint32_t i = 0; i < p->_length; ++i)
        if (p->_buffer[i].key == key) return &p->_buffer[i].value;
    return NULL;
}

static const int32_t *counts_get(const zidl_map_int32_t_int32_t_map *c, int32_t key) {
    for (uint32_t i = 0; i < c->_length; ++i)
        if (c->_buffer[i].key == key) return &c->_buffer[i].value;
    return NULL;
}

static void expect_dict(const Mp_Dict *d, bool added) {
    assert(d->_length == (added ? 3u : 2u));
    assert(strcmp(dict_get(d, "a"), "1") == 0);
    assert(strcmp(dict_get(d, "b"), "two") == 0);
    if (added) assert(strcmp(dict_get(d, "added"), "yes") == 0);
}

static void expect_holder(const Mp_Holder *h, bool added) {
    expect_dict(&h->d, added);
    assert(h->p._length == (added ? 2u : 1u));
    const Mp_Person *ann = people_get(&h->p, 5);
    assert(ann != NULL && strcmp(ann->name, "ann") == 0 && ann->age == 40);
    if (added) {
        const Mp_Person *n = people_get(&h->p, 99);
        assert(n != NULL && strcmp(n->name, "new") == 0 && n->age == 1);
    }
    assert(h->counts._length == (added ? 4u : 3u));
    for (int32_t i = 0; i < 3; ++i) assert(*counts_get(&h->counts, i) == i * i);
    if (added) assert(*counts_get(&h->counts, 7) == 49);
}

/* ── Checks ───────────────────────────────────────────────────────────────── */

static void check_dict(Mp_Echo echo) {
    Mp_Dict in = make_dict(), io = make_dict(), out;
    /* An out value's storage holds nothing yet. */
    memset(&out, 0xAB, sizeof out);
    Mp_Dict r = Mp_Echo_echo_dict(echo, &in, &io, &out);
    expect_dict(&r, false);
    expect_dict(&out, false);
    expect_dict(&io, true);
    expect_dict(&in, false);
    Mp_Dict_free(&r);
    Mp_Dict_free(&out);
    Mp_Dict_free(&io);
    Mp_Dict_free(&in);

    /* An empty map, and a NULL `in` one, which reads as empty. */
    Mp_Dict empty = {0, 0, NULL, false}, io_empty = {0, 0, NULL, false};
    r = Mp_Echo_echo_dict(echo, NULL, &io_empty, &out);
    assert(r._length == 0 && out._length == 0);
    assert(io_empty._length == 1 && strcmp(dict_get(&io_empty, "added"), "yes") == 0);
    Mp_Dict_free(&r);
    Mp_Dict_free(&out);
    Mp_Dict_free(&io_empty);
    (void)empty;

    /* A key C repeats keeps its first value; the rest are freed. */
    Mp_Dict dup = {3, 3, alloc_n(3, sizeof(zidl_map_string_string_map_entry)), true};
    dup._buffer[0] = (zidl_map_string_string_map_entry){dup_str("a"), dup_str("1")};
    dup._buffer[1] = (zidl_map_string_string_map_entry){dup_str("a"), dup_str("again")};
    dup._buffer[2] = (zidl_map_string_string_map_entry){dup_str("b"), dup_str("two")};
    io_empty = (Mp_Dict){0, 0, NULL, false};
    r = Mp_Echo_echo_dict(echo, &dup, &io_empty, &out);
    expect_dict(&r, false);
    expect_dict(&out, false);
    Mp_Dict_free(&r);
    Mp_Dict_free(&out);
    Mp_Dict_free(&io_empty);
    Mp_Dict_free(&dup);
}

static void check_holder(Mp_Echo echo) {
    Mp_Holder in = make_holder(), io = make_holder(), out;
    memset(&out, 0xAB, sizeof out);
    Mp_Holder r = Mp_Echo_echo_holder(echo, &in, &io, &out);
    expect_holder(&r, false);
    expect_holder(&out, false);
    expect_holder(&io, true);
    Mp_Holder_free(&r);
    Mp_Holder_free(&out);
    Mp_Holder_free(&io);
    Mp_Holder_free(&in);
}

static Mp_Choice make_choice(int32_t d) {
    Mp_Choice c;
    memset(&c, 0, sizeof c);
    c._d = d;
    if (d == 1) {
        c._u.d = make_dict();
    } else if (d == 2) {
        c._u.scores = (zidl_map_string_int32_t_map){1, 1, alloc_n(1, sizeof(zidl_map_string_int32_t_map_entry)), true};
        c._u.scores._buffer[0] = (zidl_map_string_int32_t_map_entry){dup_str("x"), 10};
    } else {
        c._u.n = 3;
    }
    return c;
}

static void expect_choice(const Mp_Choice *c, int32_t d, bool added) {
    assert(c->_d == d);
    if (d == 1) {
        expect_dict(&c->_u.d, added);
    } else if (d == 2) {
        assert(c->_u.scores._length == (added ? 2u : 1u));
        bool x = false, a = false;
        for (uint32_t i = 0; i < c->_u.scores._length; ++i) {
            const zidl_map_string_int32_t_map_entry *e = &c->_u.scores._buffer[i];
            if (strcmp(e->key, "x") == 0) x = e->value == 10;
            if (strcmp(e->key, "added") == 0) a = e->value == 1;
        }
        assert(x && a == added);
    } else {
        assert(c->_u.n == (added ? 4 : 3));
    }
}

static void check_choice(Mp_Echo echo, int32_t d) {
    Mp_Choice in = make_choice(d), io = make_choice(d), out;
    memset(&out, 0xAB, sizeof out);
    Mp_Choice r = Mp_Echo_echo_choice(echo, &in, &io, &out);
    expect_choice(&r, d, false);
    expect_choice(&out, d, false);
    expect_choice(&io, d, true);
    Mp_Choice_free(&r);
    Mp_Choice_free(&out);
    Mp_Choice_free(&io);
    Mp_Choice_free(&in);
}

int main(void) {
    zidl_cdr_set_allocator(&counting);
    Mp_Echo echo = test_maps_echo();
    assert(echo != NULL);
    check_dict(echo);
    check_holder(echo);
    for (int32_t d = 1; d <= 3; ++d) check_choice(echo, d);
    assert(test_maps_native_is_clean());
    assert(live_blocks == 0 && live_bytes == 0);
    return 0;
}
