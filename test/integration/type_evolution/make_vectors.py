#!/usr/bin/env python3
"""Independent XTypes 1.3 type-evolution witnesses (§7.2.4.4.8, §7.4.3).

Each row encodes a writer's value and the value a reader of an assignable
type must decode from it: the writer's members it shares, and for the rest
their defaults (Table 19). Members are given by the schemas below, which
mirror evolution.idl; the encoder doesn't call zidl.
"""
from pathlib import Path
import struct

PID_EXTENDED, PID_LIST_END, FLAG_MU = 0x3f01, 0x3f02, 0x4000

# ── Schemas ───────────────────────────────────────────────────────────────────
# A type is a tuple: ('i32',), ('u8',), ('f64',), ('str',), ('enum', default),
# ('seq', T), ('arr', T, n), ('map', K, V), or a Struct or Union.


class M:
    def __init__(self, name, t, id=None, optional=False, mu=False, default=None):
        self.name, self.t, self.id, self.optional, self.mu = name, t, id, optional, mu
        self.default = default


class Struct:
    def __init__(self, ext, members, base=None):
        self.ext, self.base = ext, base
        own = base.members if base else []
        next_id = own[-1].id + 1 if own else 0
        for m in members:  # @autoid(SEQUENTIAL) after the base's
            if m.id is None:
                m.id = next_id
            next_id = m.id + 1
        self.members = own + members


class Union:
    def __init__(self, ext, cases, default=None):
        """`cases`: {label: (name, type)}; ids follow from 1 (§7.3.1.2.1.1)."""
        self.ext, self.default = ext, default
        self.arms = {label: (i + 1, t) for i, (label, (_, t)) in enumerate(cases.items())}
        if default:
            self.default_arm = (len(cases) + 1, default)


I32, U8, F64, STR = ('i32',), ('u8',), ('f64',), ('str',)
KIND = ('enum', 1)  # K0, @default_literal K1

App1 = Struct('appendable', [M('a', I32)])
App2 = Struct('appendable', [M('a', I32), M('b', I32)])
App3 = Struct('appendable', [M('a', I32), M('b', I32), M('c', I32, optional=True), M('s', STR)])
T = {'App1': App1, 'App2': App2, 'App3': App3}
for n in '123':
    app = T['App' + n]
    T['HoldApp' + n] = Struct('appendable', [M('x', app), M('tail', I32)])
    T['FHoldApp' + n] = Struct('final', [M('x', app), M('tail', I32)])
    T['SeqApp' + n] = Struct('appendable', [M('v', ('seq', app)), M('tail', I32)])
    T['ArrApp' + n] = Struct('final', [M('v', ('arr', app, 2)), M('tail', I32)])
    T['MapApp' + n] = Struct('final', [M('m', ('map', I32, app)), M('tail', I32)])
T['AppD'] = AppD = Struct('appendable', [M('a', I32), M('b', I32, default=5), M('s', STR, default='hi'), M('mode', KIND)])
T['AppN'] = Struct('appendable', [M('a', I32), M('d', AppD), M('ds', ('arr', AppD, 2))])
KINDS = ('arr', KIND, 2)
# A multidimensional array is one array on the wire, its elements flattened.
T['AppE'] = Struct('appendable', [M('a', I32), M('x', I32, optional=True), M('modes', KINDS), M('ks', KINDS),
                                  M('grid', ('arr', KIND, 4)), M('rows', ('arr', KIND, 4))])
T['MutW'] = Struct('mutable', [M('a', I32, 1), M('extra', STR, 5), M('tail', I32, 4)])
T['MutWlite'] = Struct('mutable', [M('a', I32, 1), M('tail', I32, 4)])
T['MutWmu'] = Struct('mutable', [M('a', I32, 1), M('mu', I32, 8, mu=True), M('tail', I32, 4)])
T['MutR'] = Struct('mutable', [M('a', I32, 1), M('tail', I32, 4)])
T['MutR2'] = Struct('mutable', [M('a', I32, 1), M('b', I32, 2), M('o', I32, 6, optional=True), M('s', STR, 7), M('tail', I32, 4)])
T['MutRD'] = Struct('mutable', [M('a', I32, 1), M('b', I32, 2, default=5), M('o', U8, 3, default=7),
                                M('s', STR, 7, default='hi'), M('mode', KIND, 10), M('tail', I32, 4)])
