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
