/* Passes strings through the Zig provider's exported C API (provider.zig):
 * bounded string typedefs as parameters, results and attributes, and out and
 * inout strings the provider, or a Zig listener, allocates. Every block goes through a counting
 * allocator, so a string either side leaks, or frees twice, fails. */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "notes.h"
#include "strings.h"
#include "zidl_cdr.h"

extern Str_Texts test_strings_texts(void);
extern Note_Notes test_strings_notes(void);
extern uint32_t test_strings_notes_calls(void);
extern bool test_strings_zig_methods(void);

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

// Freed blocks are zeroed and kept until the end, so a read after free sees
// an empty string every time and a second free of a block is caught.
static void *freed[256];
static size_t freed_len;

static void count_free(void *ctx, void *p, size_t len, size_t alignment) {
    (void)ctx, (void)alignment;
    if (!p) return;
    for (size_t i = 0; i < freed_len; ++i) assert(freed[i] != p);
    assert(live_blocks > 0 && live_bytes >= len);
    assert(freed_len < sizeof freed / sizeof freed[0]);
    --live_blocks, live_bytes -= len;
    memset(p, 0, len);
    freed[freed_len++] = p;
}

static const ZidlAllocator counting = {NULL, count_alloc, count_resize, count_free};

static char *dup_str(const char *s) {
    char *out = zidl_cdr_strdup(s);
    assert(out != NULL);
    return out;
}

/* ASCII `s` as a wide string the C ABI owns. */
static uint16_t *dup_wstr(const char *s) {
    size_t n = strlen(s);
    uint16_t *out = zidl_cdr_alloc((n + 1) * sizeof(uint16_t));
    assert(out != NULL);
    for (size_t i = 0; i <= n; ++i) out[i] = (uint16_t)(unsigned char)s[i];
    return out;
}

static bool eq_wstr(const uint16_t *w, const char *s) {
    if (w == NULL) return false;
    size_t i = 0;
    for (; s[i]; ++i)
        if (w[i] != (uint16_t)(unsigned char)s[i]) return false;
    return w[i] == 0;
}

/* Results are borrowed from the provider. */
static void check_bounded(Str_Texts t) {
    Str_Texts_rename(t, "abc");
    assert(strcmp(Str_Texts_get_name(t), "abc") == 0);
    Str_Texts_set_label(t, "lbl");
    assert(strcmp(Str_Texts_get_label(t), "lbl") == 0);
    assert(eq_wstr(Str_Texts_short_name(t), "sh"));
    assert(strcmp(Str_Texts_get_code(t), "c0de") == 0);
}

/* Aliases of strings: as the strings they name. */
static void check_aliases(Str_Texts t) {
    char *b = (char *)(uintptr_t)1;
    uint16_t *c = dup_wstr("w");
    assert(strcmp(Str_Texts_retitle(t, "a", &b, &c), "titled") == 0);
    assert(strcmp(b, "a") == 0);
    assert(eq_wstr(c, "w+"));
    zidl_cdr_free_str(b);
    zidl_cdr_free_wstr(c);
    assert(test_strings_zig_methods());
}

/* An out slot's old value is never read: C's storage may be uninitialized. */
static void check_out(Str_Texts t) {
    char *s = (char *)(uintptr_t)1, *n = (char *)(uintptr_t)1;
    uint16_t *w = (uint16_t *)(uintptr_t)1;
    Str_Texts_fill(t, &s, &w, &n);
    assert(strcmp(s, "filled") == 0);
    assert(eq_wstr(w, "wide"));
    /* Left empty by the callee: still a string C can free. */
    assert(n != NULL && n[0] == 0);
    zidl_cdr_free_str(s);
    zidl_cdr_free_wstr(w);
    zidl_cdr_free_str(n);
}

static void check_inout(Str_Texts t) {
    /* Replaced (the callee frees the old one), or kept as passed. */
    char *s = dup_str("ab"), *n = dup_str("name");
    uint16_t *w = dup_wstr("xy"), *sh = dup_wstr("s");
    uint16_t *const sh_in = sh;
    Str_Texts_edit(t, &s, &w, &n, &sh);
    assert(strcmp(s, "ab!") == 0);
    assert(eq_wstr(w, "W"));
    assert(n != NULL && n[0] == 0);
    assert(sh == sh_in && eq_wstr(sh, "s"));
    zidl_cdr_free_str(s);
    zidl_cdr_free_wstr(w);
    zidl_cdr_free_str(n);
    zidl_cdr_free_wstr(sh);

    /* NULL comes in as empty; an empty string C allocated is C's to free,
     * which the export does when the callee replaces it. */
    s = dup_str("keep");
    char *const s_in = s;
    n = dup_str("");
    w = NULL;
    sh = NULL;
    Str_Texts_edit(t, &s, &w, &n, &sh);
    assert(s == s_in && strcmp(s, "keep") == 0);
    assert(eq_wstr(w, "W"));
    assert(n != NULL && n[0] == 0);
    assert(sh != NULL && sh[0] == 0);
    zidl_cdr_free_str(s);
    zidl_cdr_free_wstr(w);
    zidl_cdr_free_str(n);
    zidl_cdr_free_wstr(sh);
}

/* A Zig handler behind C's callback struct fills the same slots. */
static void check_listener(void) {
    Note_Notes n = test_strings_notes();
    char *t = (char *)(uintptr_t)1;
    uint16_t *w = dup_wstr("old");
    n.on_fill(&t, &w, "hi", n.listener_data);
    assert(strcmp(t, "hi") == 0);
    assert(eq_wstr(w, "N"));
    zidl_cdr_free_str(t);
    zidl_cdr_free_wstr(w);

    t = (char *)(uintptr_t)1;
    w = dup_wstr("keep");
    uint16_t *const w_in = w;
    n.on_fill(&t, &w, "", n.listener_data);
    assert(t != NULL && t[0] == 0);
    assert(w == w_in);
    zidl_cdr_free_str(t);
    zidl_cdr_free_wstr(w);

    n.on_tag("tag", "cd", "text", n.listener_data);

    char *x = (char *)(uintptr_t)1, *y = dup_str("kept");
    char *const y_in = y;
    n.on_names(&x, 1, &y, 2, 3, 4, 5, 6, n.listener_data);
    assert(strcmp(x, "x") == 0);
    assert(y == y_in);
    zidl_cdr_free_str(x);
    zidl_cdr_free_str(y);
    assert(test_strings_notes_calls() == 4);
}

int main(void) {
    zidl_cdr_set_allocator(&counting);
    Str_Texts t = test_strings_texts();
    assert(t != NULL);
    check_bounded(t);
    check_out(t);
    check_inout(t);
    check_aliases(t);
    check_listener();
    assert(live_blocks == 0 && live_bytes == 0);
    for (size_t i = 0; i < freed_len; ++i) free(freed[i]);
    return 0;
}