T['MutN'] = Struct('mutable', [M('a', I32, 1), M('d', AppD, 2), M('tail', I32, 4)])
T['MutE'] = Struct('mutable', [M('a', I32, 1), M('x', I32, 2, optional=True), M('modes', KINDS, 3),
                               M('ks', KINDS, 5), M('tail', I32, 4)])
for n in '123':
    T['MHold' + n] = Struct('mutable', [M('x', T['App' + n], 1), M('tail', I32, 2)])
T['App5'] = Struct('appendable', [M(n, I32) for n in 'adbce'])
T['BaseA'] = BaseA = Struct('appendable', [M('a', I32), M('d', I32, default=4)])
T['DerA'] = Struct('appendable', [M('b', I32), M('c', I32, default=3)], base=BaseA)
T['MBase'] = MBase = Struct('mutable', [M('a', I32, 1), M('q', I32, 3, default=2)])
T['MDer'] = Struct('mutable', [M('tail', I32, 4), M('z', I32, 9, default=6)], base=MBase)
UW = Union('appendable', {1: ('x', I32), 2: ('y', STR), 3: ('z', F64)})
UR = Union('appendable', {1: ('x', I32), 2: ('y', STR)})
UDR = Union('appendable', {1: ('x', I32), 2: ('y', STR)}, default=F64)
MUW = Union('mutable', {1: ('x', I32), 3: ('z', F64)})
MUR = Union('mutable', {1: ('x', I32)})
for name, u in [('UnW', UW), ('UnR', UR), ('UnDR', UDR), ('MUnW', MUW), ('MUnR', MUR)]:
    T[name] = Struct('appendable', [M('u', u), M('tail', I32)])
T['PadW'] = Struct('final', [M('a', I32), M('o', U8)])
T['PadAW'] = Struct('appendable', [M('a', I32), M('o', U8)])
T['PadAR'] = Struct('appendable', [M('a', I32), M('o', U8), M('p', U8, default=9)])
WIDE, BITS = ('enum', 0), ('bits',)  # A bit_bound(8) bitmask is one octet.
for side, kind, bits in [('W', WIDE, BITS), ('R', KIND, BITS)]:
    T['En' + side] = Struct('appendable', [M('k', kind), M('ks', ('arr', kind, 2)), M('kseq', ('seq', kind)), M('tail', I32)])
    T['Bm' + side] = Struct('appendable', [M('m', bits), M('ms', ('arr', bits, 2)), M('mseq', ('seq', bits)), M('tail', I32)])
    T['StrW' if side == 'W' else 'StrR'] = Struct('appendable', [M('s', STR), M('ss', ('seq', STR)), M('sa', ('arr', STR, 2)), M('tail', I32)])
# Union arms by label; the discriminator is encoded as its 32-bit value.
T['UnKW'] = Struct('appendable', [M('u', Union('appendable', {0: ('x', I32), 2: ('z', I32)})), M('tail', I32)])
T['UnKR'] = Struct('appendable', [M('u', Union('appendable', {0: ('x', I32), 1: ('y', STR)})), M('tail', I32)])
for side in 'WR':
    T['UnS' + side] = Struct('appendable', [M('u', Union('appendable', {1: ('s', STR), 2: ('x', I32)})), M('tail', I32)])

T['InW'] = InW = Struct('appendable', [M('a', STR), M('b', I32)])
T['InR'] = InR = Struct('appendable', [M('a', STR), M('b', I32, default=3)])
for side, kind, inner in [('W', WIDE, InW), ('R', KIND, InR)]:
    T['Tc' + side] = Struct('appendable', [
        M('t', STR), M('d', STR, default='hi' if side == 'R' else None), M('o', STR, optional=True),
        M('qt', ('seq', I32)), M('qd', ('seq', I32)), M('qst', ('seq', STR)), M('qs', ('seq', STR)),
        M('qk', ('seq', kind)), M('qn', ('seq', inner)), M('mt', ('map', I32, I32)), M('mv', ('map', I32, STR)),
        M('k', kind), M('n', inner), M('tail', I32)])
    T['MapKey' + side] = Struct('appendable', [M('m', ('map', kind, I32)), M('tail', I32)])
    T['MutTc' + side] = Struct('mutable', [M('s', STR, 1), M('o', STR, 2, optional=True), M('tail', I32, 4)])
