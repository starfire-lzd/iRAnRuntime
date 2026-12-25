// SPDX-License-Identifier: GPL-3.0-or-later
#include <android/multinetwork.h>
#include <errno.h>
#include <jni.h>

JNIEXPORT jint JNICALL
Java_dev_iosruntime_ikernel_WifiSocketBinding_bindNetwork(JNIEnv* env, jclass type,
                                                         jint fd, jlong network) {
    return android_setsocknetwork((net_handle_t)network, fd) == 0 ? 0 : errno;
}
