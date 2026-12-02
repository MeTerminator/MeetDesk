#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <jni.h>
#include <sys/socket.h>

JNIEXPORT jint JNICALL Java_com_meetdesk_mobile_StreamRelay_sendVideoBatch(
        JNIEnv *env, jclass cls, jint fd, jint port, jobject buffer, jint size) {
    const unsigned char *data = (*env)->GetDirectBufferAddress(env, buffer);
    if (!data || size <= 0 || size > (*env)->GetDirectBufferCapacity(env, buffer)) return size;
    struct sockaddr_in target = {
        .sin_family = AF_INET,
        .sin_port = htons(port),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK)
    };
    struct mmsghdr msgs[8] = {0};
    struct iovec slices[8];
    int end[8];
    int pos = 0, count = 0;
    while (pos < size) {
        if (size - pos < 2 || count == 8) return size;
        int len = (data[pos] << 8) | data[pos + 1];
        pos += 2;
        if (len > 16384 || len > size - pos) return size;
        slices[count] = (struct iovec){.iov_base = (void *)(data + pos), .iov_len = len};
        msgs[count].msg_hdr.msg_iov = &slices[count];
        msgs[count].msg_hdr.msg_iovlen = 1;
        msgs[count].msg_hdr.msg_name = &target;
        msgs[count].msg_hdr.msg_namelen = sizeof(target);
        pos += len;
        end[count++] = pos;
    }
    int sent;
    do {
        sent = sendmmsg(fd, msgs, count, MSG_DONTWAIT);
    } while (sent < 0 && errno == EINTR);
    return sent > 0 ? end[sent - 1] : 0;
}
