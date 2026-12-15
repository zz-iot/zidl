#include <assert.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "wide_abi.h"

#ifdef WIDE_ABI_PREFIXED
#define WIDE(name) Test_WideAbi_##name
#define WIDE_INIT(name) ZIDL_INIT_Test_WideAbi_##name
#else
#define WIDE(name) WideAbi_##name
#define WIDE_INIT(name) ZIDL_INIT_WideAbi_##name
#endif

extern WIDE(Calc) test_wide_calc(void);
extern void test_wide_layout(size_t out[9]);
extern WIDE(Scalar) test_wide_default(void);
extern void test_collections_layout(size_t out[6]);
extern void test_wide_fail_allocations(bool fail);
extern bool test_wide_allocator_is_clean(void);

#ifdef WIDE_ABI_CDR_ALLOCATOR
static void *reject_allocation(void *ctx, size_t len, size_t alignment) {
    (void)ctx;
    (void)len;
    (void)alignment;
    return NULL;
}
#endif

int main(void) {
    _Static_assert(sizeof(ZidlCdrBinary128) == 16, "binary128 size");
    _Static_assert(_Alignof(ZidlCdrBinary128) == 1, "binary128 alignment");

    size_t layout[9];
    test_wide_layout(layout);
    assert(layout[0] == sizeof(WIDE(Payload)));
    assert(layout[1] == _Alignof(WIDE(Payload)));
    assert(layout[2] == offsetof(WIDE(Payload), tag));
    assert(layout[3] == offsetof(WIDE(Payload), value));
    assert(layout[4] == offsetof(WIDE(Payload), tail));
    assert(layout[5] == sizeof(WIDE(Wrapped)));
    assert(layout[6] == offsetof(WIDE(Wrapped), body));
    assert(layout[7] == offsetof(WIDE(Payload), _present));
    assert(layout[8] == offsetof(WIDE(Payload), maybe));

    const WIDE(Scalar) values[] = {
        WIDE_INIT(OnePlusUlp),
        {{0}}, /* positive zero */
        {{0x80}}, /* negative zero */
        {{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}}, /* subnormal */
        {{0x7f, 0xff, 0x49, 0xdb, 0x39, 0x55, 0xa7, 0x24,
          0x8f, 0x99, 0x01, 0xc0, 0xa0, 0xee, 0xba, 0x17}}, /* signaling NaN */
    };
    WIDE(Calc) calc = test_wide_calc();
    assert(calc != NULL);
    for (size_t i = 0; i < sizeof values / sizeof values[0]; ++i) {
        const WIDE(Scalar) scalar = WIDE(Calc_echo)(calc, values[i]);
        assert(memcmp(&scalar, &values[i], sizeof scalar) == 0);
        WIDE(Scalar) edited = values[i];
        WIDE(Scalar) previous;
        assert(WIDE(Calc_update)(calc, &edited, &previous) == 0x10203040);
        assert(memcmp(&previous, &values[i], sizeof previous) == 0);
        WIDE(Scalar) expected = values[i];
        expected.bytes[0] ^= 0x80;
        assert(memcmp(&edited, &expected, sizeof edited) == 0);
        /* The later parameter (previous) wins when both outputs share storage. */
        edited = values[i];
        assert(WIDE(Calc_update)(calc, &edited, &edited) == 0x10203040);
        assert(memcmp(&edited, &values[i], sizeof edited) == 0);
        WIDE(Payload) payload = {.tag = 0x12, .value = values[i], .tail = 0x10203040};
        WIDE(Payload_set_counter)(&payload, 41);
        payload.maybe = values[i];
        const WIDE(Payload) absent = WIDE(Calc_echo_payload)(calc, &payload);
        assert(!WIDE(Payload_has_maybe)(&absent));
        assert(WIDE(Payload_has_counter)(&absent) && absent.counter == 42);
        WIDE(Payload_set_maybe)(&payload, values[i]);
        const WIDE(Payload) result = WIDE(Calc_echo_payload)(calc, &payload);
        assert(result.tag == 0xed && result.tail == 0x10203041);
        assert(WIDE(Payload_has_counter)(&result) && result.counter == 42);
        assert(memcmp(&result.value, &values[i], sizeof scalar) == 0);
        assert(WIDE(Payload_has_maybe)(&result));
        assert(memcmp(&result.maybe, &values[i], sizeof scalar) == 0);

        const WIDE(Wrapped) wrapped = {.tag = 0xab, .body = payload};
        const WIDE(Wrapped) wrapped_result = WIDE(Calc_echo_wrapped)(calc, &wrapped);
        assert(wrapped_result.tag == 0xab);
        assert(wrapped_result.body.tag == result.tag && wrapped_result.body.tail == result.tail);
        assert(memcmp(&wrapped_result.body.value, &values[i], sizeof scalar) == 0);
        assert(WIDE(Payload_has_maybe)(&wrapped_result.body));
        assert(memcmp(&wrapped_result.body.maybe, &values[i], sizeof scalar) == 0);
    }
    const WIDE(Payload) defaults = WIDE(Calc_echo_payload)(calc, NULL);
    assert(!WIDE(Payload_has_counter)(&defaults));
    assert(WIDE(Payload_has_maybe)(&defaults));
    assert(memcmp(&defaults.maybe, &values[0], sizeof defaults.maybe) == 0);
    const WIDE(Scalar) mirror_default = test_wide_default();
    assert(memcmp(&defaults.value, &values[0], sizeof mirror_default) == 0);
    assert(memcmp(&mirror_default, &values[0], sizeof mirror_default) == 0);
    size_t collections_layout[6];
    test_collections_layout(collections_layout);
    assert(collections_layout[0] == sizeof(WIDE(Collections)));
    assert(collections_layout[1] == offsetof(WIDE(Collections), fixed_values));
    assert(collections_layout[2] == offsetof(WIDE(Collections), grid));
    assert(collections_layout[3] == offsetof(WIDE(Collections), bounded_values));
    assert(collections_layout[4] == offsetof(WIDE(Collections), unbounded_values));

    WIDE(Scalar) borrowed[] = {values[2], values[4]};
    WIDE(BoundedValues) bounded = {._maximum = 2, ._length = 2, ._buffer = borrowed};
    WIDE(Values) unbounded = {._maximum = 2, ._length = 2, ._buffer = borrowed};
    WIDE(Calc) constructed = WIDE(Calc_create)(&bounded);
    assert(constructed != NULL && WIDE(Calc_create)(NULL) == NULL);
    WIDE(Calc_destroy)(constructed);
    assert(WIDE(Calc_count_values)(&unbounded) == 2);
    assert(WIDE(Calc_count_values)(NULL) == 0);
    for (size_t i = 0; i < sizeof borrowed / sizeof borrowed[0]; ++i) {
        WIDE(Scalar) from_bounded = WIDE(Calc_bounded_at)(calc, &bounded, (uint32_t)i);
        WIDE(Scalar) from_unbounded = WIDE(Calc_value_at)(calc, &unbounded, (uint32_t)i);
        assert(memcmp(&from_bounded, &borrowed[i], sizeof from_bounded) == 0);
        assert(memcmp(&from_unbounded, &borrowed[i], sizeof from_unbounded) == 0);
    }
    WIDE(Scalar) over_bound_input[] = {values[2], values[4], values[0]};
    bounded._maximum = bounded._length = 3;
    bounded._buffer = over_bound_input;
    assert(WIDE(Calc_create)(&bounded) == NULL);
    unbounded._maximum = 1;
    assert(WIDE(Calc_count_values)(&unbounded) == 0);
    unbounded._maximum = 2;
    unbounded._buffer = NULL;
    assert(WIDE(Calc_count_values)(&unbounded) == 0);
    assert(memcmp(borrowed, (WIDE(Scalar)[]){values[2], values[4]}, sizeof borrowed) == 0);

    WIDE(BoundedValues) bounded_result = WIDE(Calc_get_bounded)(calc, true);
    assert(bounded_result._length == 1 && bounded_result._release);
    assert(memcmp(bounded_result._buffer, &values[4], sizeof values[4]) == 0);
    WIDE(BoundedValues_free)(&bounded_result);
    bounded_result = WIDE(Calc_get_bounded)(calc, false);
    assert(bounded_result._length == 0 && bounded_result._buffer == NULL);

    WIDE(BoundedValues) extra;
    WIDE(ValuesAlias) owned_result = WIDE(Calc_get_values)(calc, 0, &extra);
    WIDE(ValuesAlias) borrowed_result = WIDE(Calc_get_values)(calc, 1, NULL);
    assert(owned_result._length == 1 && owned_result._release);
    assert(borrowed_result._length == 1 && borrowed_result._release);
    assert(extra._length == 1 && extra._release);
    assert(memcmp(owned_result._buffer, &values[4], sizeof values[4]) == 0);
    assert(memcmp(borrowed_result._buffer, &values[4], sizeof values[4]) == 0);
    assert(memcmp(extra._buffer, &values[4], sizeof values[4]) == 0);
    assert(owned_result._buffer != borrowed_result._buffer);
    WIDE(Values_free)(&owned_result);
    WIDE(Values_free)(&borrowed_result);
    WIDE(BoundedValues_free)(&extra);
    for (uint32_t kind = 2; kind <= 3; ++kind) {
        WIDE(ValuesAlias) empty = WIDE(Calc_get_values)(calc, kind, NULL);
        assert(empty._length == 0 && empty._buffer == NULL && !empty._release);
    }

    WIDE(Values) first_out, second_out;
    WIDE(BoundedValues) bounded_out;
    assert(WIDE(Calc_fill_sequences)(calc, &first_out, &second_out, &bounded_out) == 0x10203040);
    WIDE(Scalar) negative = values[0];
    negative.bytes[0] ^= 0x80;
    assert(first_out._release && first_out._length == 1);
    assert(second_out._release && second_out._length == 1);
    assert(bounded_out._release && bounded_out._length == 1);
    assert(memcmp(first_out._buffer, &values[0], sizeof negative) == 0);
    assert(memcmp(second_out._buffer, &negative, sizeof negative) == 0);
    assert(memcmp(bounded_out._buffer, &values[0], sizeof negative) == 0);
    WIDE(Values_free)(&first_out);
    WIDE(Values_free)(&second_out);
    WIDE(BoundedValues_free)(&bounded_out);

    WIDE(Values) shared_out;
    assert(WIDE(Calc_fill_sequences)(calc, &shared_out, &shared_out, NULL) == 0x10203040);
    assert(shared_out._release && shared_out._length == 1);
    assert(memcmp(shared_out._buffer, &negative, sizeof negative) == 0);
    assert(WIDE(Calc_copy_values)(calc, &shared_out, &shared_out) == 1);
    assert(shared_out._release && shared_out._length == 1);
    assert(memcmp(shared_out._buffer, &negative, sizeof negative) == 0);
    WIDE(Values_free)(&shared_out);

    WIDE(ValuesAlias) current = {._maximum = 2, ._length = 2, ._buffer = borrowed};
    WIDE(BoundedValues) bounded_edit = {._maximum = 2, ._length = 2, ._buffer = borrowed};
    WIDE(Values) previous;
    assert(WIDE(Calc_edit_sequences)(calc, &previous, &current, &bounded_edit) == 2);
    assert(previous._release && previous._length == 2);
    assert(current._release && current._length == 2);
    assert(bounded_edit._release && bounded_edit._length == 2);
    assert(memcmp(previous._buffer, borrowed, sizeof borrowed) == 0);
    assert(memcmp(current._buffer, &values[1], sizeof negative) == 0);
    assert(memcmp(bounded_edit._buffer, current._buffer, sizeof borrowed) == 0);
    assert(memcmp(borrowed, (WIDE(Scalar)[]){values[2], values[4]}, sizeof borrowed) == 0);
    WIDE(Values_free)(&previous);
    WIDE(BoundedValues_free)(&bounded_edit);

    // A write-only parameter can alias a live inout descriptor. The later copy wins.
    assert(WIDE(Calc_edit_sequences)(calc, &current, &current, NULL) == 2);
    assert(current._release && current._length == 2);
    assert(memcmp(current._buffer, borrowed, sizeof borrowed) == 0);

    test_wide_fail_allocations(true);
    assert(WIDE(Calc_edit_sequences)(calc, &previous, &current, NULL) == 0);
    assert(previous._buffer == NULL && current._buffer == NULL);
    assert(WIDE(Calc_fill_sequences)(calc, &first_out, NULL, NULL) == 0x10203040);
    assert(first_out._buffer == NULL);
    test_wide_fail_allocations(false);

#ifdef WIDE_ABI_CDR_ALLOCATOR
    const ZidlAllocator rejecting = {.alloc = reject_allocation};
    zidl_cdr_set_allocator(&rejecting);
    assert(WIDE(Calc_fill_sequences)(calc, &first_out, &second_out, &bounded_out) == 0x10203040);
    assert(first_out._buffer == NULL && second_out._buffer == NULL && bounded_out._buffer == NULL);
    owned_result = WIDE(Calc_get_values)(calc, 0, &extra);
    assert(owned_result._buffer == NULL && extra._buffer == NULL);
    bounded_result = WIDE(Calc_get_bounded)(calc, true);
    assert(bounded_result._buffer == NULL);
    zidl_cdr_set_allocator(NULL);
#endif

    WIDE(Collections) collections = {
        .tag = 17,
        .fixed_values = {values[0], values[4]},
        .grid = {{values[1], values[2]}, {values[3], values[4]}},
        .bounded_values = {._maximum = 2, ._length = 2, ._buffer = borrowed},
        .unbounded_values = {._maximum = 2, ._length = 2, ._buffer = borrowed},
    };
    assert(collections_layout[5] == sizeof collections.bounded_values);
    WIDE(Collections) copy = WIDE(Calc_echo_collections)(calc, &collections);
    assert(copy.tag == collections.tag);
    assert(!WIDE(Collections_has_maybe_fixed)(&copy));
    assert(!WIDE(Collections_has_maybe_grid)(&copy));
    assert(!WIDE(Collections_has_maybe_bounded)(&copy));
    assert(!WIDE(Collections_has_maybe_unbounded)(&copy));
    assert(memcmp(copy.fixed_values, collections.fixed_values, sizeof copy.fixed_values) == 0);
    assert(memcmp(copy.grid, collections.grid, sizeof copy.grid) == 0);
    assert(copy.bounded_values._length == 2 && copy.bounded_values._release);
    assert(copy.unbounded_values._length == 2 && copy.unbounded_values._release);
    assert(copy.bounded_values._buffer != borrowed && copy.unbounded_values._buffer != borrowed);
    assert(copy.bounded_values._buffer != copy.unbounded_values._buffer);
    assert(memcmp(copy.bounded_values._buffer, borrowed, sizeof borrowed) == 0);
    assert(memcmp(copy.unbounded_values._buffer, borrowed, sizeof borrowed) == 0);
    WIDE(Collections_free)(&copy);
    WIDE(Collections_free)(&copy);
    assert(copy.bounded_values._buffer == NULL && copy.unbounded_values._buffer == NULL);
    assert(memcmp(borrowed, (WIDE(Scalar)[]){values[2], values[4]}, sizeof borrowed) == 0);

    collections.bounded_values._maximum = 1;
    collections.unbounded_values._buffer = NULL;
    copy = WIDE(Calc_echo_collections)(calc, &collections);
    assert(copy.bounded_values._length == 0 && copy.unbounded_values._length == 0);
    WIDE(Collections_free)(&copy);

    WIDE(Scalar) over_bound[] = {values[0], values[1], values[2]};
    collections.bounded_values._maximum = collections.bounded_values._length = 3;
    collections.bounded_values._buffer = over_bound;
    copy = WIDE(Calc_echo_collections)(calc, &collections);
    assert(copy.bounded_values._length == 0);
    WIDE(Collections_free)(&copy);

    WIDE(Collections) optional = {
        // Arrays are assigned directly. The first two bits mark their presence.
        ._present = 3,
        .maybe_fixed = {values[0], values[4]},
        .maybe_grid = {{values[1], values[2]}, {values[3], values[4]}},
    };
    collections.bounded_values._maximum = collections.bounded_values._length = 2;
    collections.bounded_values._buffer = borrowed;
    collections.unbounded_values._buffer = borrowed;
    WIDE(Collections_set_maybe_bounded)(&optional, collections.bounded_values);
    WIDE(Collections_set_maybe_unbounded)(&optional, collections.unbounded_values);
    copy = WIDE(Calc_echo_collections)(calc, &optional);
    assert(WIDE(Collections_has_maybe_fixed)(&copy));
    assert(WIDE(Collections_has_maybe_grid)(&copy));
    assert(WIDE(Collections_has_maybe_bounded)(&copy));
    assert(WIDE(Collections_has_maybe_unbounded)(&copy));
    assert(memcmp(copy.maybe_fixed, optional.maybe_fixed, sizeof copy.maybe_fixed) == 0);
    assert(memcmp(copy.maybe_grid, optional.maybe_grid, sizeof copy.maybe_grid) == 0);
    assert(copy.maybe_bounded._length == 2 && copy.maybe_bounded._release);
    assert(copy.maybe_unbounded._length == 2 && copy.maybe_unbounded._release);
    assert(copy.maybe_bounded._buffer != borrowed && copy.maybe_unbounded._buffer != borrowed);
    assert(copy.maybe_bounded._buffer != copy.maybe_unbounded._buffer);
    assert(memcmp(copy.maybe_bounded._buffer, borrowed, sizeof borrowed) == 0);
    assert(memcmp(copy.maybe_unbounded._buffer, borrowed, sizeof borrowed) == 0);
    WIDE(Collections_free)(&copy);
    WIDE(Collections_free)(&copy);
    assert(copy._present == 0);
    assert(copy.maybe_bounded._buffer == NULL && copy.maybe_unbounded._buffer == NULL);

    optional.maybe_bounded._maximum = optional.maybe_bounded._length = 3;
    optional.maybe_bounded._buffer = over_bound;
    optional.maybe_unbounded._length = 0;
    copy = WIDE(Calc_echo_collections)(calc, &optional);
    assert(WIDE(Collections_has_maybe_bounded)(&copy) && copy.maybe_bounded._length == 0);
    assert(WIDE(Collections_has_maybe_unbounded)(&copy) && copy.maybe_unbounded._length == 0);
    WIDE(Collections_free)(&copy);

    // Clearing presence ignores the payload even when its descriptor is populated.
    optional._present = 0;
    optional.maybe_unbounded._length = 2;
    copy = WIDE(Calc_echo_collections)(calc, &optional);
    assert(copy._present == 0);
    assert(copy.maybe_bounded._buffer == NULL && copy.maybe_unbounded._buffer == NULL);
    WIDE(Collections_free)(&copy);
    optional.maybe_unbounded._release = true;
    WIDE(Collections_free)(&optional);
    assert(optional.maybe_unbounded._buffer == NULL);
    assert(memcmp(borrowed, (WIDE(Scalar)[]){values[2], values[4]}, sizeof borrowed) == 0);

    WIDE(Values) owned = {._maximum = 2, ._length = 2, ._buffer = malloc(sizeof borrowed), ._release = true};
    assert(owned._buffer != NULL);
    memcpy(owned._buffer, borrowed, sizeof borrowed);
    WIDE(Values_free)(&owned);
    assert(owned._buffer == NULL && owned._length == 0 && !owned._release);
    assert(test_wide_allocator_is_clean());
    return 0;
}
