// Link with Moonlight's src/Misc.c and enet/*.c (dead-strip unused helpers).
#include "Limelight-internal.h"
#include <stdlib.h>
#include <stdio.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed: %s\n", #test); exit(1); } } while (0)

CONNECTION_LISTENER_CALLBACKS ListenerCallbacks;
volatile bool ConnectionInterrupted = true;

static void checkDisconnect(enet_uint32 linger) {
    ENetAddress address;
    struct sockaddr_in loopback = {0};
    loopback.sin_family = AF_INET;
    loopback.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    CHECK(enet_address_set_address(&address, (struct sockaddr*)&loopback, sizeof(loopback)) == 0);
    ENetHost* server = enet_host_create(AF_INET, &address, 1, 1, 0, 0);
    ENetHost* client = enet_host_create(AF_INET, NULL, 1, 1, 0, 0);
    CHECK(server && client);
    ENetPeer* peer = enet_host_connect(client, &server->address, 1, 0);
    CHECK(peer);
    ENetEvent event;
    for (int i = 0; i < 200 && peer->state != ENET_PEER_STATE_CONNECTED; i++) {
        CHECK(enet_host_service(client, &event, 2) >= 0);
        CHECK(enet_host_service(server, &event, 2) >= 0);
    }
    CHECK(peer->state == ENET_PEER_STATE_CONNECTED);
    // Keep the port bound without servicing packets, like a relay with no return path.
    ENetPacket* data = enet_packet_create("pad", 3, ENET_PACKET_FLAG_RELIABLE);
    CHECK(enet_peer_send(peer, 0, data) == 0);
    enet_uint32 sent = client->totalSentPackets;
    enet_uint32 start = enet_time_get();
    int result = gracefullyDisconnectEnetPeer(client, peer, linger);
    enet_uint32 elapsed = enet_time_get() - start;
    printf("linger=%u elapsed=%u ms\n", linger, elapsed);
    if (linger) {
        CHECK(result == -1 && elapsed >= linger - 10);
        CHECK(client->totalSentPackets > sent);
    } else {
        CHECK(result == 0 && elapsed < 100);
        CHECK(peer->state == ENET_PEER_STATE_DISCONNECTED);
        CHECK(client->totalSentPackets == sent);
    }
    enet_host_destroy(client);
    enet_host_destroy(server);
}

int main(void) {
    CHECK(enet_initialize() == 0);
    checkDisconnect(2000);
    checkDisconnect(0);
    enet_deinitialize();
    return 0;
}
