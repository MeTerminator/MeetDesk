#pragma once
#include <ntddk.h>

// Fixed-format WaveRT cable between the microphone adapter's private render
// endpoint and its capture endpoint. Both DMA callbacks may run at DISPATCH_LEVEL.
namespace MicrophoneCable {
void initialize();
void reset();
void write(const UCHAR* data, ULONG length);
void read(UCHAR* data, ULONG length);
}
