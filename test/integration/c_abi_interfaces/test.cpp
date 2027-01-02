// C++'s C-ABI binding (the --cpp-generate-impl RegistryImpl) round-trips
// ifaces.idl's values through the Zig provider (provider.zig), as test.c
// does from C: an entity inside a value comes back as the same object (the
// Impl's identity cache), and nullptr as nullptr. Every C ABI block is counted.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>

#include "ifaces_impl.hpp"
#include "zidl_cdr.h"

extern "C" {
void *test_ifaces_registry(void);
uint32_t test_ifaces_nils_seen(void);
bool test_ifaces_native_is_clean(void);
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

using NodePtr = std::shared_ptr<Ci::Node>;

static Ci::Desc desc(const NodePtr &a, const NodePtr &b) {
    Ci::Desc d;
    d.base = a;
    d.kids = {b, nullptr};
    d.named = {{"a", a}, {"b", b}, {"none", nullptr}};
    d.pair[0] = b;
    d.pair[1] = nullptr;
    d.tag = 5;
    return d;
}

static bool same(const Ci::Desc &d, const NodePtr &a, const NodePtr &b) {
    return d.base == a && d.kids.size() == 2 && d.kids[0] == b && d.kids[1] == nullptr &&
           d.named.size() == 3 && d.named.at("a") == a && d.named.at("b") == b && d.named.at("none") == nullptr &&
           d.pair[0] == b && d.pair[1] == nullptr && d.tag == 5;
}

int main() {
    zidl_cdr_set_allocator(&counting);
    {
        Ci::RegistryImpl reg(static_cast<Ci_Registry>(test_ifaces_registry()));
        NodePtr a = reg.make(1), b = reg.make(2);
        CHECK(a && b && a != b && a->id() == 1 && b->id() == 2);

        Ci::Desc io = desc(a, b), o;
        Ci::Desc r = reg.echo_desc(desc(a, b), io, o);
        CHECK(same(r, a, b) && same(o, a, b));
        CHECK(test_ifaces_nils_seen() == 2);
        CHECK(io.tag == 6 && io.kids.size() == 3 && io.kids[2] == a);
        CHECK(io.named.size() == 4 && io.named.at("base") == a && io.pair[1] == b);

        Ci::Nodes nodes = {{"a", a}, {"b", b}, {"none", nullptr}};
        Ci::Nodes nio = nodes, no;
        Ci::Nodes nr = reg.echo_nodes(nodes, nio, no);
        CHECK(nr == nodes && no == nodes);
        CHECK(nio.size() == 4 && nio.at("made")->id() == 42);

        // A setter writes the active case: select it first.
        Ci::Pick one;
        one._d(1);
        one.one(a);
        Ci::Pick pio = one, po;
        Ci::Pick pr = reg.echo_pick(one, pio, po);
        CHECK(pr._d() == 1 && pr.one() == a && po.one() == a);
        CHECK(pio._d() == 1 && pio.one()->id() == 101);

        Ci::Pick many;
        many._d(2);
        many.many({a, b});
        Ci::Pick mio;
        mio._d(2);
        pr = reg.echo_pick(many, mio, po);
        CHECK(pr._d() == 2 && pr.many().size() == 2 && pr.many()[1] == b && po.many()[0] == a);
        CHECK(mio.many().size() == 1 && mio.many()[0]->id() == 7);
    }
    CHECK(test_ifaces_native_is_clean());
    CHECK(live_blocks == 0);
    std::puts("c_abi_interfaces: C++ passed");
    return 0;
}
