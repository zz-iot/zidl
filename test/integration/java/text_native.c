/* Hand-written native backing for test/integration/java/text.idl. */
#include "text.h"

#include <jni.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char *g_result;
static size_t g_len;
static char *g_caption;

static void reset(void) {
    free(g_result);
    g_result = calloc(1, 1);
    g_len = 0;
}

static void append_hex(const char *s) {
    size_t n = strlen(s);
    g_result = realloc(g_result, g_len + 2 * n + 2);
    if (g_len > 0) g_result[g_len++] = ',';
    g_result[g_len] = '\0';
    for (size_t i = 0; i < n; i++, g_len += 2)
        snprintf(g_result + g_len, 3, "%02x", (unsigned char)s[i]);
}

static char *copy(const char *s) {
    size_t n = strlen(s) + 1;
    return memcpy(malloc(n), s, n);
}

static void copy_names(const Strings_NameSeq *in, Strings_NameSeq *out) {
    out->_buffer = in->_length > 0 ? malloc(in->_length * sizeof(*out->_buffer)) : NULL;
    out->_length = out->_maximum = in->_length;
    out->_release = in->_length > 0;
    for (uint32_t i = 0; i < in->_length; i++) out->_buffer[i] = copy(in->_buffer[i]);
}

char *Strings_Echo_get_caption(Strings_Echo self) {
    (void)self;
    return g_caption;
}

void Strings_Echo_set_caption(Strings_Echo self, char *value) {
    (void)self;
    free(g_caption);
    g_caption = value != NULL ? copy(value) : NULL;
}

char *Strings_Echo_to_hex(Strings_Echo self, const char *text) {
    (void)self;
    if (text == NULL) return NULL;
    reset();
    append_hex(text);
    return g_result;
}

char *Strings_Echo_from_hex(Strings_Echo self, const char *hex) {
    (void)self;
    reset();
    size_t n = strlen(hex) / 2;
    g_result = realloc(g_result, n + 1);
    for (size_t i = 0; i < n; i++) {
        char byte[3] = { hex[2 * i], hex[2 * i + 1], '\0' };
        g_result[i] = (char)strtoul(byte, NULL, 16);
    }
    g_result[n] = '\0';
    return g_result;
}

char *Strings_Echo_note_hex(Strings_Echo self, const Strings_Note *n) {
    (void)self;
    reset();
    append_hex(n->title);
    for (uint32_t i = 0; i < n->tags._length; i++) append_hex(n->tags._buffer[i]);
    return g_result;
}

void Strings_Echo_copy_note(Strings_Echo self, const Strings_Note *n, Strings_Note *out) {
    (void)self;
    out->title = copy(n->title);
    copy_names(&n->tags, &out->tags);
}

char *Strings_Echo_names_hex(Strings_Echo self, const Strings_NameSeq *names) {
    (void)self;
    reset();
    for (uint32_t i = 0; i < names->_length; i++) append_hex(names->_buffer[i]);
    return g_result;
}

void Strings_Echo_copy_names(Strings_Echo self, const Strings_NameSeq *names, Strings_NameSeq *out) {
    (void)self;
    Strings_NameSeq_free(out);
    copy_names(names, out);
}

void Strings_Echo_call_listener(Strings_Echo self, const Strings_NoteListener *listener, const char *text) {
    (void)self;
    listener->on_text(text, listener->listener_data);
    listener->release_listener_data(listener->listener_data);
}

void Strings_Echo_deinit(void *ptr) { (void)ptr; }

JNIEXPORT jlong JNICALL Java_TextTest_nGetEcho(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    static int echo;
    return (jlong)(intptr_t)&echo;
}
