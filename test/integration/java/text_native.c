/* Hand-written native backing for test/integration/java/text.idl. */
#include "text.h"

#include <jni.h>
#include <stdarg.h>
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

/* Calls that reached the provider. */
static int g_calls;

static void copy_names(const Strings_NameSeq *in, Strings_NameSeq *out) {
    out->_buffer = in->_length > 0 ? malloc(in->_length * sizeof(*out->_buffer)) : NULL;
    out->_length = out->_maximum = in->_length;
    out->_release = in->_length > 0;
    for (uint32_t i = 0; i < in->_length; i++) out->_buffer[i] = copy(in->_buffer[i]);
}

static void copy_note(const Strings_Note *in, Strings_Note *out) {
    out->title = copy(in->title);
    copy_names(&in->tags, &out->tags);
}

static void copy_notes(const Strings_NoteSeq *in, Strings_NoteSeq *out) {
    out->_buffer = in->_length > 0 ? malloc(in->_length * sizeof(*out->_buffer)) : NULL;
    out->_length = out->_maximum = in->_length;
    out->_release = in->_length > 0;
    for (uint32_t i = 0; i < in->_length; i++) copy_note(&in->_buffer[i], &out->_buffer[i]);
}

char *Strings_Echo_get_caption(Strings_Echo self) {
    (void)self;
    g_calls++;
    return g_caption;
}

void Strings_Echo_set_caption(Strings_Echo self, char *value) {
    (void)self;
    g_calls++;
    free(g_caption);
    g_caption = value != NULL ? copy(value) : NULL;
}

char *Strings_Echo_to_hex(Strings_Echo self, const char *text) {
    (void)self;
    g_calls++;
    if (text == NULL) return NULL;
    reset();
    append_hex(text);
    return g_result;
}

char *Strings_Echo_from_hex(Strings_Echo self, const char *hex) {
    (void)self;
    g_calls++;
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
    g_calls++;
    reset();
    append_hex(n->title);
    for (uint32_t i = 0; i < n->tags._length; i++) append_hex(n->tags._buffer[i]);
    return g_result;
}

void Strings_Echo_copy_note(Strings_Echo self, const Strings_Note *n, Strings_Note *out) {
    (void)self;
    g_calls++;
    copy_note(n, out);
}

char *Strings_Echo_names_hex(Strings_Echo self, const Strings_NameSeq *names) {
    (void)self;
    g_calls++;
    reset();
    for (uint32_t i = 0; i < names->_length; i++) append_hex(names->_buffer[i]);
    return g_result;
}

void Strings_Echo_copy_names(Strings_Echo self, const Strings_NameSeq *names, Strings_NameSeq *out) {
    (void)self;
    g_calls++;
    Strings_NameSeq_free(out);
    copy_names(names, out);
}

void Strings_Echo_copy_book(Strings_Echo self, const Strings_Book *b, Strings_Book *out) {
    (void)self;
    g_calls++;
    copy_note(&b->cover, &out->cover);
    copy_notes(&b->pages, &out->pages);
    out->summary = copy(b->summary);
}

void Strings_Echo_copy_notes(Strings_Echo self, const Strings_NoteSeq *notes, Strings_NoteSeq *out) {
    (void)self;
    g_calls++;
    Strings_NoteSeq_free(out);
    copy_notes(notes, out);
}

char *Strings_Echo_mixed_hex(Strings_Echo self, const char *head, const Strings_Note *n, const Strings_NameSeq *list,
                             const char *tail, Strings_NameSeq *out) {
    (void)self;
    g_calls++;
    reset();
    append_hex(head);
    append_hex(n->title);
    for (uint32_t i = 0; i < n->tags._length; i++) append_hex(n->tags._buffer[i]);
    for (uint32_t i = 0; i < list->_length; i++) append_hex(list->_buffer[i]);
    append_hex(tail);
    Strings_NameSeq_free(out);
    copy_names(list, out);
    return g_result;
}

