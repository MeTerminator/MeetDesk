// Run each real ping loop against a local UDP socket. Advance the clock at
// interruptible sleeps so startup and idle intervals are deterministic.
#ifdef AUDIO
#include "AudioStream.c"
#define pingLoop AudioPingThreadProc
#define payloadState AudioPingPayload
#define pingPort AudioPortNumber
#define channel "audio"
#else
#include "VideoStream.c"
#define pingLoop VideoPingThreadProc
#define payloadState VideoPingPayload
#define pingPort VideoPortNumber
#define channel "video"
#endif

#include <stdio.h>
#include <stdlib.h>

// Moonlight may disable CHECK() even in a standalone build.
#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Failed: %s\n", #expr); exit(1); } } while (0)
struct sockaddr_storage RemoteAddr;
char* RemoteAddrString;
SOCKADDR_LEN AddrLen;
uint16_t pingPort;
SS_PING payloadState;
static int receiver, count, elapsed, accepted;
static bool legacy, fast;

bool PltIsThreadInterrupted(PLT_THREAD* thread) {
    CHECK(thread == &udpPingThread);
    return count == 6;
}

void PltSleepMsInterruptible(PLT_THREAD* thread, int ms) {
    CHECK(thread == &udpPingThread);
    SS_PING packet;
    struct pollfd ready = { .fd = receiver, .events = POLLIN };
    CHECK(poll(&ready, 1, 1000) == 1);
    int n = recv(receiver, &packet, sizeof(packet), MSG_DONTWAIT);
    if (legacy) {
        CHECK(n == 4 && !memcmp(&packet, "PING", 4));
    } else {
        CHECK(n == sizeof(packet));
        CHECK(!memcmp(packet.payload, payloadState.payload, sizeof(packet.payload)));
        CHECK(ntohl(packet.sequenceNumber) == count + 1);
    }
    // Ignore packets sent before the host registers its session.
    if (elapsed >= 25 && !accepted) accepted = elapsed;
    static const int intervals[] = {40, 80, 140, 240, 500, 500};
    CHECK(ms == (fast ? intervals[count] : 500));
    count++;
    elapsed += ms;
}

static void run(char* host, bool old, int first, int total) {
    count = elapsed = accepted = 0;
    RemoteAddrString = host;
    legacy = old;
    fast = first == 40;
    memset(&payloadState, 0, sizeof(payloadState));
    if (!old) memcpy(payloadState.payload, "fixture", 7);
    pingLoop(NULL);
    fprintf(stderr, "%s %s legacy=%d accepted=%d ms, six intervals=%d ms\n",
            channel, host, old, accepted, elapsed);
    CHECK(accepted == first && elapsed == total);
}

int main(void) {
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    AddrLen = sizeof(addr);
    receiver = socket(AF_INET, SOCK_DGRAM, 0);
    rtpSocket = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(receiver >= 0 && rtpSocket >= 0);
    CHECK(bind(receiver, (struct sockaddr*)&addr, AddrLen) == 0);
    CHECK(getsockname(receiver, (struct sockaddr*)&addr, &AddrLen) == 0);
    pingPort = ntohs(addr.sin_port);
    memcpy(&RemoteAddr, &addr, AddrLen);
    run("192.0.2.1", false, 500, 3000);
    run("127.0.0.1", true, 500, 3000);
    run("127.0.0.1", false, 40, 1500);
    close(receiver);
    close(rtpSocket);
    return 0;
}
