// Run elevated beside the packaged display-driver directory on a Windows host.
// Link with src/platform/meetdesk_display.cpp from vendor/rustdesk.
#include <windows.h>
#include <cstdio>

extern "C" bool meetdesk_display_change(int owner, bool exclusive, bool on);
extern "C" void meetdesk_display_release(int owner);

int main() {
    DEVMODEW original{}, active{}, restored{};
    original.dmSize = active.dmSize = restored.dmSize = sizeof(DEVMODEW);
    if (!EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &original)) return 1;
    const auto owner = static_cast<int>(GetCurrentProcessId());
    if (!meetdesk_display_change(owner, true, true)) return 1;
    const bool queried = EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &active);
    bool supportsOriginalSize = false;
    DEVMODEW supported{};
    supported.dmSize = sizeof(supported);
    for (DWORD i = 0; EnumDisplaySettingsW(nullptr, i, &supported); ++i) {
        if (supported.dmPelsWidth == original.dmPelsWidth && supported.dmPelsHeight == original.dmPelsHeight) {
            supportsOriginalSize = true;
            break;
        }
    }
    const bool closed = meetdesk_display_change(owner, true, false);
    meetdesk_display_release(owner);
    if (!closed || !EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &restored) ||
        restored.dmPelsWidth != original.dmPelsWidth || restored.dmPelsHeight != original.dmPelsHeight) return 1;
    if (!queried) return 1;
    if (!supportsOriginalSize) {
        std::puts("Skipped: virtual driver does not advertise the original resolution");
        return 77;
    }
    std::printf("Original %lux%lu @ %lu Hz, virtual %lux%lu @ %lu Hz\n",
        original.dmPelsWidth, original.dmPelsHeight, original.dmDisplayFrequency,
        active.dmPelsWidth, active.dmPelsHeight, active.dmDisplayFrequency);
    return active.dmPelsWidth == original.dmPelsWidth && active.dmPelsHeight == original.dmPelsHeight ? 0 : 1;
}
