#include <jni.h>
#include <stdlib.h>
#include <string.h>
#include "platform.h"

extern void sk_command(int64_t id, int64_t token, const void *bytes, int32_t count);
extern void sk_capture(int64_t token, const float *samples);

static JavaVM *vm;
static jclass platform;
static jmethodID open_socket, read_bytes, write_bytes, close_socket, digest, event, play;
static jfieldID address_field, port_field;

struct sk_socket {
    jobject wire;
    char address[80];
    int port;
};

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *javaVM, void *reserved) {
    JNIEnv *env;
    vm = javaVM;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    jclass cls = (*env)->FindClass(env, "com/sipkit/android/Platform");
    if (!cls || !(platform = (*env)->NewGlobalRef(env, cls))) return JNI_ERR;
    if (!(open_socket = (*env)->GetStaticMethodID(env, cls, "connect", "(Ljava/lang/String;IZ)Lcom/sipkit/android/Platform;")) ||
        !(digest = (*env)->GetStaticMethodID(env, cls, "digest", "(Z[B)[B")) ||
        !(event = (*env)->GetStaticMethodID(env, cls, "event", "(J[B)V")) ||
        !(play = (*env)->GetStaticMethodID(env, cls, "play", "(J[F)V")) ||
        !(address_field = (*env)->GetFieldID(env, cls, "address", "Ljava/lang/String;")) ||
        !(port_field = (*env)->GetFieldID(env, cls, "port", "I")) ||
        !(read_bytes = (*env)->GetMethodID(env, cls, "read", "()[B")) ||
        !(write_bytes = (*env)->GetMethodID(env, cls, "write", "([B)V")) ||
        !(close_socket = (*env)->GetMethodID(env, cls, "close", "()V"))) return JNI_ERR;
    return JNI_VERSION_1_6;
}

// Swift dispatch workers are not necessarily Java threads. A local frame bounds
// references even if the calling thread was already attached to the VM.
typedef struct {
    JNIEnv *env;
    int attached;
} Scope;

static int failed(JNIEnv *env) {
    if (!(*env)->ExceptionCheck(env)) return 0;
    (*env)->ExceptionClear(env);
    return 1;
}

static JNIEnv *enter(Scope *scope) {
    scope->attached = (*vm)->GetEnv(vm, (void **)&scope->env, JNI_VERSION_1_6) == JNI_EDETACHED;
    if (scope->attached && (*vm)->AttachCurrentThread(vm, &scope->env, NULL) != JNI_OK) return NULL;
    JNIEnv *env = scope->env;
    if (!env) return NULL;
    if ((*env)->PushLocalFrame(env, 8) < 0) {
        failed(env);
        if (scope->attached) (*vm)->DetachCurrentThread(vm);
        return NULL;
    }
    return env;
}

static void leave(Scope *scope) {
    JNIEnv *env = scope->env;
    failed(env);
    (*env)->PopLocalFrame(env, NULL);
    if (scope->attached) (*vm)->DetachCurrentThread(vm);
}

static jbyteArray bytes(JNIEnv *env, const void *data, int count) {
    jbyteArray array = (*env)->NewByteArray(env, count);
    if (array && count) (*env)->SetByteArrayRegion(env, array, 0, count, data);
    return failed(env) ? NULL : array;
}

sk_socket *sk_connect(const char *host, int port, int udp) {
    Scope scope = {0};
    JNIEnv *env = enter(&scope);
    if (!env) return NULL;
    sk_socket *s = NULL;
    jstring name = (*env)->NewStringUTF(env, host);
    if (!name) goto done;
    jobject wire = (*env)->CallStaticObjectMethod(env, platform, open_socket, name, port, udp);
    if (failed(env) || !wire) goto done;
    jstring address = (*env)->GetObjectField(env, wire, address_field);
    if (!address || (*env)->GetStringUTFLength(env, address) >= sizeof(s->address)) goto cleanup;
    s = calloc(1, sizeof(*s));
    if (!s) goto cleanup;
    (*env)->GetStringUTFRegion(env, address, 0, (*env)->GetStringLength(env, address), s->address);
    s->port = (*env)->GetIntField(env, wire, port_field);
    s->wire = (*env)->NewGlobalRef(env, wire);
    if (s->wire) goto done;
    free(s);
    s = NULL;
cleanup:
    failed(env);
    (*env)->CallVoidMethod(env, wire, close_socket);
done:
    leave(&scope);
    return s;
}

