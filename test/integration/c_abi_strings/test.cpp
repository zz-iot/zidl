// C++'s C-ABI binding (the --cpp-generate-impl TextsImpl) passes strings
// through the Zig provider (provider.zig), as test.c does from C, with every
// C ABI block counted.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#include "strings_impl.hpp"

extern "C" void *test_strings_texts(void);

// Always evaluated, unlike assert: several checks make the calls under test.
#define CHECK(x)                                                                       \
    do {                                                                               \
        if (!(x)) {                                                                    \
            std::fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #x); \
            std::abort();                                                              \
        }                                                                              \
    } while (0)

static size_t live_blocks;

static void *count_alloc(void *, size_t len, size_t) {
    void *p = std::malloc(len ? len : 1);
    if (p) ++live_blocks;
    return p;
}

static bool count_resize(void *, void *, size_t, size_t, size_t) { return false; }

// Freed blocks are zeroed and kept until the end, so a read after free sees
// an empty string every time and a second free of a block is caught.
static void *freed[256];
static size_t freed_len;

static void count_free(void *, void *p, size_t len, size_t) {
    if (!p) return;
    for (size_t i = 0; i < freed_len; ++i) CHECK(freed[i] != p);
    CHECK(live_blocks > 0);
    CHECK(freed_len < sizeof freed / sizeof freed[0]);
    --live_blocks;
    std::memset(p, 0, len);
    freed[freed_len++] = p;
}

static const ZidlAllocator counting = {nullptr, count_alloc, count_resize, count_free};

int main() {
    zidl_cdr_set_allocator(&counting);
    {
        Str::TextsImpl t(static_cast<Str_Texts>(test_strings_texts()));
        t.rename("cpp");
        CHECK(t.get_name() == "cpp");
        t.label("l2");
        CHECK(t.label() == "l2");
        CHECK(t.short_name() == L"sh");

        std::string s = "junk", n = "junk";
        std::wstring w = L"junk";
        t.fill(s, w, n);
        CHECK(s == "filled" && w == L"wide" && n.empty());

        std::string e = "ab", nm = "name";
        std::wstring ew = L"xy", sh = L"s";
        t.edit(e, ew, nm, sh);
        CHECK(e == "ab!" && ew == L"W" && nm.empty() && sh == L"s");

        e = "keep";
        ew.clear();
        nm.clear();
        sh.clear();
        t.edit(e, ew, nm, sh);
        CHECK(e == "keep" && ew == L"W" && nm.empty() && sh.empty());
    }
    CHECK(live_blocks == 0);
    for (size_t i = 0; i < freed_len; ++i) std::free(freed[i]);
    std::puts("c_abi_strings: C++ passed");
    return 0;
}
