/* Hands MirrorsTest.java the provider's Echo handle, which no generated
 * operation returns, and its allocator check. */
#include <jni.h>
#include <stdbool.h>
#include <stdint.h>

extern void *test_mirrors_echo(void);
extern bool test_mirrors_allocator_is_clean(void);
extern void test_mirrors_count_c_allocations(void);

/* MirrorsTest calls this first: from here on, the bridge's C values are
 * counted (it is built with --java-jni-cdr-allocator). */
JNIEXPORT jlong JNICALL Java_MirrorsTest_echoHandle(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    test_mirrors_count_c_allocations();
    return (jlong)(intptr_t)test_mirrors_echo();
}

JNIEXPORT jboolean JNICALL Java_MirrorsTest_allocatorIsClean(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return test_mirrors_allocator_is_clean() ? JNI_TRUE : JNI_FALSE;
}
