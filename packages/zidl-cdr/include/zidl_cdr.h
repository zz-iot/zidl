/**
 * zidl-cdr — C99 API for the canonical native CDR codec.
 *
 * Implements OMG XCDR1 and XCDR2 for DDS CDR serialization. Building the
 * native archive requires Zig; applications can consume its public headers
 * and prebuilt archive with their supported C/C++ toolchain.
 *
 * Key properties shared with the native Zig API:
 *   - CDR alignment is from the start of the CDR payload (after the 4-byte
 *     encapsulation header).  ZidlCdrWriter.pos resets to 0 after
 *     zidl_cdr_write_encap().
 *   - XCDR1: natural alignment up to 8 bytes (IDL §9.3.1).
 *   - XCDR2: natural alignment capped at 4 bytes (XTypes §7.4.1).
 *   - Output defaults to little-endian; writers and readers support both byte orders.
 *   - C ABI/native adapter agreement and independent wire vectors are tested.
 *
 * ## Error codes
 *   ZIDL_CDR_OK          ( 0) — success
 *   ZIDL_CDR_OVERFLOW   (-1) — buffer full (fixed mode) or allocation failed
 *   ZIDL_CDR_TRUNCATED  (-2) — reader hit end of data before read completed
 *   ZIDL_CDR_INVALID    (-3) — bad encap ID, invalid bool byte, etc.
 *   ZIDL_CDR_CANNOT_CONSTRUCT (-4) — valid data the reader's type can't hold:
 *                          over a bound, or an enumerator it doesn't name
 *                          (XTypes 1.3 Table 18); @try_construct contains it
 */
#ifndef ZIDL_CDR_H
#define ZIDL_CDR_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include "zidl_allocator.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ── Error codes ─────────────────────────────────────────────────────────── */

#define ZIDL_CDR_OK          0
#define ZIDL_CDR_OVERFLOW  (-1)
#define ZIDL_CDR_TRUNCATED (-2)
#define ZIDL_CDR_INVALID   (-3)
#define ZIDL_CDR_CANNOT_CONSTRUCT (-4)

/* `@try_construct(TRIM)` (XTypes 1.3 Table 11): the length of `s`, of `len`
 * bytes, cut to at most `bound` before a UTF-8 character it would split. */
static inline uint32_t zidl_cdr_trim_utf8(const char *s, uint32_t len, uint32_t bound) {
    if (len <= bound) return len;
    while (bound > 0 && (((unsigned char)s[bound]) & 0xc0u) == 0x80u) bound--;
    return bound;
}

/* The length of `s`, of `len` UTF-16 units, cut to at most `bound` before a
 * surrogate pair it would split. */
static inline uint32_t zidl_cdr_trim_utf16(const uint16_t *s, uint32_t len, uint32_t bound) {
    if (len <= bound) return len;
    if (bound > 0 && (s[bound] & 0xfc00u) == 0xdc00u && (s[bound - 1] & 0xfc00u) == 0xd800u) bound--;
    return bound;
}

/* ── XCDR version ────────────────────────────────────────────────────────── */

#define ZIDL_XCDR1   1
#define ZIDL_XCDR2   2
#define ZIDL_PL_CDR  3  /**< XCDR1 ParameterList (PL_CDR) framing */

/* ── Byte order ──────────────────────────────────────────────────────────── */

#define ZIDL_CDR_LE 0
#define ZIDL_CDR_BE 1

/* ── Encapsulation identifiers (written big-endian in bytes [0..1]) ──────── */

/** CDR1 LE → header 0x00 0x01 0x00 0x00 */
#define ZIDL_ENCAP_CDR1_LE    0x0001u
/** CDR1 BE → header 0x00 0x00 0x00 0x00 */
#define ZIDL_ENCAP_CDR1_BE    0x0000u
/** CDR2 LE → header 0x00 0x07 0x00 0x00 (confirmed Cyclone DDS 11.0.1) */
#define ZIDL_ENCAP_CDR2_LE    0x0007u
/** CDR2 BE → header 0x00 0x06 0x00 0x00 */
#define ZIDL_ENCAP_CDR2_BE    0x0006u
/** D_CDR2 LE → header 0x00 0x09 0x00 0x00 (XCDR2, @appendable top-level type) */
#define ZIDL_ENCAP_D_CDR2_LE  0x0009u
/** D_CDR2 BE → header 0x00 0x08 0x00 0x00 */
#define ZIDL_ENCAP_D_CDR2_BE  0x0008u
/** PL_CDR2 LE → header 0x00 0x0b 0x00 0x00 (XCDR2, @mutable top-level type) */
#define ZIDL_ENCAP_PL_CDR2_LE 0x000bu
/** PL_CDR2 BE → header 0x00 0x0a 0x00 0x00 */
#define ZIDL_ENCAP_PL_CDR2_BE 0x000au
/** PL_CDR LE → header 0x00 0x03 0x00 0x00 (RTPS §10.2) */
#define ZIDL_ENCAP_PL_CDR_LE  0x0003u
/** PL_CDR BE → header 0x00 0x02 0x00 0x00 */
#define ZIDL_ENCAP_PL_CDR_BE  0x0002u

/** PID_SENTINEL — terminates a PL_CDR ParameterList */
#define ZIDL_CDR_PID_SENTINEL 0x0001u
/** PID_PAD — ignored padding parameter */
#define ZIDL_CDR_PID_PAD      0x0000u

/* ── CDR Writer ──────────────────────────────────────────────────────────── */

/**
 * CDR writer state.
 *
 * Two output modes, neither of which allocates or needs a deinit:
 *   - Fixed: init with zidl_cdr_writer_init_fixed().  Writes into caller-
 *     supplied buf[0..cap]; returns ZIDL_CDR_OVERFLOW if full.
 *   - Counting: init with zidl_cdr_writer_init_counting().  buf == NULL;
 *     every write advances len/pos exactly as it would in fixed mode but
 *     stores nothing.  Run a generated {Type}_serialize() once counting to
 *     get the exact size, then again fixed into a buffer of that size, and
 *     check the two lengths match.  zidl_cdr_serialize_alloc() does all of
 *     that with the registered allocator.
 * A ZidlCdrKeyHash's writer is a third, internal mode: it streams a key
 * holder into the key hash (see zidl_cdr_key_hash_init).
 *
 * Fields (treat as opaque; access only via API functions):
 *   buf  — write buffer; NULL in counting mode
 *   cap  — total buffer capacity in bytes; unused (0) in counting mode
 *   len  — bytes written (includes the 4-byte encap header) — in counting
 *           mode, this is the running total byte count, not a real offset
 *   pos  — CDR payload byte count used for alignment; resets to 0 after
 *           zidl_cdr_write_encap() so alignment is from the start of the
 *           CDR payload (not the start of the buffer)
 */
typedef struct ZidlCdrWriter {
    uint8_t *buf;
    size_t   cap;
    size_t   len;
    size_t   pos;
    int      xcdr_version;
    int      byte_order;
    /** Non-NULL only in a ZidlCdrKeyHash's writer. */
    struct ZidlCdrKeyHash *hash;
} ZidlCdrWriter;

