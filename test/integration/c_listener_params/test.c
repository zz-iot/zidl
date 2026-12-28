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

static void on_far(const Q_SpotAlias *spot, const Q_ChoiceAlias *choice, const Q_Spots *spots,
                   const Far_Choice_seq *choices, void *data) {
    assert(spot->x == 21 && choice->_d == 2 && choice->_u.at.x == 22 && spots->_length == 1 &&
           spots->_buffer[0].x == 21 && choices->_length == 1 && choices->_buffer[0]._u.at.x == 22 && data == &calls);
    ++calls;
}

static void on_bag(const Q_Bag *bag, void *data) {
    assert(bag->pairs._length == 1 && bag->pairs._buffer[0][1].x == 3);
    assert(bag->picks._length == 1 && bag->picks._buffer[0][1]._u.n == 8);
    assert(bag->nested._length == 1 && bag->nested._buffer[0]._length == 1);
    assert(bag->flags_seq._length == 1 && bag->flags_seq._buffer[0].high == 2 && data == &calls);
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
    l.on_far = on_far;
    l.on_bag = on_bag;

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
    /* C before C23 adds const to a pointer to an array only by a cast. */
    l.on_points((const Q_PointPair *)&pair, &one, l.listener_data);
    l.on_picks((const Q_PickTrio *)&picks, l.listener_data);
    l.on_bits(b, ba, l.listener_data);
    l.on_flags((Q_FlagsAlias)(Q_Flags_FLAG_A | Q_Flags_FLAG_B), l.listener_data);
    l.on_handle(&h, &ha, l.listener_data);
    l.on_longs(&items, l.listener_data);
    Q_LaterAlias outer = {12, 13};
    l.on_later(&outer, l.listener_data);
    Q_SpotAlias spot = {21};
    Q_ChoiceAlias choice;
    memset(&choice, 0, sizeof choice);
    choice._d = 2;
    choice._u.at.x = 22;
    Q_Spots spots;
    memset(&spots, 0, sizeof spots);
    spots._maximum = spots._length = 1;
    spots._buffer = &spot;
    Far_Choice_seq choices;
    memset(&choices, 0, sizeof choices);
    choices._maximum = choices._length = 1;
    choices._buffer = &choice;
    l.on_far(&spot, &choice, &spots, &choices, l.listener_data);

    Q_PointPair one_pair;
    memset(&one_pair, 0, sizeof one_pair);
    one_pair[1].x = 3;
    Q_PickTrio trio;
    memset(&trio, 0, sizeof trio);
    trio[1]._d = 1;
    trio[1]._u.n = 8;
    Q_Bits few;
    memset(&few, 0, sizeof few);
    few.high = 2;
    Q_Bag bag;
    memset(&bag, 0, sizeof bag);
    bag.pairs._maximum = bag.pairs._length = 1;
    bag.pairs._buffer = &one_pair;
    bag.picks._maximum = bag.picks._length = 1;
    bag.picks._buffer = &trio;
    bag.nested._maximum = bag.nested._length = 1;
    bag.nested._buffer = &bag.picks;
    bag.flags_seq._maximum = bag.flags_seq._length = 1;
    bag.flags_seq._buffer = &few;
    l.on_bag(&bag, l.listener_data);
    assert(calls == 10);
    return 0;
}
