// Run elevated beside the packaged display-driver directory on a Windows host.
// Link with src/platform/meetdesk_display.cpp from vendor/rustdesk.
#include <windows.h>
#include <cstdio>
#include <cstring>
#include <cwchar>

extern "C" bool meetdesk_display_change(int owner, bool exclusive, bool on);
extern "C" void meetdesk_display_release(int owner);

// Pass --mttvdd with the stock driver package to also verify its machine settings.
int main(int argc, char** argv) {
    DEVMODEW original{}, active{}, restored{};
    original.dmSize = active.dmSize = restored.dmSize = sizeof(DEVMODEW);
    if (!EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &original)) return 1;
    const auto owner = static_cast<int>(GetCurrentProcessId());
    if (!meetdesk_display_change(owner, true, true)) return 1;
    const bool queried = EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &active);
    bool cursorConfigured = true;
    if (argc == 2 && std::strcmp(argv[1], "--mttvdd") == 0) {
        const struct { const wchar_t* name; DWORD min, max; } expected[] = {
            {L"HARDWARECURSOR", 1, 1}, {L"ALPHACURSORSUPPORT", 1, 1},
            {L"CURSORMAXX", 128, MAXDWORD}, {L"CURSORMAXY", 128, MAXDWORD},
        };
        for (const auto& setting : expected) {
            DWORD value = 0, size = sizeof(value);
            const auto rc = RegGetValueW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\MikeTheTech\\VirtualDisplayDriver",
                setting.name, RRF_RT_REG_DWORD | RRF_SUBKEY_WOW6464KEY, nullptr, &value, &size);
            if (rc != ERROR_SUCCESS || value < setting.min || value > setting.max) {
                std::fwprintf(stderr, L"Invalid MttVDD cursor setting %ls\n", setting.name);
                cursorConfigured = false;
            }
        }
    }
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
    if (!queried || !cursorConfigured) return 1;
    if (!supportsOriginalSize) {
        std::puts("Skipped: virtual driver does not advertise the original resolution");
        return 77;
    }
    std::printf("Original %lux%lu @ %lu Hz, virtual %lux%lu @ %lu Hz\n",
        original.dmPelsWidth, original.dmPelsHeight, original.dmDisplayFrequency,
        active.dmPelsWidth, active.dmPelsHeight, active.dmDisplayFrequency);
    return active.dmPelsWidth == original.dmPelsWidth && active.dmPelsHeight == original.dmPelsHeight ? 0 : 1;
}