/** Init a fixed-buffer writer. */
void zidl_cdr_writer_init_fixed(ZidlCdrWriter *w, uint8_t *buf, size_t cap, int xcdr_version);
/** Init a counting writer: no buffer, writes only advance len/pos. */
void zidl_cdr_writer_init_counting(ZidlCdrWriter *w, int xcdr_version);
/** Set writer byte order. Defaults to ZIDL_CDR_LE. */
void zidl_cdr_writer_set_byte_order(ZidlCdrWriter *w, int byte_order);
/** Non-zero for a counting writer. */
int  zidl_cdr_writer_is_counting(const ZidlCdrWriter *w);

/** Writes a complete payload, encapsulation header included, for
 * zidl_cdr_serialize_alloc. */
typedef int (*ZidlCdrSerializeFn)(ZidlCdrWriter *w, const void *ctx);
/**
 * Count, allocate exactly with the registered allocator, then write.
 * On success *out holds *out_len bytes; free them with
 * zidl_cdr_free(*out, *out_len); an empty payload gives NULL and 0.  OVERFLOW if the payload grew between the
 * passes or allocation failed, INVALID if it shrank (a sample changed while
 * it was written); nothing is returned on failure.
 */
int zidl_cdr_serialize_alloc(int xcdr_version, int byte_order, ZidlCdrSerializeFn fn,
                             const void *ctx, uint8_t **out, size_t *out_len);

/**
 * Canonical key collections (XCDR2 key holders): a DHEADER cannot be patched
 * into a key hash stream, so the body is counted first.  begin always
 * initializes *counter and returns non-zero when a counting pass is needed
 * (the outer writer is not itself counting); write_size then writes the
 * counted size as the DHEADER (zero when the outer writer is counting).
 */
int  zidl_cdr_begin_key_collection(const ZidlCdrWriter *outer, ZidlCdrWriter *counter);
int  zidl_cdr_write_key_collection_size(ZidlCdrWriter *outer, const ZidlCdrWriter *counter);

/* Encapsulation header ── must be the first call after init */
int zidl_cdr_write_encap(ZidlCdrWriter *w);

/** Top-level type extensibility, for zidl_cdr_write_encap_kind. */
#define ZIDL_EXT_FINAL      0
#define ZIDL_EXT_APPENDABLE 1
#define ZIDL_EXT_MUTABLE    2
/**
 * Like zidl_cdr_write_encap, but for XCDR2 picks the representation id the
 * top-level type's extensibility requires: CDR2 (final), D_CDR2 (appendable)
 * or PL_CDR2 (mutable). Peers may reject a sample whose id
 * doesn't match the topic type. XCDR1 and PL_CDR writers are unchanged.
 */
int zidl_cdr_write_encap_kind(ZidlCdrWriter *w, int extensibility);

/* Primitives */
/**
 * Caller-owned IEEE 754 binary128 encoding in most-significant-byte-first
 * order, independent of the host and the CDR stream byte order.
 */
typedef struct ZidlFloat128 {
    uint8_t bytes[16];
} ZidlFloat128;

/**
 * Binary128 operations use caller-owned storage. A Binary128 output may alias
 * a Binary128 input. Null value/output pointers return ZIDL_CDR_INVALID
 * without writing output. Numerical results use round-to-nearest, ties-to-even
 * where rounding is needed. Domain and range errors produce IEEE results
 * such as NaNs, infinities, subnormals, or signed zero. The API makes no
 * guarantees about floating-point exception flags or NaN payload propagation
 * during arithmetic and format conversions.
 */
int zidl_cdr_f128_from_f32(float value, ZidlFloat128 *out);
int zidl_cdr_f128_from_f64(double value, ZidlFloat128 *out);
int zidl_cdr_f128_to_f32(const ZidlFloat128 *value, float *out);
int zidl_cdr_f128_to_f64(const ZidlFloat128 *value, double *out);

/** Sufficient buffer capacity for zidl_cdr_f128_to_decimal, including NUL. */
#define ZIDL_CDR_F128_DECIMAL_CAPACITY 54
/** Maximum input length in bytes for zidl_cdr_f128_from_decimal. */
#define ZIDL_CDR_F128_DECIMAL_MAX_INPUT_LEN 32768

/**
 * Parse exactly len ASCII bytes. Accepts an optional sign, decimal digits
 * with an optional point (at least one digit), and an optional e/E exponent
 * with signed or unsigned digits. Also accepts signed, case-insensitive
 * inf, infinity, and nan. NaNs become a canonical quiet NaN. Numeric rounding
 * uses round-to-nearest, ties-to-even. Overflow gives signed infinity and
 * underflow yields a subnormal or signed zero. Empty or oversized input,
 * invalid syntax, and null pointers return ZIDL_CDR_INVALID.
 */
int zidl_cdr_f128_from_decimal(const char *text, size_t len, ZidlFloat128 *out);

/**
 * Write locale-independent, NUL-terminated scientific notation that reads
 * back to the same finite binary128 bits, including signed zero. Special
 * values are written as inf, -inf, or nan (NaN sign and payload are lost).
 * Returns ZIDL_CDR_OVERFLOW if capacity is too small, or ZIDL_CDR_INVALID
 * for null pointers. Neither decimal conversion modifies output on error.
 */
int zidl_cdr_f128_to_decimal(const ZidlFloat128 *value, char *buffer, size_t capacity);

int zidl_cdr_f128_add(const ZidlFloat128 *x, const ZidlFloat128 *y, ZidlFloat128 *out);
int zidl_cdr_f128_sub(const ZidlFloat128 *x, const ZidlFloat128 *y, ZidlFloat128 *out);
int zidl_cdr_f128_mul(const ZidlFloat128 *x, const ZidlFloat128 *y, ZidlFloat128 *out);
int zidl_cdr_f128_div(const ZidlFloat128 *x, const ZidlFloat128 *y, ZidlFloat128 *out);
int zidl_cdr_f128_copysign(const ZidlFloat128 *x, const ZidlFloat128 *y, ZidlFloat128 *out);
int zidl_cdr_f128_nextafter(const ZidlFloat128 *x, const ZidlFloat128 *y, ZidlFloat128 *out);
/** Remainder with quotient truncated toward zero, as in C fmod. */
int zidl_cdr_f128_fmod(const ZidlFloat128 *x, const ZidlFloat128 *y, ZidlFloat128 *out);
int zidl_cdr_f128_neg(const ZidlFloat128 *value, ZidlFloat128 *out);
int zidl_cdr_f128_abs(const ZidlFloat128 *value, ZidlFloat128 *out);
int zidl_cdr_f128_sqrt(const ZidlFloat128 *value, ZidlFloat128 *out);
int zidl_cdr_f128_floor(const ZidlFloat128 *value, ZidlFloat128 *out);
int zidl_cdr_f128_ceil(const ZidlFloat128 *value, ZidlFloat128 *out);
int zidl_cdr_f128_trunc(const ZidlFloat128 *value, ZidlFloat128 *out);

/** Compute x*y+z with one rounding. */
int zidl_cdr_f128_fma(const ZidlFloat128 *x, const ZidlFloat128 *y,
                     const ZidlFloat128 *z, ZidlFloat128 *out);
