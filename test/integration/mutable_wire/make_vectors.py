#!/usr/bin/env python3
"""Independent XTypes 1.3 mutable-type witnesses (PL_CDR and PL_CDR2)."""
from pathlib import Path
import struct

PID_EXTENDED, PID_LIST_END, PID_IGNORE, FLAG_MU = 0x3f01, 0x3f02, 0x3f03, 0x4000


class Wire:
    """An XCDR stream (§7.4.3). `loose` writes what a reader must also accept:
    short headers, lengths padded to 4, PID_LIST_END without FLAG_MUST_UNDERSTAND,
    and a PID_IGNORE and an unknown member before each list end."""

    def __init__(self, version, order, loose=False):
        self.v, self.order, self.loose = version, order, loose
        self.data = bytearray()
        self.origin = 0

    def align(self, n):
        self.data += b'\0' * (-(len(self.data) - self.origin) % min(n, 8 if self.v == 1 else 4))

    def u(self, value, n):
        self.align(n)
        self.data += value.to_bytes(n, self.order)

    def i(self, value, n):
        self.align(n)
        self.data += value.to_bytes(n, self.order, signed=True)

    def f64(self, value):
        self.align(8)
        self.data += struct.pack('<d' if self.order == 'little' else '>d', value)

    def text(self, value):
        raw = value.encode() + b'\0'
        self.u(len(raw), 4)
        self.data += raw

    def patch(self, offset, n, value):
        self.data[offset:offset + n] = value.to_bytes(n, self.order)

    # ── Mutable aggregates ──────────────────────────────────────────────────

    def mutable(self, members):
        """`members`: (id, must_understand, lc, encode) for each present member."""
        if self.v == 2:  # rules 21, 22, 27
            self.align(4)
            dh = len(self.data)
            self.u(0, 4)
            for id, mu, lc, encode in members:
                if lc is not None:
                    self.u((mu << 31) | (lc << 28) | id, 4)
                    encode()
                else:
                    self.u((mu << 31) | (4 << 28) | id, 4)
                    nextint = len(self.data)
                    self.u(0, 4)
                    encode()
                    self.patch(nextint, 4, len(self.data) - nextint - 4)
            self.patch(dh, 4, len(self.data) - dh - 4)
            return
        for id, mu, _, encode in members:  # rules 23, 24, 25, 28
            self.parameter(id, mu, encode)
        if self.loose:
            self.align(4)
            self.u(PID_IGNORE, 2)
            self.u(4, 2)
            self.u(0xdeadbeef, 4)
            self.parameter(0x1234, False, lambda: self.text('unknown'))
        self.align(4)
        self.u(PID_LIST_END if self.loose else FLAG_MU | PID_LIST_END, 2)
        self.u(0, 2)

    def parameter(self, id, mu, encode):
        self.align(4)
        short = self.loose and id <= 0x3f00
        if short:
            self.u((FLAG_MU if mu else 0) | id, 2)
            length = len(self.data)
            self.u(0, 2)
        else:
            self.u(FLAG_MU | PID_EXTENDED, 2)
            self.u(8, 2)
            self.u((mu << 30) | id, 4)
            length = len(self.data)
            self.u(0, 4)
        origin, start = self.origin, len(self.data)
        self.origin = start
        encode()
        if self.loose:
            self.align(4)  # XTypes 1.1 lengths, padded to 4
        self.patch(length, 2 if short else 4, len(self.data) - start)
        self.origin = origin

    # ── The shapes ──────────────────────────────────────────────────────────

    def leaf(self, tag, value):
        self.mutable([(0, False, 0, lambda: self.u(tag, 1)), (1, False, 3, lambda: self.f64(value))])

    def pair(self, values):
        for x in values:
            self.u(x, 8)

    def leaves(self, items):
        def body():
            self.u(len(items), 4)
            for tag, value in items:
                self.leaf(tag, value)
        if self.v == 1:
            return body()
        self.align(4)
        dh = len(self.data)
        self.u(0, 4)
        body()
        self.patch(dh, 4, len(self.data) - dh - 4)

    def sample(self, maybe, key_only=False):
        members = [(0, True, 2, lambda: self.i(7, 4))]
        if not key_only:
            members += [
                (1, False, 0, lambda: self.u(0xa5, 1)),
                (2, False, 3, lambda: self.u(0x0102030405060708, 8)),
                (3, False, None, lambda: self.text('hello')),
                (4, False, None, lambda: self.leaves([(1, 1.5), (2, -2.25)])),
                (5, False, None, lambda: self.pair([42, 43])),
            ]
            if maybe:
                members.append((6, False, 3, lambda: self.f64(3.5)))
            members += [
                (16200, False, 1, lambda: self.i(-3, 2)),
                (16201, False, None, lambda: self.leaf(9, 0.125)),
            ]
        self.mutable(members)

    def holder(self):
        self.u(0x11, 1)
        self.leaf(3, 2.5)
        self.u(0x1122334455667788, 8)

    def choice(self, case):
        disc = (0, True, 1, lambda: self.i(case, 2))
        arm = {
            1: (1, False, 2, lambda: self.i(-5, 4)),
            2: (2, False, None, lambda: self.text('two')),
            3: (3, False, None, lambda: self.leaf(4, 8.0)),
            4: (4, False, None, lambda: (self.u(0x0102030405060708, 8), self.u(9, 8))),
        }[case]
        self.mutable([disc, arm])

    def wrapper(self, case, other):
        members = [(0, False, None, lambda: self.choice(case))]
        if other:
            members.append((1, False, None, lambda: self.choice(2)))
        self.mutable(members)


def payload(name, variant, version, order, loose):
    w = Wire(version, order, loose)
    top = 'final'
    if name == 'Sample':
        w.sample(variant == 1)
        top = 'mutable'
    elif name == 'SampleKey':
        w.sample(False, key_only=True)
        top = 'mutable'
    elif name == 'Holder':
        w.holder()
    else:
        w.wrapper(variant // 2 + 1, variant % 2 == 1)
        top = 'mutable'
    if version == 1:
        kind = 2 if top == 'mutable' else 0
    else:
        kind = 10 if top == 'mutable' else 6
    kind += order == 'little'
    return kind.to_bytes(2, 'big') + b'\0\0' + w.data


rows = []
for name, variants in [('Sample', [0, 1]), ('SampleKey', [0]), ('Holder', [0]), ('Wrapper', list(range(8)))]:
    for variant in variants:
        for version in [1, 2]:
            for order in ['little', 'big']:
                exact = payload(name, variant, version, order, False)
                loose = payload(name, variant, version, order, version == 1)
                rows.append(f'{name} {variant} {version} {int(order == "big")} {exact.hex()} {loose.hex()}')
Path(__file__).with_name('vectors.txt').write_text('\n'.join(rows) + '\n')
