#include <assert.h>
#include <stddef.h>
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
    return 0;
}
