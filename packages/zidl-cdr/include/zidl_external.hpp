/*
 * zidl_external.hpp — the C++ type of an IDL `@external` member.
 *
 * IDL4 to C++ 1.0 (Table 7.18) maps an external member to `std::shared_ptr<T>`
 * or an equivalent, and has the structure holding one copy it deeply.
 * `zidl::external<T>` is a `std::shared_ptr<T>` whose copies are deep, so a
 * generated struct keeps its implicit copy constructor (and stays an
 * aggregate). Moves keep the shared object. `T` may be incomplete where the
 * member is declared, which lets a type contain itself; it must be complete
 * where the member is copied.
 *
 * An optional external member is absent when empty. For that use it offers
 * the parts of `std::optional` generated code relies on: `has_value()`,
 * `emplace()`, `reset()` and, from C++17, assignment from `std::nullopt`.
 * The rest needs only C++11.
 */
#ifndef ZIDL_EXTERNAL_HPP
#define ZIDL_EXTERNAL_HPP

#include <memory>
#include <utility>

#if (defined(_MSVC_LANG) ? _MSVC_LANG : __cplusplus) >= 201703L
#include <optional>
#define ZIDL_EXTERNAL_NULLOPT 1
#endif

namespace zidl {

template <class T>
class external : public std::shared_ptr<T> {
    using base = std::shared_ptr<T>;

public:
    external() noexcept = default;
    external(std::nullptr_t) noexcept {}
#ifdef ZIDL_EXTERNAL_NULLOPT
    external(std::nullopt_t) noexcept {}
#endif
    external(base p) noexcept : base(std::move(p)) {}
    /** A new object holding a copy of `value`. */
    external(const T &value) : base(std::make_shared<T>(value)) {}
    external(T &&value) : base(std::make_shared<T>(std::move(value))) {}

    /** A deep copy: a new object holding a copy of `other`'s, if any. */
    external(const external &other) : base(other ? std::make_shared<T>(*other) : nullptr) {}
    external(external &&) noexcept = default;

    external &operator=(const external &other) {
        if (this != &other) base::operator=(external(other));
        return *this;
    }
    external &operator=(external &&) noexcept = default;
    external &operator=(base p) noexcept {
        base::operator=(std::move(p));
        return *this;
    }
    external &operator=(std::nullptr_t) noexcept {
        base::reset();
        return *this;
    }
#ifdef ZIDL_EXTERNAL_NULLOPT
    external &operator=(std::nullopt_t) noexcept {
        base::reset();
        return *this;
    }
#endif

    bool has_value() const noexcept { return static_cast<bool>(*this); }

    /** Replaces the value with one built from `args`; returns it. */
    template <class... Args>
    T &emplace(Args &&...args) {
        base::operator=(std::make_shared<T>(std::forward<Args>(args)...));
        return **this;
    }
};

} // namespace zidl

#endif /* ZIDL_EXTERNAL_HPP */
