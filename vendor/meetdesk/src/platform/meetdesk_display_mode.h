#pragma once

#include <devpropdef.h>

// Per-adapter preferred mode passed from SwDeviceCreate to the MeetDesk IddCx driver.
static constexpr DEVPROPKEY MeetDeskPreferredModeKey = {
    {0x7bcda702, 0x2772, 0x449c, {0x93, 0xf2, 0x0a, 0x94, 0xe7, 0x40, 0x3a, 0x15}}, 2
};
struct MeetDeskDisplayMode { DWORD Width, Height, VSync; DWORD Denominator = 1; };
