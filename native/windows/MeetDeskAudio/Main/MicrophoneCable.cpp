#include "MicrophoneCable.h"

namespace MicrophoneCable {
namespace {
constexpr ULONG capacity = 4800 * 4; // 100 ms of 48 kHz stereo PCM16
UCHAR samples[capacity];
KSPIN_LOCK lock;
ULONG head, available;
}

void initialize() { KeInitializeSpinLock(&lock); }

void reset() {
    KIRQL irql;
    KeAcquireSpinLock(&lock, &irql);
    head = available = 0;
    KeReleaseSpinLock(&lock, irql);
}

void write(const UCHAR* data, ULONG length) {
    if (length > capacity) {
        data += length - capacity;
        length = capacity;
    }
    KIRQL irql;
    KeAcquireSpinLock(&lock, &irql);
    ULONG tail = (head + available) % capacity;
    ULONG first = min(length, capacity - tail);
    RtlCopyMemory(samples + tail, data, first);
    RtlCopyMemory(samples, data + first, length - first);
    available += length;
    if (available > capacity) {
        head = (head + available - capacity) % capacity;
        available = capacity;
    }
    KeReleaseSpinLock(&lock, irql);
}

void read(UCHAR* data, ULONG length) {
    KIRQL irql;
    KeAcquireSpinLock(&lock, &irql);
    ULONG copied = min(length, available);
    ULONG first = min(copied, capacity - head);
    RtlCopyMemory(data, samples + head, first);
    RtlCopyMemory(data + first, samples, copied - first);
    head = (head + copied) % capacity;
    available -= copied;
    KeReleaseSpinLock(&lock, irql);
    RtlZeroMemory(data + copied, length - copied);
}
}
