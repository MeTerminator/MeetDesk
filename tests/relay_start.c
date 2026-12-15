// Exercise Moonlight's actual post-handshake wake sequence with no user input.
#include "Connection.c"
#include <stdio.h>
#include <stdlib.h>

static int moves, delayMs;

int LiSendMouseMoveEvent(short x, short y) {
    int expected = moves == 0 ? 1 : -1;
    if (x != expected || y != expected || delayMs != moves * 10) abort();
    moves++;
    return 0;
}

void PltSleepMs(int ms) {
    delayMs += ms;
}

static int checkWake(char* host, int expected) {
    RemoteAddrString = host;
    moves = delayMs = 0;
    wakeDisplayOnConnect();
    printf("%s: %d pointer moves, %d ms requested sleep\n", host, moves, delayMs);
    return moves != expected || delayMs != expected * 10;
}

int main(void) {
    return checkWake("192.0.2.1", 2) | checkWake("127.0.0.1", 0);
}
