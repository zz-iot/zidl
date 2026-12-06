/* Hand-written native backing for test/integration/python/rich.idl. */
#include "rich.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct Rich_Session_s {
    char *name;
    int32_t threads;
    Rich_Mode mode;
    uint8_t *token;
    uint32_t token_len;
    Rich_DataListener listener;
    int has_listener;
    int destroyed;
};

static int32_t g_active_sessions = 0;

static char *dup_str(const char *s) {
    if (!s) return NULL;
    size_t n = strlen(s);
    char *out = (char *)malloc(n + 1);
    if (out) memcpy(out, s, n + 1);
    return out;
}

static uint16_t *dup_wstr(const uint16_t *s) {
    if (!s) return NULL;
    size_t n = 0;
    while (s[n] != 0) n++;
    uint16_t *out = (uint16_t *)malloc((n + 1) * sizeof(uint16_t));
    if (out) memcpy(out, s, (n + 1) * sizeof(uint16_t));
    return out;
}

static void store_cfg(struct Rich_Session_s *s, const Rich_Config *cfg) {
    free(s->name);
    s->name = dup_str(cfg && cfg->name ? cfg->name : "");
    s->threads = cfg ? cfg->threads : 0;
    s->mode = cfg ? cfg->run_mode : Rich_Mode_MODE_IDLE;
    free(s->token);
    s->token = NULL;
    s->token_len = 0;
    if (cfg && cfg->token._buffer && cfg->token._length > 0) {
        s->token = (uint8_t *)malloc(cfg->token._length);
        if (s->token) {
            memcpy(s->token, cfg->token._buffer, cfg->token._length);
            s->token_len = cfg->token._length;
        }
    }
}

