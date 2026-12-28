// The C++ types of fixture.idl without their codec (--no-typesupport): a
// union's special members are defined in its header, so a program that
// copies and moves unions links with no generated source at all.
#ifdef SPLIT
#include "fixture_all.hpp"
#else
#include "fixture.hpp"
#endif
#include <cstdio>
#include <cstdlib>
#include <utility>

#define CHECK(c)                                                                     \
    do {                                                                             \
        if (!(c)) {                                                                  \
            std::fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #c); \
            std::abort();                                                            \
        }                                                                            \
    } while (0)

int main() {
    ::X::Leaf leaf;
    leaf.v = 7;
    leaf.label = "leaf";

    // Recursion through a union: Node holds a Wrap, which points at a Node.
    ::X::Node inner;
    inner._d(1);
    inner.as_leaf(leaf);
    ::X::Wrap wrap;
    wrap.child = ::zidl::external<::X::Node>(inner);
    ::X::Node outer;
    outer._d(2);
    outer.as_wrap(wrap);

    ::X::Node copy = outer;
    CHECK(copy._d() == 2);
    CHECK(copy.as_wrap().child->_d() == 1);
    CHECK(copy.as_wrap().child->as_leaf().label == "leaf");
    // A deep copy: changing the original leaves it alone.
    outer._d(1);
    outer.as_leaf(leaf);
    CHECK(copy._d() == 2);
    copy = outer;
    CHECK(copy._d() == 1 && copy.as_leaf().v == 7);
    ::X::Node moved = std::move(outer);
    CHECK(moved._d() == 1 && moved.as_leaf().label == "leaf");
    moved = std::move(copy);
    CHECK(moved._d() == 1);

    // An external case is copied deeply too.
    ::X::CaseExt c;
    c._d(1);
    c.big(::zidl::external<::X::Leaf>(leaf));
    ::X::CaseExt d = c;
    CHECK(d._d() == 1 && d.big()->label == "leaf");
    CHECK(d.big().get() != c.big().get());

    std::printf("header-only C++: all checks passed\n");
    return 0;
}
