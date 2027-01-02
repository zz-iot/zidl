/* Hands IfacesTest.java the provider's Registry handle, which no generated
 * operation returns, its nil count and its allocator check. */
#include <jni.h>
#include <stdbool.h>
#include <stdint.h>

extern void *test_ifaces_registry(void);
extern uint32_t test_ifaces_nils_seen(void);
extern bool test_ifaces_allocator_is_clean(void);
extern void test_ifaces_count_c_allocations(void);

/* IfacesTest calls this first: from here on, the bridge's C values are
 * counted (it is built with --java-jni-cdr-allocator). */
JNIEXPORT jlong JNICALL Java_IfacesTest_registryHandle(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    test_ifaces_count_c_allocations();
    return (jlong)(intptr_t)test_ifaces_registry();
}

JNIEXPORT jint JNICALL Java_IfacesTest_nilsSeen(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return (jint)test_ifaces_nils_seen();
}

JNIEXPORT jboolean JNICALL Java_IfacesTest_allocatorIsClean(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return test_ifaces_allocator_is_clean() ? JNI_TRUE : JNI_FALSE;
}