Rich_Session Rich_Session_create(const Rich_Config *cfg) {
    struct Rich_Session_s *s = (struct Rich_Session_s *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    store_cfg(s, cfg);
    g_active_sessions++;
    return s;
}

int32_t Rich_Session_active_count(void) {
    return g_active_sessions;
}

Rich_ReturnCode_t Rich_Session_destroy(Rich_Session self) {
    if (!self || self->destroyed) return Rich_RC_ALREADY_DELETED;
    self->destroyed = 1;
    g_active_sessions--;
    if (self->has_listener && self->listener.release_listener_data) {
        self->listener.release_listener_data(self->listener.listener_data);
    }
    free(self->name);
    free(self->token);
    free(self);
    return Rich_RC_OK;
}

void Rich_Session_release(Rich_Session self) {
    (void)Rich_Session_destroy(self);
}

Rich_ReturnCode_t Rich_Session_get_config(Rich_Session self, Rich_Config *cfg) {
    if (!self || !cfg) return 1;
    cfg->name = dup_str(self->name ? self->name : "");
    cfg->threads = self->threads;
    cfg->run_mode = self->mode;
    cfg->token._length = self->token_len;
    cfg->token._maximum = self->token_len;
    cfg->token._release = true;
    if (self->token_len > 0) {
        cfg->token._buffer = (uint8_t *)malloc(self->token_len);
        memcpy(cfg->token._buffer, self->token, self->token_len);
    } else {
        cfg->token._buffer = NULL;
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_set_config(Rich_Session self, const Rich_Config *cfg) {
    if (!self || !cfg) return 1;
    store_cfg(self, cfg);
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_echo_strings(Rich_Session self, const Rich_StringSeq *inp, Rich_StringSeq *outp) {
    (void)self;
    if (!inp || !outp) return 1;
    uint32_t n = inp->_length;
    outp->_length = n;
    outp->_maximum = n;
    outp->_release = true;
    outp->_buffer = n ? (char **)malloc(n * sizeof(char *)) : NULL;
    for (uint32_t i = 0; i < n; i++) {
        const char *src = inp->_buffer[n - 1 - i];
        outp->_buffer[i] = dup_str(src ? src : "");
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_double_longs(Rich_Session self, Rich_LongSeq *vals) {
    (void)self;
    if (!vals) return 1;
    for (uint32_t i = 0; i < vals->_length; i++) {
        vals->_buffer[i] *= 2;
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_bump(Rich_Session self, int32_t *counter, char **label) {
    (void)self;
    if (!counter || !label) return 1;
    *counter += 10;
    char buf[64];
    snprintf(buf, sizeof(buf), "count=%d", (int)*counter);
    *label = dup_str(buf);
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_roundtrip_extra(Rich_Session self, const Rich_Extra *inp, Rich_Extra *outp) {
    (void)self;
    if (!inp || !outp) return 1;
    outp->ch = inp->ch;
    outp->wch = inp->wch;
    outp->wmsg = dup_wstr(inp->wmsg);
    for (int r = 0; r < 2; r++) {
        for (int c = 0; c < 2; c++) {
            outp->matrix[r][c] = inp->matrix[r][c] + 1;
        }
    }
    for (int r = 0; r < 3; r++) {
        for (int c = 0; c < 2; c++) {
            outp->nested_mat[r][c] = inp->nested_mat[r][c] * 10;
        }
    }
    memcpy(outp->raw4, inp->raw4, 4);
    outp->perm_flags = inp->perm_flags;
    outp->_present = 0;
    if (Rich_Extra_has_opt_num(inp)) {
        Rich_Extra_set_opt_num(outp, inp->opt_num * 3);
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_check_scalars(
    Rich_Session self,
    uint8_t o,
    int16_t s,
    uint32_t ul,
    int64_t ll,
    uint64_t ull,
    char c,
    uint16_t wc,
    Rich_Flags fl
) {
    (void)self;
    if (o != 255 || s != -32768 || ul != 4000000000U || ll != -9000000000000LL ||
        ull != 18000000000000000000ULL || (unsigned char)c != 0xe9 || wc != 0x03A9 ||
        fl != (Rich_Flags_FLAG_A | Rich_Flags_FLAG_B)) {
        return 1;
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_clone_out(Rich_Session self, Rich_Session *cloned) {
    if (!self || !cloned) return 1;
    Rich_Config cfg = {0};
    cfg.name = self->name;
    cfg.threads = self->threads;
    cfg.run_mode = self->mode;
    cfg.token._buffer = self->token;
    cfg.token._length = self->token_len;
    cfg.token._maximum = self->token_len;
    *cloned = Rich_Session_create(&cfg);
    return *cloned ? Rich_RC_OK : 1;
}

Rich_ReturnCode_t Rich_Session_swap_inout(Rich_Session self, Rich_Session *other) {
    if (!self || !other || !*other) return 1;
    /* Swap the `threads` count and return `self` back via the inout parameter. */
    int32_t tmp = self->threads;
    self->threads = (*other)->threads;
    (*other)->threads = tmp;
    *other = self;
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_set_data_listener(Rich_Session self, const Rich_DataListener *listener) {
    if (!self) return 1;
    if (self->has_listener && self->listener.release_listener_data) {
        self->listener.release_listener_data(self->listener.listener_data);
    }
    if (listener) {
        self->listener = *listener;
        self->has_listener = 1;
    } else {
        memset(&self->listener, 0, sizeof(self->listener));
        self->has_listener = 0;
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_emit_data(Rich_Session self, const Rich_LongSeq *vals) {
    if (!self || !vals) return 1;
    if (self->has_listener && self->listener.on_longs) {
        Rich_Config cfg = {0};
        cfg.name = self->name ? self->name : "";
        cfg.threads = self->threads;
        cfg.run_mode = self->mode;
        cfg.token._buffer = self->token;
        cfg.token._length = self->token_len;
        cfg.token._maximum = self->token_len;
        self->listener.on_longs(vals, &cfg, self->listener.listener_data);
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_fail_cleanup_test(Rich_Session self, const Rich_Config *cfg, uint8_t o) {
    (void)self;
    (void)cfg;
    (void)o;
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_echo_nested_octets(Rich_Session self, const Rich_OctetSeqSeq *inp, Rich_OctetSeqSeq *outp) {
    (void)self;
    if (!inp || !outp) return 1;
    uint32_t n = inp->_length;
    outp->_length = n;
    outp->_maximum = n;
    outp->_release = n > 0;
    outp->_buffer = n ? (Rich_OctetSeq *)calloc(n, sizeof(Rich_OctetSeq)) : NULL;
    if (n && !outp->_buffer) return 1;
    for (uint32_t i = 0; i < n; i++) {
        const Rich_OctetSeq *src = &inp->_buffer[i];
        Rich_OctetSeq *dst = &outp->_buffer[i];
        uint32_t m = src->_length;
        dst->_length = m;
        dst->_maximum = m;
        dst->_release = m > 0;
        dst->_buffer = m ? (uint8_t *)malloc(m) : NULL;
        if (m && !dst->_buffer) return 1;
        for (uint32_t j = 0; j < m; j++) {
            dst->_buffer[j] = (uint8_t)(src->_buffer[j] ^ 0xFFu);
        }
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_reverse_nested_octets(Rich_Session self, Rich_OctetSeqSeq *vals) {
    (void)self;
    if (!vals) return 1;
    uint32_t n = vals->_length;
    for (uint32_t i = 0; i < n / 2; i++) {
        Rich_OctetSeq tmp = vals->_buffer[i];
        vals->_buffer[i] = vals->_buffer[n - 1 - i];
        vals->_buffer[n - 1 - i] = tmp;
    }
    for (uint32_t i = 0; i < n; i++) {
        Rich_OctetSeq *inner = &vals->_buffer[i];
        uint32_t m = inner->_length;
        for (uint32_t j = 0; j < m / 2; j++) {
            uint8_t tmp = inner->_buffer[j];
            inner->_buffer[j] = inner->_buffer[m - 1 - j];
            inner->_buffer[m - 1 - j] = tmp;
        }
    }
    return Rich_RC_OK;
}

Rich_ReturnCode_t Rich_Session_sum_pair(Rich_Session self, const Rich_ScalarPair *p, int32_t *total) {
    (void)self;
    if (!p || !total) return 1;
    *total = p->a + p->b;
    return Rich_RC_OK;
}