T['UnTcR'] = Struct('appendable', [M('u', Union('appendable', {0: ('x', I32), 1: ('y', I32)})), M('tail', I32)])
T['UnSTR'] = T['UnSR']
T['UnAW'] = Struct('appendable', [M('u', Union('appendable', {1: ('a', ('arr', WIDE, 2)), 2: ('x', I32)})), M('tail', I32)])
T['UnAR'] = Struct('appendable', [M('u', Union('appendable', {1: ('a', ('arr', KIND, 2)), 2: ('x', I32)})), M('tail', I32)])
for side, kind, inner, arms in [('W', WIDE, InW, {0: ('x', I32), 2: ('z', I32)}), ('R', KIND, InR, {0: ('x', I32), 1: ('y', I32)})]:
    T['TcMore' + side] = Struct('appendable', [
        M('mt', ('map', I32, inner)), M('qq', ('seq', ('seq', I32))), M('ka', ('arr', kind, 2)), M('ts', STR),
        M('u', Union('appendable', arms)), M('mu', Union('mutable', arms)), M('fu', Union('final', arms)), M('tail', I32)])


def default(t):
    """A member's value when the writer's data leaves it out (Table 9)."""
    if isinstance(t, Struct):
        return {m.name: (None if m.optional else m.default if m.default is not None else default(m.t)) for m in t.members}
    if isinstance(t, Union):
        return None  # Never left out in these rows.
    return {'i32': 0, 'u8': 0, 'f64': 0.0, 'str': '', 'enum': t[-1], 'bits': 0, 'seq': [], 'map': {}}.get(t[0]) \
        if t[0] != 'arr' else [default(t[1]) for _ in range(t[2])]


def value(t, given):
    """`given`'s members over the type's defaults, recursively."""
    if isinstance(t, Struct):
        out = default(t)
        for m in t.members:
            if m.name in given:
                out[m.name] = None if given[m.name] is None else value(m.t, given[m.name])
        return out
    if isinstance(t, tuple) and t[0] == 'seq':
        return [value(t[1], x) for x in given]
    if isinstance(t, tuple) and t[0] == 'arr':
        return [value(t[1], x) for x in given]
    if isinstance(t, tuple) and t[0] == 'map':
        return {k: value(t[2], x) for k, x in given.items()}
    return given


# ── Encoder (little-endian) ───────────────────────────────────────────────────


def primitive(t):
    return isinstance(t, tuple) and t[0] in ('i32', 'u8', 'f64', 'enum', 'bits')


def plain(t):
    """A primitive type of §7.2.2.2: collections of them are undelimited (the
    PARRAY/PSEQUENCE rules of §7.4.3.5), unlike collections of enums and
    bitmasks."""
    return primitive(t) and t[0] not in ('enum', 'bits')


