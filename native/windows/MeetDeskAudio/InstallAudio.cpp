#define UNICODE
#define _UNICODE
#include <windows.h>
#include <cfgmgr32.h>
#include <setupapi.h>
#include <newdev.h>
#include <filesystem>
#include <string>

namespace {
DWORD install(const std::filesystem::path& folder, const std::wstring& name, bool& reboot) {
    const auto inf = (folder / (name + L".inf")).wstring();
    // Stage and verify the catalog before registering a persistent root node.
    BOOL restart = FALSE;
    if (!DiInstallDriverW(nullptr, inf.c_str(), 0, &restart)) return GetLastError();
    reboot |= restart != FALSE;
    GUID type;
    WCHAR className[MAX_CLASS_NAME_LEN];
    if (!SetupDiGetINFClassW(inf.c_str(), &type, className, MAX_CLASS_NAME_LEN, nullptr))
        return GetLastError();
    HDEVINFO set = SetupDiCreateDeviceInfoList(&type, nullptr);
    if (set == INVALID_HANDLE_VALUE) return GetLastError();
    SP_DEVINFO_DATA device{sizeof(device)};
    const auto hardware = L"ROOT\\" + name;
    const auto instance = hardware + L"\\0000";
    bool created = false;
    DWORD error = ERROR_SUCCESS;
    if (!SetupDiOpenDeviceInfoW(set, instance.c_str(), nullptr, 0, &device)) {
        if (!SetupDiCreateDeviceInfoW(set, instance.c_str(), &type, nullptr, nullptr, 0, &device)) {
            error = GetLastError();
        } else {
            const auto ids = hardware + wchar_t(0);
            if (!SetupDiSetDeviceRegistryPropertyW(set, &device, SPDRP_HARDWAREID,
                    reinterpret_cast<const BYTE*>(ids.c_str()), DWORD((ids.size()+1)*sizeof(wchar_t))) ||
                !SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, &device)) error = GetLastError();
            else created = true;
        }
    }
    if (!error && !UpdateDriverForPlugAndPlayDevicesW(nullptr, hardware.c_str(), inf.c_str(),
            INSTALLFLAG_NONINTERACTIVE, &restart)) {
        error = GetLastError();
        if (error == ERROR_NO_MORE_ITEMS && !created) error = ERROR_SUCCESS;
        if (created) SetupDiCallClassInstaller(DIF_REMOVE, set, &device);
    }
    reboot |= restart != FALSE;
    SetupDiDestroyDeviceInfoList(set);
    return error;
}
}

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
    WCHAR path[32768];
    if (!GetModuleFileNameW(nullptr, path, ARRAYSIZE(path))) return 1;
    const auto folder = std::filesystem::path(path).parent_path();
    bool reboot = false;
    for (const auto name : {L"MeetDeskSpeakers", L"MeetDeskMicrophone"}) {
        const DWORD error = install(folder, name, reboot);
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