/** Scale by 2^exponent. */
int zidl_cdr_f128_scalbn(const ZidlFloat128 *value, int32_t exponent, ZidlFloat128 *out);
/** Split into a signed significand and power-of-two exponent. For zero,
 * infinity, or NaN, return the input bits and exponent zero. */
int zidl_cdr_f128_frexp(const ZidlFloat128 *value, ZidlFloat128 *significand, int32_t *exponent);

#define ZIDL_F128_ZERO      0
#define ZIDL_F128_SUBNORMAL 1
#define ZIDL_F128_NORMAL    2
#define ZIDL_F128_INFINITE  3
#define ZIDL_F128_NAN       4
int zidl_cdr_f128_classify(const ZidlFloat128 *value, int *out);

#define ZIDL_F128_LESS      (-1)
#define ZIDL_F128_EQUAL     0
#define ZIDL_F128_GREATER   1
#define ZIDL_F128_UNORDERED 2
int zidl_cdr_f128_compare(const ZidlFloat128 *x, const ZidlFloat128 *y, int *out);

int zidl_cdr_write_u8  (ZidlCdrWriter *w, uint8_t   v);
int zidl_cdr_write_i8  (ZidlCdrWriter *w, int8_t    v);
int zidl_cdr_write_bool(ZidlCdrWriter *w, bool      v);
int zidl_cdr_write_char(ZidlCdrWriter *w, char      v);
int zidl_cdr_write_u16 (ZidlCdrWriter *w, uint16_t  v);
int zidl_cdr_write_i16 (ZidlCdrWriter *w, int16_t   v);
int zidl_cdr_write_u32 (ZidlCdrWriter *w, uint32_t  v);
int zidl_cdr_write_i32 (ZidlCdrWriter *w, int32_t   v);
int zidl_cdr_write_f32 (ZidlCdrWriter *w, float     v);
int zidl_cdr_write_u64 (ZidlCdrWriter *w, uint64_t  v);
int zidl_cdr_write_i64 (ZidlCdrWriter *w, int64_t   v);
int zidl_cdr_write_f64 (ZidlCdrWriter *w, double    v);
/** Write all 128 bits in stream byte order, aligned to 8 (XCDR1) or 4 (XCDR2). */
int zidl_cdr_write_f128(ZidlCdrWriter *w, const ZidlFloat128 *v);

/**
 * Write a fixed<digits,scale> value as packed BCD (alignment 1).
 * N = (digits/2)+1 bytes; sign nibble 0xC positive/zero, 0xD negative.
 * digits must be 1..31; scale <= digits. NaN is invalid; overflow saturates.
 * Rounds half away from zero; rounded zero is emitted with a positive sign.
 */
int zidl_cdr_write_fixed(ZidlCdrWriter *w, uint8_t digits, uint8_t scale, double value);

/**
 * CDR string: writes u32 length (byte count + 1 for NUL), then bytes, NUL.
 * len = strlen(s); does not count the NUL terminator.
 */
int zidl_cdr_write_string (ZidlCdrWriter *w, const char     *s, uint32_t len);
/* Write len UTF-16 units as a byte-counted span, without NUL/BOM.
 * Zero length is valid; input need not be terminated. */
int zidl_cdr_write_wstring(ZidlCdrWriter *w, const uint16_t *s, uint32_t len);

/* XCDR2 DHEADER framing */

/** Write a DHEADER with an already-known payload_size. */
int  zidl_cdr_write_dheader       (ZidlCdrWriter *w, uint32_t payload_size);
/** Reserve a DHEADER slot (writes placeholder 0); returns offset. */
int  zidl_cdr_reserve_dheader     (ZidlCdrWriter *w, size_t *out_offset);
/** Patch a DHEADER reserved with zidl_cdr_reserve_dheader(). */
void zidl_cdr_patch_dheader       (ZidlCdrWriter *w, size_t dheader_offset);
/** Checked patch: INVALID for bad offsets, OVERFLOW for payload > UINT32_MAX.
 * No bytes/counters change on failure; counting writers are checked too. */
int zidl_cdr_patch_dheader_checked(ZidlCdrWriter *w, size_t dheader_offset);

/**
 * On XCDR2: reserves a DHEADER and stores offset in *out_offset.
 * On XCDR1: no-op; stores SIZE_MAX in *out_offset.
 */
int  zidl_cdr_reserve_dheader_maybe(ZidlCdrWriter *w, size_t *out_offset);
/** Patch DHEADER at dheader_offset; no-op if dheader_offset == SIZE_MAX. */
void zidl_cdr_patch_dheader_maybe  (ZidlCdrWriter *w, size_t dheader_offset);

/* ── CDR Reader ──────────────────────────────────────────────────────────── */

/**
 * CDR reader state.  Constructed by parsing the 4-byte encapsulation header.
 * Subsequent reads apply alignment padding and byte-swap for big-endian streams.
 */
typedef struct ZidlCdrReader {
    const uint8_t *data;
    size_t         data_len;
    /** Current read position; starts at 4 (past the encap header). */
    size_t         pos;
    int            byte_order;   /**< ZIDL_CDR_LE or ZIDL_CDR_BE */
    int            xcdr_version; /**< ZIDL_XCDR1, ZIDL_XCDR2, or ZIDL_PL_CDR */
    /** Non-zero when stream uses PL_CDR ParameterList framing. */
    int            is_pl_cdr;
} ZidlCdrReader;

/* Scoped optional members for FINAL/APPENDABLE structures. XCDR1 uses an
 * extended parameter header and resets value alignment; XCDR2 uses a bool.
 * End each successful begin, including after a value operation fails.
 * Writer cancel restores alignment without patching an incomplete value. */
typedef struct ZidlCdrOptionalWrite {
    size_t length_offset, value_start, parent_pos;
} ZidlCdrOptionalWrite;
typedef struct ZidlCdrOptionalRead {
    ZidlCdrReader parent;
    size_t end; /* SIZE_MAX for an XCDR2 presence flag */
} ZidlCdrOptionalRead;
int zidl_cdr_begin_optional_write(ZidlCdrWriter *w, uint32_t member_id,
                                bool must_understand, bool present, ZidlCdrOptionalWrite *scope);
int zidl_cdr_end_optional_write(ZidlCdrWriter *w, const ZidlCdrOptionalWrite *scope);
void zidl_cdr_cancel_optional_write(ZidlCdrWriter *w, const ZidlCdrOptionalWrite *scope);
int zidl_cdr_begin_optional_read(ZidlCdrReader *r, uint32_t member_id,
                               ZidlCdrOptionalRead *scope, bool *present);
void zidl_cdr_end_optional_read(ZidlCdrReader *r, const ZidlCdrOptionalRead *scope);

/**
 * Parse the 4-byte CDR encapsulation header and initialize the reader.
 * Returns ZIDL_CDR_INVALID for unknown encapsulation IDs or data shorter
 * than 4 bytes. The data ends before the padding the options count
 * (XTypes 1.3 7.6.3.1.2) when data_len is a multiple of 4.
 */
int zidl_cdr_reader_init(ZidlCdrReader *r, const uint8_t *data, size_t data_len);
/* Bound a stack copy at absolute end, retaining alignment origin 4.
 * TRUNCATED on invalid bounds; out is unchanged on failure. */
