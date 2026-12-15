// Exercise the same blocking reads and interruptible timers as the mobile relay.
#include "Limelight-internal.h"
#include <stdio.h>
#include <stdlib.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Failed: %s\n", #expr); exit(1); } } while (0)

char* RemoteAddrString;
static SOCKET receiver;
static PLT_THREAD reader, timer, other;
static int received;
static uint64_t otherMs;

static void readPacket(void* ctx) {
    char buf[8];
    received = recvUdpSocket(receiver, buf, sizeof(buf), *(bool*)ctx);
}

static void sleepLong(void* ctx) {
    (void)ctx;
    PltSleepMsInterruptible(&timer, 2000);
}

static void sleepShort(void* ctx) {
    (void)ctx;
    uint64_t start = PltGetMillis();
    PltSleepMsInterruptible(&other, 125);
    otherMs = PltGetMillis() - start;
}

static void checkReceiver(bool usePoll) {
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    receiver = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    CHECK(receiver != INVALID_SOCKET);
    CHECK(bind(receiver, (struct sockaddr*)&addr, sizeof(addr)) == 0);
    CHECK(setNonFatalRecvTimeoutMs(receiver, 900) == 0);
    struct pollfd ready = { .fd = receiver, .events = POLLIN };
    RemoteAddrString = "192.0.2.1";
    wakeRelayReceiver(receiver);
    CHECK(poll(&ready, 1, 20) == 0);
    RemoteAddrString = "127.0.0.1";
    wakeRelayReceiver(receiver);
    CHECK(poll(&ready, 1, 500) == 1);
    char buf;
    CHECK(recv(receiver, &buf, 1, 0) == 0);

    received = -1;
    CHECK(PltCreateThread("reader", readPacket, &usePoll, &reader) == 0);
    PltSleepMs(10);
    uint64_t start = PltGetMillis();
    PltInterruptThread(&reader);
    wakeRelayReceiver(receiver);
    PltJoinThread(&reader);
    uint64_t elapsed = PltGetMillis() - start;
    CHECK(received == 0 && elapsed < 500);
    CHECK(!isSocketReadable(receiver));
    printf("UDP wake (poll=%d) %llu ms\n", usePoll, (unsigned long long)elapsed);
    close(receiver);
}

int main(void) {
    PltTicksInit();
    checkReceiver(false);
    checkReceiver(true);
    CHECK(PltCreateThread("other", sleepShort, NULL, &other) == 0);
    CHECK(PltCreateThread("timer", sleepLong, NULL, &timer) == 0);
    PltSleepMs(10);
    uint64_t start = PltGetMillis();
    PltInterruptThread(&timer);
    PltJoinThread(&timer);
    uint64_t elapsed = PltGetMillis() - start;
    PltJoinThread(&other);
    CHECK(elapsed < 500 && otherMs >= 124);
    printf("Timer wake %llu ms, independent timer %llu ms\n",
           (unsigned long long)elapsed, (unsigned long long)otherMs);
    return 0;
}