class Wire:
    def __init__(self, version):
        self.v = version
        self.data = bytearray()
        self.origin = 0

    def align(self, n):
        n = min(n, 8 if self.v == 1 else 4)
        self.data += b'\0' * (-(len(self.data) - self.origin) % n)

    def u(self, x, n):
        self.align(n)
        self.data += x.to_bytes(n, 'little')

    def patch(self, offset, x):
        self.data[offset:offset + 4] = x.to_bytes(4, 'little')

    def dheader(self, body):
        self.align(4)
        offset = len(self.data)
        self.u(0, 4)
        body()
        self.patch(offset, len(self.data) - offset - 4)

    def framed(self, elem, body):
        """XCDR2 delimits collections of non-primitive elements (§7.4.3.5.2)."""
        if self.v == 2 and not plain(elem):
            self.dheader(body)
        else:
            body()

    def parameter(self, id, mu, body):
        """An XCDR1 parameter, extended header, with its own alignment origin."""
        self.align(4)
        self.u(FLAG_MU | PID_EXTENDED, 2)
        self.u(8, 2)
        self.u((mu << 30) | id, 4)
        offset = len(self.data)
        self.u(0, 4)
        origin, start = self.origin, len(self.data)
        self.origin = start
        body()
        self.patch(offset, len(self.data) - start)
        self.origin = origin

    def put(self, t, x):
        if isinstance(t, Struct):
            return self.struct(t, x)
        if isinstance(t, Union):
            return self.union(t, x)
        kind = t[0]
        if kind == 'i32':
            self.align(4)
            self.data += struct.pack('<i', x)
        elif kind in ('u8', 'bits'):
            self.u(x, 1)
        elif kind == 'enum':
            self.u(x, 4)
        elif kind == 'f64':
            self.align(8)
            self.data += struct.pack('<d', x)
        elif kind == 'str':
            raw = x.encode() + b'\0'
            self.u(len(raw), 4)
            self.data += raw
        elif kind == 'seq':
            self.framed(t[1], lambda: (self.u(len(x), 4), [self.put(t[1], e) for e in x]))
        elif kind == 'arr':
            self.framed(t[1], lambda: [self.put(t[1], e) for e in x])
        elif kind == 'map':
            def body():
                self.u(len(x), 4)
                for k, e in x.items():
                    self.put(t[1], k)
                    self.put(t[2], e)
            self.framed(t[2] if plain(t[1]) else t[1], body)

    def lc(self, t):
        """XCDR2 EMHEADER length codes: primitives by size, else a NEXTINT."""
        if primitive(t):
            return {'u8': 0, 'bits': 0, 'i32': 2, 'enum': 2, 'f64': 3}[t[0]]
        return None

    def mutable(self, members):
        """`members`: (id, must_understand, type, value), present ones only."""
        if self.v == 2:
            def body():
                for id, mu, t, x in members:
                    lc = self.lc(t)
                    if lc is not None:
                        self.u((mu << 31) | (lc << 28) | id, 4)
                        self.put(t, x)
                    else:
                        self.u((mu << 31) | (4 << 28) | id, 4)
                        nextint = len(self.data)
                        self.u(0, 4)
                        self.put(t, x)
                        self.patch(nextint, len(self.data) - nextint - 4)
            return self.dheader(body)
        for id, mu, t, x in members:
            self.parameter(id, mu, lambda: self.put(t, x))
        self.align(4)
        self.u(FLAG_MU | PID_LIST_END, 2)
        self.u(0, 2)

    def struct(self, s, x):
        if s.ext == 'mutable':
            return self.mutable([(m.id, m.mu, m.t, x[m.name]) for m in s.members if x[m.name] is not None])

        def body():
            for m in s.members:
                v = x[m.name]
                if not m.optional:
                    self.put(m.t, v)
                elif self.v == 2:
                    self.u(v is not None, 1)
                    if v is not None:
                        self.put(m.t, v)
                else:
                    self.parameter(m.id, False, lambda: v is not None and self.put(m.t, v))
        if s.ext == 'appendable' and self.v == 2:
            self.dheader(body)
        else:
            body()

    def union(self, u, x):
        disc, arm = x
        id, t = u.arms.get(disc) or getattr(u, 'default_arm', (None, None))
        if u.ext == 'mutable':
            return self.mutable([(0, True, I32, disc)] + ([(id, False, t, arm)] if t else []))

        def body():
            self.put(I32, disc)
            if t:
                self.put(t, arm)
        if u.ext == 'appendable' and self.v == 2:
            self.dheader(body)
        else:
            body()


def encode(name, given, version, pad=0):
    s = T[name]
    w = Wire(version)
    w.put(s, value(s, given))
    kind = {('final', 1): 0, ('appendable', 1): 0, ('mutable', 1): 2,
            ('final', 2): 6, ('appendable', 2): 8, ('mutable', 2): 10}[(s.ext, version)] + 1
    return (kind.to_bytes(2, 'big') + bytes([0, pad]) + w.data + bytes(pad)).hex()


# ── Rows: case version writer reader input expected|ERR ───────────────────────

rows = []