void Strings_Echo_call_listener(Strings_Echo self, const Strings_NoteListener *listener, const char *text) {
    (void)self;
    g_calls++;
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

/* Failure injection: until nStopFailing, the `g_fail_at`-th conversion of a
 * string in either direction runs out of memory, and JNI calls made with that
 * exception pending are counted. The VM's table serves everything else. */
static const struct JNINativeInterface_ *g_vm;
static struct JNINativeInterface_ g_injected;
static int g_conversions, g_fail_at, g_bad_calls;

static void no_pending(JNIEnv *env) {
    if (g_vm->ExceptionCheck(env)) g_bad_calls++;
}

static int fail_conversion(JNIEnv *env) {
    no_pending(env);
    if (++g_conversions != g_fail_at) return 0;
    jclass cls = g_vm->FindClass(env, "java/lang/OutOfMemoryError");
    g_vm->ThrowNew(env, cls, "injected");
    g_vm->DeleteLocalRef(env, cls);
    return 1;
}

static const jchar *JNICALL get_string_chars(JNIEnv *env, jstring s, jboolean *is_copy) {
    return fail_conversion(env) ? NULL : g_vm->GetStringChars(env, s, is_copy);
}

static jstring JNICALL new_string(JNIEnv *env, const jchar *s, jsize len) {
    return fail_conversion(env) ? NULL : g_vm->NewString(env, s, len);
}

static jclass JNICALL find_class(JNIEnv *env, const char *name) {
    no_pending(env);
    return g_vm->FindClass(env, name);
}

static jclass JNICALL get_object_class(JNIEnv *env, jobject obj) {
    no_pending(env);
    return g_vm->GetObjectClass(env, obj);
}

static jmethodID JNICALL get_method_id(JNIEnv *env, jclass cls, const char *name, const char *sig) {
    no_pending(env);
    return g_vm->GetMethodID(env, cls, name, sig);
}

#define CHECKED_CALL(type, ret, fn) \
    static type JNICALL checked_##fn(JNIEnv *env, jobject obj, jmethodID mid, ...) { \
        no_pending(env); \
        va_list args; \
        va_start(args, mid); \
        ret g_vm->fn##V(env, obj, mid, args); \
        va_end(args); \
        CHECKED_RETURN_##fn \
    }
#define CHECKED_RETURN_CallObjectMethod return r;
#define CHECKED_RETURN_CallBooleanMethod return r;
#define CHECKED_RETURN_CallIntMethod return r;
#define CHECKED_RETURN_CallVoidMethod
CHECKED_CALL(jobject, jobject r =, CallObjectMethod)
CHECKED_CALL(jboolean, jboolean r =, CallBooleanMethod)
CHECKED_CALL(jint, jint r =, CallIntMethod)
CHECKED_CALL(void, , CallVoidMethod)

JNIEXPORT void JNICALL Java_TextTest_nFailConversion(JNIEnv *env, jclass cls, jint at) {
    (void)cls;
    g_vm = *env;
    g_injected = *g_vm;
    g_injected.GetStringChars = get_string_chars;
    g_injected.NewString = new_string;
    g_injected.FindClass = find_class;
    g_injected.GetObjectClass = get_object_class;
    g_injected.GetMethodID = get_method_id;
    g_injected.CallObjectMethod = checked_CallObjectMethod;
    g_injected.CallBooleanMethod = checked_CallBooleanMethod;
    g_injected.CallIntMethod = checked_CallIntMethod;
    g_injected.CallVoidMethod = checked_CallVoidMethod;
    g_conversions = g_bad_calls = g_calls = 0;
    g_fail_at = at;
    *env = &g_injected;
}

/* {JNI calls made with an exception pending, calls that reached the provider}. */
JNIEXPORT jintArray JNICALL Java_TextTest_nStopFailing(JNIEnv *env, jclass cls) {
    (void)cls;
    *env = g_vm;
    jint result[2] = { g_bad_calls, g_calls };
    jintArray a = (*env)->NewIntArray(env, 2);
    (*env)->SetIntArrayRegion(env, a, 0, 2, result);
    return a;
}
