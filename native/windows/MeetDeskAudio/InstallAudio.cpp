#define UNICODE
#define _UNICODE
#include "InstallDevices.h"

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
    WCHAR path[32768];
    if (!GetModuleFileNameW(nullptr, path, ARRAYSIZE(path))) return 1;
    const auto folder = std::filesystem::path(path).parent_path();
    bool reboot = false;
    for (const auto name : {L"MeetDeskSpeakers", L"MeetDeskMicrophone"}) {
        const DWORD error = MeetDeskAudio::install(folder, name, reboot);
        if (error) {
            WCHAR reason[512]{};
            FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                nullptr, error, 0, reason, ARRAYSIZE(reason), nullptr);
            WCHAR message[768];
            swprintf_s(message, L"%s 安装失败 (0x%08lX)。\n%s", name, error, reason);
            MessageBoxW(nullptr, message, L"MeetDesk 虚拟音频", MB_ICONERROR);
            return 1;
        }
    }
    MessageBoxW(nullptr, reboot ? L"请重启 Windows 以完成安装。" : L"MeetDesk 扬声器和麦克风已安装。请重新连接会话。",
        L"MeetDesk 虚拟音频", MB_OK | MB_ICONINFORMATION);
    return 0;
}