def case(name, versions, writer, given, reader, expected):
    for v in versions:
        exp = 'ERR' if expected is None else encode(reader, expected, v)
        rows.append(f'{name} {v} {writer} {reader} {encode(writer, given, v)} {exp}')


V12, V2 = (1, 2), (2,)
app1, app2 = {'a': 7}, {'a': 7, 'b': 8}
case('app_extra', V12, 'App2', app2, 'App1', app1)
case('app_missing', V12, 'App1', app1, 'App3', app1)
# Nested appendable structs are delimited in XCDR2 only.
case('nested_extra', V2, 'HoldApp2', {'x': app2, 'tail': 99}, 'HoldApp1', {'x': app1, 'tail': 99})
case('nested_missing', V2, 'HoldApp1', {'x': app1, 'tail': 99}, 'HoldApp3', {'x': app1, 'tail': 99})
case('final_nested_extra', V2, 'FHoldApp2', {'x': app2, 'tail': 99}, 'FHoldApp1', {'x': app1, 'tail': 99})
case('final_nested_missing', V2, 'FHoldApp1', {'x': app1, 'tail': 99}, 'FHoldApp3', {'x': app1, 'tail': 99})
pairs = [{'a': 1, 'b': 2}, {'a': 3, 'b': 4}]
ones = [{'a': 1}, {'a': 3}]
case('seq_extra', V2, 'SeqApp2', {'v': pairs, 'tail': 99}, 'SeqApp1', {'v': ones, 'tail': 99})
case('seq_missing', V2, 'SeqApp1', {'v': ones, 'tail': 99}, 'SeqApp3', {'v': ones, 'tail': 99})
case('array_extra', V2, 'ArrApp2', {'v': pairs, 'tail': 99}, 'ArrApp1', {'v': ones, 'tail': 99})
case('array_missing', V2, 'ArrApp1', {'v': ones, 'tail': 99}, 'ArrApp3', {'v': ones, 'tail': 99})
case('map_extra', V2, 'MapApp2', {'m': {1: pairs[0]}, 'tail': 99}, 'MapApp1', {'m': {1: ones[0]}, 'tail': 99})
case('map_missing', V2, 'MapApp1', {'m': {1: ones[0]}, 'tail': 99}, 'MapApp3', {'m': {1: ones[0]}, 'tail': 99})
case('default_missing', V12, 'App1', app1, 'AppD', app1)
case('nested_default_missing', V12, 'App1', app1, 'AppN', app1)
case('optional_and_enum_array_missing', V12, 'App1', app1, 'AppE', app1)
case('mutable_extra', V12, 'MutW', {'a': 7, 'extra': 'hello', 'tail': 99}, 'MutR', {'a': 7, 'tail': 99})
mut = {'a': 7, 'tail': 99}
case('mutable_missing', V12, 'MutWlite', mut, 'MutR2', mut)
case('mutable_default_missing', V12, 'MutWlite', mut, 'MutRD', mut)
case('mutable_nested_default_missing', V12, 'MutWlite', mut, 'MutN', mut)
case('mutable_optional_and_enum_array_missing', V12, 'MutWlite', mut, 'MutE', mut)
case('mutable_must_understand', V12, 'MutWmu', {'a': 7, 'mu': 5, 'tail': 99}, 'MutR', None)
case('mutable_nested_extra', V12, 'MHold2', {'x': app2, 'tail': 99}, 'MHold1', {'x': app1, 'tail': 99})
case('mutable_nested_missing', V12, 'MHold1', {'x': app1, 'tail': 99}, 'MHold3', {'x': app1, 'tail': 99})
case('derived_extra', V12, 'App5', dict(a=7, d=8, b=9, c=10, e=11), 'DerA', dict(a=7, d=8, b=9, c=10))
case('derived_missing', V12, 'App1', app1, 'DerA', app1)
case('mutable_derived_extra', V12, 'MutW', {'a': 7, 'extra': 'hello', 'tail': 99}, 'MDer', mut)
case('union_known_case', V2, 'UnW', {'u': (2, 'hi'), 'tail': 99}, 'UnR', {'u': (2, 'hi'), 'tail': 99})
case('union_unknown_case', V2, 'UnW', {'u': (3, 2.5), 'tail': 99}, 'UnR', {'u': (3, None), 'tail': 99})
case('union_default_arm', V2, 'UnW', {'u': (3, 2.5), 'tail': 99}, 'UnDR', {'u': (3, 2.5), 'tail': 99})
case('mutable_union_unknown_case', V12, 'MUnW', {'u': (3, 2.5), 'tail': 99}, 'MUnR', {'u': (3, None), 'tail': 99})
for v in V12:
    pad = {'a': 7, 'o': 1}
    # Three bytes of padding, counted by the options, are not data.
    rows.append(f'padding_final {v} PadW PadW {encode("PadW", pad, v, 3)} {encode("PadW", pad, v)}')
    rows.append(f'padding_missing {v} PadAW PadAR {encode("PadAW", pad, v, 3)} {encode("PadAR", pad, v)}')
    # The options claim padding a payload that ends unaligned can't have.
    unpadded = bytearray.fromhex(encode('PadAW', pad, v))
    unpadded[3] = 3
    rows.append(f'padding_claimed {v} PadAW PadAR {unpadded.hex()} {encode("PadAR", pad, v)}')
