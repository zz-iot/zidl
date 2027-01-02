// C++'s C-ABI binding (the --cpp-generate-impl EchoImpl) round-trips
// maps.idl's maps through the Zig provider (provider.zig), as test.c does
// from C, with every C ABI block counted.
#include <cstdio>
#include <cstdlib>
#include <map>
#include <string>

#include "maps_impl.hpp"

extern "C" {
void *test_maps_echo(void);
bool test_maps_native_is_clean(void);
}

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

static void count_free(void *, void *p, size_t, size_t) {
    if (!p) return;
    CHECK(live_blocks > 0);
    --live_blocks;
    std::free(p);
}

static const ZidlAllocator counting = {nullptr, count_alloc, count_resize, count_free};

static Mp::Dict dict() { return {{"a", "1"}, {"b", "two"}}; }

static Mp::Holder holder() {
    Mp::Holder h;
    h.d = dict();
    Mp::Person ann;
    ann.name = "ann";
    ann.age = 40;
    h.p = {{5, ann}};
    h.counts = {{0, 0}, {1, 1}, {2, 4}};
    return h;
}

int main() {
    zidl_cdr_set_allocator(&counting);
    {
        Mp::EchoImpl echo(static_cast<Mp_Echo>(test_maps_echo()));

        Mp::Dict io = dict(), o{{"stale", "x"}};
        Mp::Dict r = echo.echo_dict(dict(), io, o);
        CHECK(r == dict() && o == dict());
        Mp::Dict added = dict();
        added["added"] = "yes";
        CHECK(io == added);

        Mp::Holder hio = holder(), ho;
        Mp::Holder hr = echo.echo_holder(holder(), hio, ho);
        CHECK(hr.d == dict() && ho.d == dict());
        CHECK(hr.p.size() == 1 && hr.p.at(5).name == "ann" && hr.p.at(5).age == 40);
        CHECK(hr.counts == holder().counts && ho.counts == holder().counts);
        CHECK(hio.d == added);
        CHECK(hio.p.size() == 2 && hio.p.at(99).name == "new" && hio.p.at(99).age == 1);
        CHECK(hio.counts.size() == 4 && hio.counts.at(7) == 49);

        Mp::Choice c;
        c._d(2);
        c.scores({{"x", 10}});
        Mp::Choice cio = c, co;
        Mp::Choice cr = echo.echo_choice(c, cio, co);
        CHECK(cr._d() == 2 && cr.scores() == c.scores() && co.scores() == c.scores());
        CHECK(cio.scores().size() == 2 && cio.scores().at("added") == 1);
    }
    CHECK(test_maps_native_is_clean());
    CHECK(live_blocks == 0);
    std::puts("c_abi_maps: C++ passed");
    return 0;
}