int zidl_cdr_reader_limit(const ZidlCdrReader *r, size_t end_pos, ZidlCdrReader *out);

/* Primitives */
int zidl_cdr_read_u8  (ZidlCdrReader *r, uint8_t   *out);
int zidl_cdr_read_i8  (ZidlCdrReader *r, int8_t    *out);
int zidl_cdr_read_bool(ZidlCdrReader *r, bool      *out);
int zidl_cdr_read_char(ZidlCdrReader *r, char      *out);
int zidl_cdr_read_u16 (ZidlCdrReader *r, uint16_t  *out);
int zidl_cdr_read_i16 (ZidlCdrReader *r, int16_t   *out);
int zidl_cdr_read_u32 (ZidlCdrReader *r, uint32_t  *out);
int zidl_cdr_read_i32 (ZidlCdrReader *r, int32_t   *out);
int zidl_cdr_read_f32 (ZidlCdrReader *r, float     *out);
int zidl_cdr_read_u64 (ZidlCdrReader *r, uint64_t  *out);
int zidl_cdr_read_i64 (ZidlCdrReader *r, int64_t   *out);
int zidl_cdr_read_f64 (ZidlCdrReader *r, double    *out);
/** Read all 128 bits into caller storage. Failure leaves *out unchanged. */
int zidl_cdr_read_f128(ZidlCdrReader *r, ZidlFloat128 *out);

/**
 * Read a fixed<digits,scale> value from packed BCD (alignment 1).
 * INVALID on bad parameters, digits, sign (only C/D) or nonzero leading pad.
 * The double mapping is approximate; malformed input leaves *out unchanged.
 */
int zidl_cdr_read_fixed(ZidlCdrReader *r, uint8_t digits, uint8_t scale, double *out);

/* ── Allocator ───────────────────────────────────────────────────────────── */

/**
 * Register a process-wide allocator for every zidl-cdr heap allocation that
 * outlives the call that made it: unbounded string/wstring/sequence decode
 * (this file) and the generated `_free()`/default-value functions the C
 * backend emits for the same fields (`src/backend/c.zig`). Pass NULL to
 * restore the libc malloc/free default (the default if this is never
 * called).
 *
 * Deliberately process-wide, not per-reader: a decoded string/sequence
 * field is freed later, by a generated `_free()` function that has no
 * `ZidlCdrReader` (or any other per-call context) in scope — there is
 * nowhere to remember "which allocator made this" without growing every
 * generated struct with an extra field. A single global, set once at
 * startup, avoids that without changing any generated struct's layout or
 * any `_free()` function's signature. If different topic types genuinely
 * need different allocators, that isn't expressible here — this is a
 * process-wide default, not a per-type or per-call override.
 *
 * Not safe to call concurrently with any decode or free in progress on
 * another thread. Call once at startup, before decoding on any other
 * thread. `allocator` (if non-NULL) must outlive every allocation made
 * through it — in practice, the remaining lifetime of the process, since a
 * later call with a different (or NULL) allocator does not retroactively
 * convert already-allocated blocks to be freed some other way; they still
 * need the allocator that made them, which is always "whichever one is
 * currently registered" for every zidl-cdr-owned allocation.
 */
void zidl_cdr_set_allocator(const ZidlAllocator *allocator);

/**
 * Return the currently registered allocator, or NULL if none is registered
 * (i.e. zidl-cdr is falling back to libc malloc/free). Lets a *different*
 * C-ABI layer with no per-call allocator context of its own (e.g. a
 * generated `_free()` export with no owning-entity parameter) route through
 * the same process-wide choice `zidl_cdr_set_allocator` established, instead
 * of hardcoding a fixed allocator of its own — see
 * zzdds/docs/design/generated-class-lifecycle-design.md for the bug class this
 * closes.
 */
const ZidlAllocator *zidl_cdr_get_allocator(void);

/** Allocate `n` bytes via the registered allocator (malloc if none registered). */
void *zidl_cdr_alloc(size_t n);

/** Free a pointer previously returned by zidl_cdr_alloc, sized `n` bytes. `p` may be NULL. */
void zidl_cdr_free(void *p, size_t n);

/**
 * strdup(), but via the registered allocator. Returns NULL on OOM (same as
 * strdup()). `s` must not be NULL.
 */
char *zidl_cdr_strdup(const char *s);

/**
 * realloc(), but via the registered allocator (falls back to libc realloc if
 * none registered). `ptr` may be NULL (equivalent to a fresh alloc, matching
 * realloc(NULL, n) semantics); `old_len` must be the size `ptr` was last
 * allocated/resized to (0 if `ptr` is NULL). Returns NULL on OOM, in which
 * case `ptr` is left untouched (as with realloc()).
 */
void *zidl_cdr_realloc(void *ptr, size_t old_len, size_t new_len);

/**
 * Free a NUL-terminated string previously allocated by this file's own
 * reads or zidl_cdr_strdup (i.e. anything a generated `_free()` function
 * frees that came from here) via the registered allocator. Reconstructs
 * the original allocation size via strlen(s) + 1. This is exact — not an
 * approximation — for every string this file itself ever allocates:
 * zidl_cdr_read_string rejects (ZIDL_CDR_INVALID) any decoded content
 * containing a NUL byte before the final one, specifically so that
 * strlen(s) can never fall short of the true allocated length here. A
 * size-class or slab allocator would otherwise receive a too-small size on
 * free() for a string with an embedded NUL, misdirecting the block to the
 * wrong pool and corrupting allocator state. `s` may be NULL (no-op).
 */
void zidl_cdr_free_str(char *s);

/**
 * Same as zidl_cdr_free_str, for a NUL-terminated (uint16_t 0) wstring
 * previously allocated by zidl_cdr_read_wstring — which applies the same
 * embedded-NUL-wchar rejection for the same reason. `s` may be NULL (no-op).
 */
void zidl_cdr_free_wstr(uint16_t *s);

/**
 * Zero-copy string read: *out points into the CDR data buffer (no malloc).
 * *out_len = byte count excluding the trailing NUL.
 * Valid as long as the buffer passed to zidl_cdr_reader_init stays alive.
 */
int zidl_cdr_read_string_zerocopy(ZidlCdrReader *r, const char **out, uint32_t *out_len);

/**
 * Allocating string read. Caller must free(*out) via zidl_cdr_free_str(),
 * not free() directly — the registered allocator (see
 * zidl_cdr_set_allocator) may not be libc's.
 *
 * Returns ZIDL_CDR_INVALID if the decoded content contains a NUL byte
 * before the final one. IDL string semantics are C-string-like (implicitly
 * NUL-terminated) already, so such content is malformed, not merely
 * unusual — rejecting it here (rather than silently truncating or
 * accepting it) is also what guarantees zidl_cdr_free_str's strlen(s)+1
 * size reconstruction is always exact for a string this function returns.
 */
int zidl_cdr_read_string (ZidlCdrReader *r, char     **out);

/* Validate/skip an even UTF-16 byte span; interior NUL units are allowed.
 * Truncation consumes only the length prefix. */
int zidl_cdr_skip_wstring(ZidlCdrReader *r);