# Values the reader can't construct (Table 18) reject the sample; bitmask
# bits it doesn't name are dropped.
en = {'k': 1, 'ks': [0, 1], 'kseq': [1, 0], 'tail': 99}
case('enum_known', V12, 'EnW', en, 'EnR', en)
case('enum_unknown', V12, 'EnW', {**en, 'k': 2}, 'EnR', None)
case('enum_array_unknown', V12, 'EnW', {**en, 'ks': [1, 2]}, 'EnR', None)
case('enum_sequence_unknown', V12, 'EnW', {**en, 'kseq': [2]}, 'EnR', None)
case('bitmask_unknown_bits', V12, 'BmW', {'m': 7, 'ms': [5, 4], 'mseq': [6], 'tail': 99},
     'BmR', {'m': 3, 'ms': [1, 0], 'mseq': [2], 'tail': 99})
case('union_enum_discriminator_known', V12, 'UnKW', {'u': (0, 5), 'tail': 99}, 'UnKR', {'u': (0, 5), 'tail': 99})
case('union_enum_discriminator_unknown', V12, 'UnKW', {'u': (2, 5), 'tail': 99}, 'UnKR', None)
st = {'s': 'abcd', 'ss': ['ab'], 'sa': ['a', 'bcd'], 'tail': 99}
case('string_bound_kept', V12, 'StrW', st, 'StrR', st)
case('string_over_bound', V12, 'StrW', {**st, 's': 'abcde'}, 'StrR', None)
case('sequence_string_over_bound', V12, 'StrW', {**st, 'ss': ['ab', 'abcde']}, 'StrR', None)
case('array_string_over_bound', V12, 'StrW', {**st, 'sa': ['a', 'abcde']}, 'StrR', None)
case('union_string_arm_kept', V12, 'UnSW', {'u': (1, 'abcd'), 'tail': 99}, 'UnSR', {'u': (1, 'abcd'), 'tail': 99})
case('union_string_arm_over_bound', V12, 'UnSW', {'u': (1, 'abcde'), 'tail': 99}, 'UnSR', None)
# @try_construct (Table 11): each row puts one member past what the reader
# can construct; the rest of the sample, the tail included, reads as written.
tc = {'t': 'abcd', 'd': 'ok', 'o': 'ab', 'qt': [1, 2], 'qd': [3], 'qst': ['a'], 'qs': ['ab'], 'qk': [0, 1],
      'qn': [{'a': 'x', 'b': 4}], 'mt': {1: 10}, 'mv': {1: 'ab'}, 'k': 0, 'n': {'a': 'y', 'b': 5}, 'tail': 99}
