/* Compiles the listener header (C99, and as C++11) and calls each callback
   through the listener struct, the way a middleware would. */
#include LISTENER_HEADER

#include <assert.h>
#include <string.h>

static int calls;

static void on_base(Q_ColorAlias c, void *data) {
    assert(c == Q_Color_BLUE && data == &calls);
    ++calls;
}

static void on_points(const Q_PointPair *pair, const Q_PointAlias *one, void *data) {
    assert((*pair)[0].x == 1 && (*pair)[1].y == 4 && one->x == 5 && data == &calls);
    ++calls;
}

static void on_picks(const Q_PickTrio *picks, void *data) {
    assert((*picks)[0]._d == 1 && (*picks)[0]._u.n == 7 && (*picks)[2]._u.at.y == 9 && data == &calls);
    ++calls;
}

static void on_bits(Q_Bits b, Q_BitsAlias ba, void *data) {
    assert(b.low == 5 && ba.high == 17 && data == &calls);
    ++calls;
}

static void on_flags(Q_FlagsAlias f, void *data) {
    assert(f == (Q_Flags_FLAG_A | Q_Flags_FLAG_B) && data == &calls);
    ++calls;
}

static void on_handle(const Q_Handle *h, const Q_HandleAlias *ha, void *data) {
    assert(*h == &calls && *ha == NULL && data == &calls);
    ++calls;
}

static void on_longs(const Q_Longs *items, void *data) {
    assert(items->_length == 2 && items->_buffer[1] == 11 && data == &calls);
    ++calls;
}

static void on_later(const Q_LaterAlias *one, void *data) {
    assert(one->v == 12 && one->w == 13 && data == &calls);
    ++calls;
}

int main(void) {
    Q_Listener l;
    memset(&l, 0, sizeof l);
    l.listener_data = &calls;
    l.on_base = on_base;
    l.on_points = on_points;
    l.on_picks = on_picks;
    l.on_bits = on_bits;
    l.on_flags = on_flags;
    l.on_handle = on_handle;
    l.on_longs = on_longs;
    l.on_later = on_later;

    Q_PointPair pair;
    memset(&pair, 0, sizeof pair);
    pair[0].x = 1;
    pair[1].y = 4;
    Q_PointAlias one = {5, 6};
    Q_PickTrio picks;
    memset(&picks, 0, sizeof picks);
    picks[0]._d = 1;
    picks[0]._u.n = 7;
    picks[2]._d = 2;
    picks[2]._u.at.y = 9;
    Q_Bits b;
    memset(&b, 0, sizeof b);
    b.low = 5;
    Q_BitsAlias ba;
    memset(&ba, 0, sizeof ba);
    ba.high = 17;
    Q_Handle h = &calls;
    Q_HandleAlias ha = NULL;
    int32_t nums[2] = {10, 11};
    Q_Longs items;
    memset(&items, 0, sizeof items);
    items._maximum = items._length = 2;
    items._buffer = nums;

    l.on_base(Q_Color_BLUE, l.listener_data);
    l.on_points(&pair, &one, l.listener_data);
    l.on_picks(&picks, l.listener_data);
    l.on_bits(b, ba, l.listener_data);
    l.on_flags((Q_FlagsAlias)(Q_Flags_FLAG_A | Q_Flags_FLAG_B), l.listener_data);
    l.on_handle(&h, &ha, l.listener_data);
    l.on_longs(&items, l.listener_data);
    Q_LaterAlias outer = {12, 13};
    l.on_later(&outer, l.listener_data);
    assert(calls == 8);
    return 0;
}
