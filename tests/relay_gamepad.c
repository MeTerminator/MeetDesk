// Hold the real input queue without a consumer to make batching deterministic.
#include "InputStream.c"
#include <stdio.h>

int AppVersionQuad[4] = {7, 1, 431, -1};
STREAM_CONFIGURATION StreamConfig;
CONNECTION_LISTENER_CALLBACKS ListenerCallbacks;
PPLT_CRYPTO_CONTEXT PltCreateCryptoContext(void) { return NULL; }
void PltDestroyCryptoContext(PPLT_CRYPTO_CONTEXT ctx) { (void)ctx; }

static int failures;
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "failed: %s\n", #x); failures++; } } while (0)

static int sendPad(short mask, int buttons, short axis) {
    return LiSendMultiControllerEvent(0, mask, buttons, 0, 0, axis, 0, 0, 0);
}

static void resetStream(void) {
    initialized = false;
    LbqSignalQueueShutdown(&packetQueue);
    LbqSignalQueueShutdown(&packetHolderFreeList);
    destroyInputStream();
}

int main(void) {
    initializeInputStream();
    initialized = true;
    CHECK(sendPad(1, 0, 100) == 0);
    CHECK(sendPad(1, 0, 200) == 0);
    CHECK(packetQueue.currentSize == 1);
    CHECK(sendPad(0, 0, 0) == 0);
    CHECK(sendPad(1, 0, 300) == 0);
    CHECK(sendPad(1, 0x1000, 400) == 0);
    CHECK(packetQueue.currentSize == 4);
    const short axes[] = {200, 0, 300, 400};
    const short masks[] = {1, 0, 1, 1};
    int i = 0;
    for (PLINKED_BLOCKING_QUEUE_ENTRY e = packetQueue.head; e && i < 4; e = e->flink, i++) {
        PPACKET_HOLDER p = e->data;
        CHECK(LE16(p->packet.multiController.leftStickX) == axes[i]);
        CHECK(LE16(p->packet.multiController.activeGamepadMask) == masks[i]);
    }
    resetStream();

    // Interrupted streams may be destroyed without draining pending input.
    initializeInputStream();
    initialized = true;
    CHECK(currentQueuedControllerPacket[0] == NULL);
    currentQueuedControllerPacket[0] = NULL;  // Isolate the queue-full check.
    packetQueue.sizeBound = 1;
    CHECK(sendPad(1, 0, 0) == 0);
    CHECK(sendPad(1, 0x1000, 0) == LBQ_BOUND_EXCEEDED);
    CHECK(packetHolderFreeList.head && currentQueuedControllerPacket[0] != packetHolderFreeList.head->data);
    packetQueue.sizeBound = 2;
    CHECK(sendPad(1, 0x1000, 0) == 0);
    CHECK(packetQueue.currentSize == 2);
    resetStream();
    if (!failures) puts("Gamepad batching, hot-plug, reconnect and queue recovery passed");
    return failures != 0;
}