const char *sk_local_address(sk_socket *s) { return s->address; }
int sk_local_port(sk_socket *s) { return s->port; }

int sk_read(sk_socket *s, void *buffer, int capacity) {
    Scope scope = {0};
    JNIEnv *env = enter(&scope);
    if (!env) return -1;
    int count = -1;
    jbyteArray array = (*env)->CallObjectMethod(env, s->wire, read_bytes);
    if (!failed(env) && array && (*env)->GetArrayLength(env, array) <= capacity) {
        count = (*env)->GetArrayLength(env, array);
        (*env)->GetByteArrayRegion(env, array, 0, count, buffer);
        if (failed(env)) count = -1;
    }
    leave(&scope);
    return count;
}

int sk_write(sk_socket *s, const void *data, int count) {
    Scope scope = {0};
    JNIEnv *env = enter(&scope);
    if (!env) return 0;
    jbyteArray array = bytes(env, data, count);
    if (array) (*env)->CallVoidMethod(env, s->wire, write_bytes, array);
    int ok = array && !failed(env);
    leave(&scope);
    return ok;
}

void sk_close(sk_socket *s) {
    Scope scope = {0};
    JNIEnv *env = enter(&scope);
    if (!env) return;
    (*env)->CallVoidMethod(env, s->wire, close_socket);
    leave(&scope);
}

void sk_release(sk_socket *s) {
    Scope scope = {0};
    JNIEnv *env = enter(&scope);
    if (env) {
        (*env)->DeleteGlobalRef(env, s->wire);
        leave(&scope);
    }
    free(s);
}

int sk_digest(int sha256, const void *data, int count, uint8_t *output) {
    Scope scope = {0};
    JNIEnv *env = enter(&scope);
    if (!env) return 0;
    int size = sha256 ? 32 : 16, ok = 0;
    jbyteArray input = bytes(env, data, count);
    if (input) {
        jbyteArray result = (*env)->CallStaticObjectMethod(env, platform, digest, sha256, input);
        if (!failed(env) && result && (*env)->GetArrayLength(env, result) == size) {
            (*env)->GetByteArrayRegion(env, result, 0, size, (jbyte *)output);
            ok = !failed(env);
        }
    }
    leave(&scope);
    return ok;
}

void sk_event(int64_t id, const void *data, int count) {
    Scope scope = {0};
    JNIEnv *env = enter(&scope);
    if (!env) return;
    jbyteArray payload = bytes(env, data, count);
    if (payload) (*env)->CallStaticVoidMethod(env, platform, event, (jlong)id, payload);
    leave(&scope);
}

void sk_play(int64_t token, const float *samples) {
    Scope scope = {0};
    JNIEnv *env = enter(&scope);
    if (!env) return;
    jfloatArray frame = (*env)->NewFloatArray(env, 960);
    if (frame) {
        (*env)->SetFloatArrayRegion(env, frame, 0, 960, samples);
        if (!failed(env)) (*env)->CallStaticVoidMethod(env, platform, play, (jlong)token, frame);
    }
    leave(&scope);
}

JNIEXPORT void JNICALL Java_com_sipkit_android_Platform_command(
    JNIEnv *env, jclass cls, jlong id, jlong token, jbyteArray payload) {
    jsize size = (*env)->GetArrayLength(env, payload);
    jbyte *data = (*env)->GetByteArrayElements(env, payload, NULL);
    if (data) {
        sk_command(id, token, data, size);
        (*env)->ReleaseByteArrayElements(env, payload, data, JNI_ABORT);
    }
}

JNIEXPORT void JNICALL Java_com_sipkit_android_Platform_capture(
    JNIEnv *env, jclass cls, jlong token, jfloatArray frame) {
    if ((*env)->GetArrayLength(env, frame) != 960) return;
    float samples[960];
    (*env)->GetFloatArrayRegion(env, frame, 0, 960, samples);
    if (!(*env)->ExceptionCheck(env)) sk_capture(token, samples);
}