/* Read UTF-16 with a local NUL sentinel; out_len excludes that sentinel.
 * Rejects interior NUL; release with zidl_cdr_free_wstr, never free. */
int zidl_cdr_read_wstring(ZidlCdrReader *r, uint16_t **out, uint32_t *out_len);

/* XCDR2 framing */
int zidl_cdr_read_dheader         (ZidlCdrReader *r, uint32_t *out);
/** On XCDR2: reads and discards the DHEADER.  On XCDR1: no-op. */
int zidl_cdr_skip_dheader_if_xcdr2(ZidlCdrReader *r);

/** Decoded EMHEADER for one @mutable type member. */
typedef struct ZidlEmHeader {
    uint32_t member_id;
    bool     must_understand;
    /** Raw length code (0–7): 0→1B, 1→2B, 2→4B, 3→8B, 4–7→NEXTINT-encoded. */
    uint8_t  lc;
    /**
     * Byte count of this member's payload, counted from where
     * zidl_cdr_read_emheader leaves the reader (the start of the value).
     * Always set: LC=0→1, LC=1→2, LC=2→4, LC=3→8, LC=4→NEXTINT (consumed),
     * LC=5→4+NEXTINT, LC=6→4+4×NEXTINT, LC=7→4+8×NEXTINT. For LC 5–7 the
     * NEXTINT is the value's own first word and is not consumed.
     */
    uint32_t payload_bytes;
} ZidlEmHeader;

int zidl_cdr_read_emheader(ZidlCdrReader *r, ZidlEmHeader *out);
/* Return the aligned absolute member end, validating this reader's bound.
 * Does not advance or confine values; use reader_limit for member windows. */
int zidl_cdr_emheader_end(const ZidlCdrReader *r, const ZidlEmHeader *emh, size_t *out_end_pos);

/* XCDR2 EMHEADER write support (for @mutable types) */

/**
 * Write a fixed-size EMHEADER for a member with payload 1, 2, 4, or 8 bytes
 * (LC 0–3).  No NEXTINT is written.  lc must be 0, 1, 2, or 3.
 */
int zidl_cdr_write_emheader(ZidlCdrWriter *w, uint32_t member_id,
                             bool must_understand, uint8_t lc);

/**
 * Reserve an EMHEADER + NEXTINT placeholder (LC=4) for a variable-length member.
 * Stores the offset of the NEXTINT word in *out_nextint_offset.
 * After writing the member payload, call zidl_cdr_patch_emheader().
 */
int zidl_cdr_reserve_emheader(ZidlCdrWriter *w, uint32_t member_id,
                               bool must_understand, size_t *out_nextint_offset);

/**
 * Patch the NEXTINT written by zidl_cdr_reserve_emheader() with the actual
 * payload byte count.  payload_start is w->len immediately after the NEXTINT
 * was written (i.e. the offset of the first payload byte in the buffer).
 */
void zidl_cdr_patch_emheader(ZidlCdrWriter *w, size_t nextint_offset,
                              size_t payload_start);
/** Checked EMHEADER patch; payload_start must immediately follow NEXTINT. */
int zidl_cdr_patch_emheader_checked(ZidlCdrWriter *w, size_t nextint_offset, size_t payload_start);

/* XCDR2 @mutable reader helpers */

/**
 * Read the DHEADER for a @mutable type and store the absolute end position
 * of the mutable payload in *out_end_pos (XCDR2 only).  Generated code
 * uses zidl_cdr_begin_mutable_read and zidl_cdr_next_member_read instead.
 */
int  zidl_cdr_read_mutable_dheader(ZidlCdrReader *r, size_t *out_end_pos);

/** True while there are more EMHEADER-framed members to consume. */
bool zidl_cdr_mutable_has_more(const ZidlCdrReader *r, size_t end_pos);

/**
 * Skip the payload of an unknown EMHEADER member.
 * For LC < 4: aligns to the primitive size then skips payload_bytes bytes.
 * For LC >= 4: skips payload_bytes bytes directly.
 */
int  zidl_cdr_skip_emheader_payload(ZidlCdrReader *r, const ZidlEmHeader *emh);

/* @mutable structs and unions in either version. XCDR2 frames them with a
 * DHEADER and an EMHEADER per member. XCDR1 writes each member as a parameter
 * (extended header, exact length, its own alignment origin) and ends the list
 * with PID_LIST_END (XTypes 1.3 §7.4.1.2). Readers also accept short headers,
 * padded lengths and PID_IGNORE; report an unknown must_understand member as
 * ZIDL_CDR_INVALID. */
int zidl_cdr_begin_mutable_write(ZidlCdrWriter *w, size_t *frame);
int zidl_cdr_end_mutable_write(ZidlCdrWriter *w, size_t frame);
typedef struct ZidlCdrMemberWrite {
    uint32_t kind;
    ZidlCdrOptionalWrite scope;
} ZidlCdrMemberWrite;
/* lc 0–3 is the XCDR2 length code of a 1-, 2-, 4- or 8-byte value; pass 4
 * for any other value. End each successful begin after the member's value. */
int zidl_cdr_begin_member_write(ZidlCdrWriter *w, uint32_t member_id, bool must_understand,
                                uint8_t lc, ZidlCdrMemberWrite *member);
int zidl_cdr_end_member_write(ZidlCdrWriter *w, const ZidlCdrMemberWrite *member);

/* The list's end: confine the reader to it with reader_limit. */
int zidl_cdr_begin_mutable_read(ZidlCdrReader *r, size_t *list_end);
typedef struct ZidlCdrMemberRead {
    uint32_t member_id;
    bool must_understand;
    const uint8_t *parent_data;
    size_t parent_len, end;
} ZidlCdrMemberRead;
/* Sets *more and, for a member, confines the reader to its value; call
 * zidl_cdr_end_member_read after it, read or not, to move to the next. */
int zidl_cdr_next_member_read(ZidlCdrReader *r, size_t list_end, ZidlCdrMemberRead *member, bool *more);
void zidl_cdr_end_member_read(ZidlCdrReader *r, const ZidlCdrMemberRead *member);
/* Whether the current member's value was read to its end (an XCDR1 length
 * may include up to 3 bytes of padding). */
bool zidl_cdr_member_read_complete(const ZidlCdrReader *r);
int zidl_cdr_skip_mutable(ZidlCdrReader *r);

/** Bulk primitive array bodies (no length prefix or framing).
 * The untyped functions accept widths 1, 2, 4 or 8. Host element width
 * and bit representation must match the wire primitive. The cursor supplies alignment and byte order.
 * Use the checked bool functions for boolean values. Storage must not overlap.
 *
 * A zero count is a no-op for a valid width. NULL values with a nonzero
 * count return INVALID except on a counting writer. Size overflow or an
 * undersized fixed output returns OVERFLOW; a short input or unrepresentable
 * input size returns TRUNCATED. Invalid widths and bool encodings return
 * INVALID. Failures leave cursors and destinations unchanged.
 * Write padding is zeroed; read padding is consumed without validation.
 */
