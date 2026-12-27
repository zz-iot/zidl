/* Hands MirrorsTest.java the provider's Echo handle, which no generated
 * operation returns, and its allocator check. */
#include <jni.h>
#include <stdbool.h>
#include <stdint.h>

extern void *test_mirrors_echo(void);
extern bool test_mirrors_allocator_is_clean(void);

JNIEXPORT jlong JNICALL Java_MirrorsTest_echoHandle(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return (jlong)(intptr_t)test_mirrors_echo();
}

JNIEXPORT jboolean JNICALL Java_MirrorsTest_allocatorIsClean(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return test_mirrors_allocator_is_clean() ? JNI_TRUE : JNI_FALSE;
}