in_default = {'a': '', 'b': 3}
for name, given, expected in [
    ('kept', {}, {}),
    ('string_trim', {'t': 'abcdef'}, {'t': 'abcd'}),
    # Trimming to four bytes would split the two-byte character.
    ('string_trim_utf8', {'t': 'abc\u00e9'}, {'t': 'abc'}),
    ('string_default', {'d': 'abc'}, {'d': 'hi'}),
    ('optional_default', {'o': 'abc'}, {'o': None}),
    ('sequence_trim', {'qt': [1, 2, 3]}, {'qt': [1, 2]}),
    ('sequence_default', {'qd': [1, 2, 3]}, {'qd': []}),
    ('sequence_trim_framed', {'qst': ['a', 'b', 'c']}, {'qst': ['a']}),
    ('element_trim', {'qs': ['abc', 'd']}, {'qs': ['ab', 'd']}),
    ('element_enum_default', {'qk': [2, 0]}, {'qk': [1, 0]}),
    ('element_struct_default', {'qn': [{'a': 'abc', 'b': 4}, {'a': 'x', 'b': 5}]}, {'qn': [in_default, {'a': 'x', 'b': 5}]}),
    ('map_trim', {'mt': {1: 10, 2: 20}}, {'mt': {1: 10}}),
    ('map_value_default', {'mv': {1: 'abc', 2: 'x'}}, {'mv': {1: '', 2: 'x'}}),
    ('enum_default', {'k': 2}, {'k': 1}),
    ('struct_default', {'n': {'a': 'abc', 'b': 4}}, {'n': in_default}),
]:
    case('try_construct_' + name, V12, 'TcW', {**tc, **given}, 'TcR', {**tc, **expected})
case('try_construct_map_key_kept', V12, 'MapKeyW', {'m': {1: 1}, 'tail': 99}, 'MapKeyR', {'m': {1: 1}, 'tail': 99})
case('try_construct_map_key', V12, 'MapKeyW', {'m': {2: 1}, 'tail': 99}, 'MapKeyR', None)
# The discriminator takes its default, K1, whose arm reads the writer's arm.
case('try_construct_discriminator_default', V12, 'UnKW', {'u': (2, 5), 'tail': 99}, 'UnTcR', {'u': (1, 5), 'tail': 99})
# The arm takes its default whole: each element the enum's default literal.
case('try_construct_union_arm_array_default', V12, 'UnAW', {'u': (1, [2, 0]), 'tail': 99}, 'UnAR', {'u': (1, [1, 1]), 'tail': 99})
case('try_construct_union_arm_trim', V12, 'UnSW', {'u': (1, 'abcdef'), 'tail': 99}, 'UnSTR', {'u': (1, 'abcd'), 'tail': 99})
more = {'mt': {1: {'a': 'x', 'b': 4}}, 'qq': [[1]], 'ka': [0, 1], 'ts': 'abcd', 'u': (0, 5), 'mu': (0, 5), 'fu': (0, 5), 'tail': 99}
for name, given, expected in [
    ('kept', {}, {}),
    ('map_trim_struct', {'mt': {1: {'a': 'x', 'b': 4}, 2: {'a': 'y', 'b': 5}}}, {'mt': {1: {'a': 'x', 'b': 4}}}),
    ('element_sequence_default', {'qq': [[1, 2], [3]]}, {'qq': [[], [3]]}),
    # The array takes its default whole: each element the default literal.
    ('array_default', {'ka': [2, 0]}, {'ka': [1, 1]}),
    ('typedef_trim', {'ts': 'abcdef'}, {'ts': 'abcd'}),
    ('mutable_discriminator_default', {'mu': (2, 5)}, {'mu': (1, 5)}),
    ('final_discriminator_default', {'fu': (2, 5)}, {'fu': (1, 5)}),
]:
    case('try_construct_more_' + name, V12, 'TcMoreW', {**more, **given}, 'TcMoreR', {**more, **expected})
case('try_construct_mutable_default', V12, 'MutTcW', {'s': 'abc', 'o': 'ab', 'tail': 99}, 'MutTcR', {'s': '', 'o': 'ab', 'tail': 99})
# A mutable optional member is present once its parameter arrives; the
# fallback makes it absent again.
case('try_construct_mutable_optional_default', V12, 'MutTcW', {'s': 'ab', 'o': 'abc', 'tail': 99}, 'MutTcR', {'s': 'ab', 'o': None, 'tail': 99})
Path(__file__).with_name('vectors.txt').write_text('\n'.join(rows) + '\n')