#define ZIDL_CDR_HAS_PRIMITIVE_ARRAYS 1
int zidl_cdr_write_primitives(ZidlCdrWriter *w, const void *values, size_t count, size_t elem_size);
int zidl_cdr_read_primitives(ZidlCdrReader *r, void *values, size_t count, size_t elem_size);
int zidl_cdr_write_bool_array(ZidlCdrWriter *w, const bool *values, size_t count);
int zidl_cdr_read_bool_array(ZidlCdrReader *r, bool *values, size_t count);

/** Binary128 array bodies follow the bulk contract above, with typed
 * 16-byte elements in the canonical ZidlFloat128 byte order. */
#define ZIDL_CDR_HAS_F128_ARRAYS 1
int zidl_cdr_write_f128_array(ZidlCdrWriter *w, const ZidlFloat128 *values, size_t count);
int zidl_cdr_read_f128_array(ZidlCdrReader *r, ZidlFloat128 *values, size_t count);

static inline int zidl_cdr_write_u8_array(ZidlCdrWriter *w, const uint8_t *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_u8_array(ZidlCdrReader *r, uint8_t *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_i8_array(ZidlCdrWriter *w, const int8_t *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_i8_array(ZidlCdrReader *r, int8_t *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_u16_array(ZidlCdrWriter *w, const uint16_t *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_u16_array(ZidlCdrReader *r, uint16_t *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_i16_array(ZidlCdrWriter *w, const int16_t *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_i16_array(ZidlCdrReader *r, int16_t *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_u32_array(ZidlCdrWriter *w, const uint32_t *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_u32_array(ZidlCdrReader *r, uint32_t *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_i32_array(ZidlCdrWriter *w, const int32_t *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_i32_array(ZidlCdrReader *r, int32_t *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_u64_array(ZidlCdrWriter *w, const uint64_t *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_u64_array(ZidlCdrReader *r, uint64_t *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_i64_array(ZidlCdrWriter *w, const int64_t *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_i64_array(ZidlCdrReader *r, int64_t *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_f32_array(ZidlCdrWriter *w, const float *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_f32_array(ZidlCdrReader *r, float *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}
static inline int zidl_cdr_write_f64_array(ZidlCdrWriter *w, const double *values, size_t count) {
    return zidl_cdr_write_primitives(w, values, count, sizeof(*values));
}
static inline int zidl_cdr_read_f64_array(ZidlCdrReader *r, double *values, size_t count) {
    return zidl_cdr_read_primitives(r, values, count, sizeof(*values));
}

/** Zero-copy views of bulk primitive bodies (docs/design/bulk-cdr-zero-copy.md).
 * A view points at the elements' wire bytes in the reader's buffer, in the
 * stream's byte order, and is valid while that buffer is. CDR aligns elements
 * relative to the payload, not to memory, so a view promises no memory
 * alignment: use the elements in place through ZIDL_CDR_VIEW_AS, which checks,
 * and otherwise copy them with zidl_cdr_view_copy. Octets always qualify.
 *
 * Typed access in place also needs storage the language lets you read as the
 * element type: the reader's buffer must be allocated storage with no declared
 * type (malloc, mmap, shared memory, a loaned sample), not, say, a declared
 * `uint8_t bytes[N]`, and in C++ the element type must be implicit-lifetime.
 * For any other buffer, use zidl_cdr_view_copy or memcpy from `data`. Octets
 * may be read in place from any buffer.
 */
#define ZIDL_CDR_HAS_PRIMITIVE_VIEWS 1
typedef struct ZidlCdrPrimitivesView {
    const uint8_t *data;  /**< first element's wire bytes; NULL iff count == 0 */
    size_t count;
    size_t elem_size;     /**< 1, 2, 4 or 8 */
    bool   swapped;       /**< wire byte order differs from the host's */
} ZidlCdrPrimitivesView;

/** Consumes `count` elements of `elem_size` bytes as zidl_cdr_read_primitives
 * does (alignment, bounds and errors; reader and view unchanged on failure),
 * but sets `*out` to point at them instead of copying them. A NULL `out` is
 * INVALID. */
int zidl_cdr_read_primitives_view(ZidlCdrReader *r, size_t count, size_t elem_size, ZidlCdrPrimitivesView *out);

/** Copies a view's elements into `dest` (count * elem_size bytes, not
 * overlapping the view) as host values, swapping them if needed. It does not
 * touch the reader. INVALID for another elem_size or a NULL view, data or
 * dest; a count of 0 copies nothing. */
int zidl_cdr_view_copy(const ZidlCdrPrimitivesView *v, void *dest);

/** The view's elements as host values in place: its `data` when they are
 * `elem_size` bytes, unswapped and aligned to `align` in memory; otherwise
 * NULL, also for an empty view, and the caller copies them. */
static inline const void *zidl_cdr_view_native(const ZidlCdrPrimitivesView *v, size_t elem_size, size_t align) {
    if (!v || !v->data || v->swapped || v->elem_size != elem_size) return NULL;
    if (align > 1 && ((uintptr_t)v->data % align) != 0) return NULL;
    return v->data;
}
#if defined(__cplusplus)
#define ZIDL_CDR_VIEW_AS(v, T) \
    (static_cast<const T *>(zidl_cdr_view_native((v), sizeof(T), alignof(T))))
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
#define ZIDL_CDR_VIEW_AS(v, T) \
    ((const T *)zidl_cdr_view_native((v), sizeof(T), _Alignof(T)))
#else /* C99: a primitive's alignment never exceeds its size */
#define ZIDL_CDR_VIEW_AS(v, T) \
    ((const T *)zidl_cdr_view_native((v), sizeof(T), sizeof(T)))
#endif

/** Zero-copy reservations of bulk primitive bodies
 * (docs/design/bulk-cdr-zero-copy.md). A reservation pads and advances the
 * writer as zidl_cdr_write_primitives would, but leaves the elements for the
 * caller to fill in place. It records an offset into the writer's buffer:
 *
 *   ZidlCdrReservation res;
 *   if ((rc = zidl_cdr_reserve_primitives(w, n, 4, &res))) return rc;
 *   float *f = zidl_cdr_reservation_data(w, &res);   (NULL when counting)
 *   if (f) { ...fill all n with host values, memcpy if unaligned... }
 *   zidl_cdr_commit_primitives(w, &res);
 *
 * The elements are not initialized, not even zeroed: fill every one, or
 * leftover memory goes onto the wire. Like a view's, the data promises no
 * memory alignment, and typed stores need allocated storage (see the views
 * above): a fixed writer over a declared array is filled with memcpy. Commit
 * once filled, always, even where it does nothing.
 */
#define ZIDL_CDR_HAS_PRIMITIVE_RESERVATIONS 1
typedef struct ZidlCdrReservation {
    size_t offset;     /**< first element's offset in the writer's buffer */
    size_t count;
    size_t elem_size;  /**< 1, 2, 4 or 8 */
    bool   swap;       /**< writer byte order differs from the host's: commit swaps */
    bool   committed;  /**< set by zidl_cdr_commit_primitives */
} ZidlCdrReservation;

/** Reserves `count` elements of `elem_size` bytes, padding zeroed, with
 * zidl_cdr_write_primitives' errors: INVALID for another width or a NULL
 * `out`, OVERFLOW when a fixed writer has no room or the size overflows.
 * All-or-nothing: on failure the writer and `*out` are unchanged. A counting
 * writer counts the elements; a count of 0 reserves nothing. A key hash
 * writer has nothing to fill in place: INVALID. */
int zidl_cdr_reserve_primitives(ZidlCdrWriter *w, size_t count, size_t elem_size, ZidlCdrReservation *out);

/** Where to fill `res`: NULL for a counting writer, a count of 0, or a
 * reservation not within what `w` has written. A fixed writer's buffer
 * never moves. */
static inline void *zidl_cdr_reservation_data(const ZidlCdrWriter *w, const ZidlCdrReservation *res) {
    if (!w || !res || !w->buf || res->count == 0 || res->elem_size == 0) return NULL;
    if (res->offset > w->len || res->count > (w->len - res->offset) / res->elem_size) return NULL;
    return w->buf + res->offset;
}

/** Puts `res`'s filled elements in the writer's byte order, in place, and
 * marks it committed. Required before the buffer is used. A no-op without
 * `swap`, for a counting writer or a count of 0, and for a reservation
 * already committed, so a repeated call cannot swap the bytes back. INVALID
 * for a NULL writer or reservation, another width, or a reservation not
 * within what the writer has written. */
int zidl_cdr_commit_primitives(ZidlCdrWriter *w, ZidlCdrReservation *res);

/* Utility */
size_t zidl_cdr_remaining(const ZidlCdrReader *r);
int    zidl_cdr_skip      (ZidlCdrReader *r, size_t n);

/**
 * Skip `count` fixed-size primitive elements of `elem_wire_size` bytes each
 * (a `sequence<primitive>` body or a primitive array) -- aligns to the
 * element boundary, then advances the cursor by `count * elem_wire_size` in
 * one step. `elem_wire_size` must be 1/2/4/8/16. The caller has already consumed
 * any length prefix.
 */
int    zidl_cdr_skip_primitives(ZidlCdrReader *r, uint32_t count, size_t elem_wire_size);

/**
 * Read a primitive sequence's length and check it before allocating its
 * elements: against `bound` (0: unbounded), then that `*count` elements of
 * `elem_wire_size` bytes (1/2/4/8/16), aligned as the cursor aligns them, fit
 * in the input left -- so `*count * elem_wire_size` fits in `size_t` too.
 * On success it consumes only the length, leaving the reader at the
 * elements' padding for zidl_cdr_read_primitives (or an element loop), and
 * sets `*count`. On failure the reader and `*count` are unchanged: INVALID
 * for another width, a count over the bound or a NULL `count`; TRUNCATED if
 * the length or the elements do not fit. A bad width is reported before
 * anything is read, a count over the bound before its elements are checked.
 */
#define ZIDL_CDR_HAS_READ_SEQUENCE_COUNT 1
int    zidl_cdr_read_sequence_count(ZidlCdrReader *r, size_t elem_wire_size, uint32_t bound, uint32_t *count);

/**
 * Seek to an absolute position in the reader buffer.
 * Used by generated PL_CDR deserializers to advance to PlParam.end_pos
 * after processing (or skipping) a parameter value.
 * Returns ZIDL_CDR_TRUNCATED if abs_pos > data_len.
 */
int zidl_cdr_seek_to(ZidlCdrReader *r, size_t abs_pos);

/* ── Key hash helpers ───────────────────────────────────────────────────── */

/** MD5 digest helper used for RTPS key hashes. */
void zidl_md5(const uint8_t *data, size_t len, uint8_t out[16]);

/** Type-aware canonical hash: force_md5 is true when the key-holder type's
 * maximum encoded size exceeds 16 bytes (including unbounded types). */
void zidl_cdr_compute_key_hash_for_type(const uint8_t *key, size_t len, bool force_md5, uint8_t out[16]);

/**
 * Streaming key hash: serialize a key holder into `writer` (PLAIN_CDR2
 * big-endian) and the bytes go straight into the hash, without a buffer.
 * The writer points back at its ZidlCdrKeyHash, so do not copy one after
 * init.  Patches, in-place reservations and PL framing return INVALID.
 */
typedef struct ZidlCdrKeyHash {
    ZidlCdrWriter writer;
    uint64_t      state[20];
} ZidlCdrKeyHash;
void zidl_cdr_key_hash_init(ZidlCdrKeyHash *h);
/** The same result as zidl_cdr_compute_key_hash_for_type on the bytes. */
void zidl_cdr_key_hash_finish(ZidlCdrKeyHash *h, bool force_md5, uint8_t out[16]);
/** Canonical UTF-16 value: byte length, no terminator. Writer order applies. */
int zidl_cdr_write_key_wstring(ZidlCdrWriter *w, const uint16_t *value, uint32_t len);
/** Begin the same value when a language adapter writes code units itself. */
int zidl_cdr_write_key_wstring_length(ZidlCdrWriter *w, uint32_t len);

/** Compatibility helper: chooses from the current byte length, without schema
 * information. Regenerated codecs use the type-aware helper above. */
void zidl_cdr_compute_key_hash(const uint8_t *serialized_key, size_t len, uint8_t out[16]);

/* ── PL_CDR (ParameterList CDR) writer ──────────────────────────────────── */

/**
 * Handle returned by zidl_cdr_pl_reserve_param().
 * Pass to zidl_cdr_pl_patch_param() after writing the member value.
 */
typedef struct ZidlPlParamHandle {
    size_t len_offset;       /**< Byte offset of the u16 length field in buf */
    size_t buf_value_start;  /**< Byte offset of the first value byte in buf */
} ZidlPlParamHandle;

/**
 * Write PL_CDR_LE encapsulation header [0x00 0x03 0x00 0x00].
 * Must be called first; resets w->pos to 0.
 * xcdr_version must be ZIDL_PL_CDR (set by zidl_cdr_writer_init).
 */
int zidl_cdr_pl_write_encap(ZidlCdrWriter *w);

/**
 * Write (pid, 0) placeholder header and return a handle.
 * Write the member value after this call, then call zidl_cdr_pl_patch_param().
 */
int zidl_cdr_pl_reserve_param(ZidlCdrWriter *w, uint16_t pid,
                               ZidlPlParamHandle *out_handle);

/**
 * Pad the current value to a 4-byte boundary and patch the length field.
 */
int zidl_cdr_pl_patch_param(ZidlCdrWriter *w, ZidlPlParamHandle handle);

/**
 * Write PID_SENTINEL (0x0001, 0x0000) to terminate the parameter list.
 */
int zidl_cdr_pl_write_sentinel(ZidlCdrWriter *w);

/* ── PL_CDR reader ───────────────────────────────────────────────────────── */

/**
 * Decoded PL_CDR parameter header.
 */
typedef struct ZidlPlParam {
    uint16_t pid;        /**< Parameter ID (full 16-bit value; mask 0x3FFF for member ID) */
    uint16_t byte_len;   /**< Raw value byte count from the length field */
    size_t   end_pos;    /**< Absolute reader pos after value + padding (seekTo target) */
} ZidlPlParam;

/**
 * Read one PL_CDR parameter header.
 *
 * Returns ZIDL_CDR_OK and sets *out on success.
 * Sets out->pid = ZIDL_CDR_PID_SENTINEL (0x0001) when the sentinel is reached.
 * The caller should stop the loop when out->pid == ZIDL_CDR_PID_SENTINEL.
 * Returns ZIDL_CDR_TRUNCATED if the buffer is exhausted before the sentinel.
 */
int zidl_cdr_pl_read_param(ZidlCdrReader *r, ZidlPlParam *out);

/**
 * Transcode UTF-16 code units into UTF-8 bytes in `dst[0..dst_cap]`.
 * Returns ZIDL_CDR_OK on success, ZIDL_CDR_OVERFLOW if `dst_cap` is too small,
 * or ZIDL_CDR_INVALID on an unpaired surrogate or null required pointer.
 */
static inline int zidl_cdr_utf16_to_utf8(
    const uint16_t *src, size_t src_units,
    uint8_t *dst, size_t dst_cap, size_t *out_len)
{
    size_t pos = 0;
    size_t i = 0;
    if (!out_len || (src_units > 0 && !src)) return ZIDL_CDR_INVALID;
    while (i < src_units) {
        uint32_t cp = (uint32_t)src[i++];
        if (cp >= 0xD800u && cp <= 0xDBFFu) {
            uint32_t low;
            if (i >= src_units) return ZIDL_CDR_INVALID;
            low = (uint32_t)src[i++];
            if (low < 0xDC00u || low > 0xDFFFu) return ZIDL_CDR_INVALID;
            cp = 0x10000u + (((cp - 0xD800u) << 10) | (low - 0xDC00u));
        } else if (cp >= 0xDC00u && cp <= 0xDFFFu) {
            return ZIDL_CDR_INVALID;
        }
        if (cp < 0x80u) {
            if (pos + 1 > dst_cap) return ZIDL_CDR_OVERFLOW;
            if (!dst) return ZIDL_CDR_INVALID;
            dst[pos++] = (uint8_t)cp;
        } else if (cp < 0x800u) {
            if (pos + 2 > dst_cap) return ZIDL_CDR_OVERFLOW;
            if (!dst) return ZIDL_CDR_INVALID;
            dst[pos++] = (uint8_t)(0xC0u | (cp >> 6));
            dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else if (cp < 0x10000u) {
            if (pos + 3 > dst_cap) return ZIDL_CDR_OVERFLOW;
            if (!dst) return ZIDL_CDR_INVALID;
            dst[pos++] = (uint8_t)(0xE0u | (cp >> 12));
            dst[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else {
            if (pos + 4 > dst_cap) return ZIDL_CDR_OVERFLOW;
            if (!dst) return ZIDL_CDR_INVALID;
            dst[pos++] = (uint8_t)(0xF0u | (cp >> 18));
            dst[pos++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
            dst[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        }
    }
    *out_len = pos;
    return ZIDL_CDR_OK;
}

#ifdef __cplusplus
}

/**
 * Transcode C++ wchar_t units (UTF-16 code units or 32-bit scalar values)
 * into UTF-8 bytes in `dst[0..dst_cap]`.
 */
static inline int zidl_cdr_wchar_to_utf8(
    const wchar_t *src, size_t src_units,
    uint8_t *dst, size_t dst_cap, size_t *out_len)
{
    size_t pos = 0;
    size_t i = 0;
    if (!out_len || (src_units > 0 && !src)) return ZIDL_CDR_INVALID;
    while (i < src_units) {
        uint32_t cp = static_cast<uint32_t>(src[i++]);
        if (cp > 0xFFFFu) {
            if (cp > 0x10FFFFu) return ZIDL_CDR_INVALID;
        } else if (cp >= 0xD800u && cp <= 0xDBFFu) {
            if (i >= src_units) return ZIDL_CDR_INVALID;
            uint32_t low = static_cast<uint32_t>(src[i++]);
            if (low < 0xDC00u || low > 0xDFFFu) return ZIDL_CDR_INVALID;
            cp = 0x10000u + (((cp - 0xD800u) << 10) | (low - 0xDC00u));
        } else if (cp >= 0xDC00u && cp <= 0xDFFFu) {
            return ZIDL_CDR_INVALID;
        }
        if (cp < 0x80u) {
            if (pos + 1 > dst_cap) return ZIDL_CDR_OVERFLOW;
            if (!dst) return ZIDL_CDR_INVALID;
            dst[pos++] = static_cast<uint8_t>(cp);
        } else if (cp < 0x800u) {
            if (pos + 2 > dst_cap) return ZIDL_CDR_OVERFLOW;
            if (!dst) return ZIDL_CDR_INVALID;
            dst[pos++] = static_cast<uint8_t>(0xC0u | (cp >> 6));
            dst[pos++] = static_cast<uint8_t>(0x80u | (cp & 0x3Fu));
        } else if (cp < 0x10000u) {
            if (pos + 3 > dst_cap) return ZIDL_CDR_OVERFLOW;
            if (!dst) return ZIDL_CDR_INVALID;
            dst[pos++] = static_cast<uint8_t>(0xE0u | (cp >> 12));
            dst[pos++] = static_cast<uint8_t>(0x80u | ((cp >> 6) & 0x3Fu));
            dst[pos++] = static_cast<uint8_t>(0x80u | (cp & 0x3Fu));
        } else {
            if (pos + 4 > dst_cap) return ZIDL_CDR_OVERFLOW;
            if (!dst) return ZIDL_CDR_INVALID;
            dst[pos++] = static_cast<uint8_t>(0xF0u | (cp >> 18));
            dst[pos++] = static_cast<uint8_t>(0x80u | ((cp >> 12) & 0x3Fu));
            dst[pos++] = static_cast<uint8_t>(0x80u | ((cp >> 6) & 0x3Fu));
            dst[pos++] = static_cast<uint8_t>(0x80u | (cp & 0x3Fu));
        }
    }
    *out_len = pos;
    return ZIDL_CDR_OK;
}

/**
 * Bitwise equality on the 16-byte canonical binary128 representation
 * (matching Rust, Python, and Java). Use zidl_cdr_f128_compare() for
 * IEEE 754 numeric ordering (e.g. -0.0 == +0.0, NaN != NaN).
 */
inline constexpr bool operator==(const ZidlFloat128 &a, const ZidlFloat128 &b) noexcept {
    return a.bytes[0] == b.bytes[0] && a.bytes[1] == b.bytes[1] &&
           a.bytes[2] == b.bytes[2] && a.bytes[3] == b.bytes[3] &&
           a.bytes[4] == b.bytes[4] && a.bytes[5] == b.bytes[5] &&
           a.bytes[6] == b.bytes[6] && a.bytes[7] == b.bytes[7] &&
           a.bytes[8] == b.bytes[8] && a.bytes[9] == b.bytes[9] &&
           a.bytes[10] == b.bytes[10] && a.bytes[11] == b.bytes[11] &&
           a.bytes[12] == b.bytes[12] && a.bytes[13] == b.bytes[13] &&
           a.bytes[14] == b.bytes[14] && a.bytes[15] == b.bytes[15];
}

inline constexpr bool operator!=(const ZidlFloat128 &a, const ZidlFloat128 &b) noexcept {
    return !(a == b);
}
#endif
#endif /* ZIDL_CDR_H */
