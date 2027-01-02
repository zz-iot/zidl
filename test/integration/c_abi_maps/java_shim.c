/* Hands MapsTest.java the provider's Echo handle, which no generated
 * operation returns, and its allocator check. */
#include <jni.h>
#include <stdbool.h>
#include <stdint.h>

extern void *test_maps_echo(void);
extern bool test_maps_allocator_is_clean(void);
extern void test_maps_count_c_allocations(void);

/* MapsTest calls this first: from here on, the bridge's C values are
 * counted (it is built with --java-jni-cdr-allocator). */
JNIEXPORT jlong JNICALL Java_MapsTest_echoHandle(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    test_maps_count_c_allocations();
    return (jlong)(intptr_t)test_maps_echo();
}

JNIEXPORT jboolean JNICALL Java_MapsTest_allocatorIsClean(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return test_maps_allocator_is_clean() ? JNI_TRUE : JNI_FALSE;
}
