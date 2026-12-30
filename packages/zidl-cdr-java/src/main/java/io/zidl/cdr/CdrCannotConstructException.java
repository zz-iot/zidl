package io.zidl.cdr;

/**
 * Decoding found valid data the reader's type can't hold: over a bound, or an
 * enumerator its enum doesn't name (XTypes 1.3 Table 18).
 * {@code @try_construct(USE_DEFAULT)} contains it; malformed data still fails.
 */
public class CdrCannotConstructException extends IllegalArgumentException {
    private static final long serialVersionUID = 1L;

    public CdrCannotConstructException(String message) {
        super(message);
    }
}
