// Each software device owns one IddCx monitor. Windows removes it when its
// handle closes, including when the host process exits unexpectedly.
#include <windows.h>
#include <swdevice.h>
#include <newdev.h>
#include <filesystem>
#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace {
struct Topology {
    std::vector<DISPLAYCONFIG_PATH_INFO> paths;
    std::vector<DISPLAYCONFIG_MODE_INFO> modes;
    bool read() {
        UINT32 n, m;
        LONG rc;
        do {
            if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &n, &m) != ERROR_SUCCESS) return false;
            paths.resize(n);
            modes.resize(m);
            rc = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &n, paths.data(), &m, modes.data(), nullptr);
        } while (rc == ERROR_INSUFFICIENT_BUFFER);
        if (rc != ERROR_SUCCESS) return false;
        paths.resize(n);
        modes.resize(m);
        return true;
    }
    bool apply() {
        return SetDisplayConfig(static_cast<UINT32>(paths.size()), paths.data(),
            static_cast<UINT32>(modes.size()), modes.data(),
            SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES) == ERROR_SUCCESS;
    }
};

struct SessionDisplays {
    std::vector<HSWDEVICE> extra;
    HSWDEVICE exclusive = nullptr;
    Topology previous;
};
std::map<int, SessionDisplays> sessions;
std::mutex mutex;
unsigned serial = 0;

std::filesystem::path driverInf() {
    wchar_t file[32768];
    DWORD size = GetModuleFileNameW(nullptr, file, ARRAYSIZE(file));
    if (!size || size == ARRAYSIZE(file)) return {};
    auto directory = std::filesystem::path(file).parent_path() / L"display-driver";
    for (auto stem : {L"MeetDeskDisplay", L"MttVDD"}) {
        auto base = directory / stem;
        auto inf = base.wstring() + L".inf";
        if (GetFileAttributesW(inf.c_str()) != INVALID_FILE_ATTRIBUTES &&
            GetFileAttributesW((base.wstring() + L".dll").c_str()) != INVALID_FILE_ATTRIBUTES &&
            GetFileAttributesW((base.wstring() + L".cat").c_str()) != INVALID_FILE_ATTRIBUTES)
            return inf;
    }
    return {};
}

bool isAdapter(const DISPLAYCONFIG_PATH_INFO& path, const std::wstring& instance) {
    DISPLAYCONFIG_ADAPTER_NAME adapter{};
    adapter.header = {DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME, sizeof(adapter), path.targetInfo.adapterId, 0};
    if (DisplayConfigGetDeviceInfo(&adapter.header) != ERROR_SUCCESS) return false;
    std::wstring prefix = L"\\\\?\\SWD#MeetDesk#" + instance + L"#";
    return _wcsnicmp(adapter.adapterDevicePath, prefix.c_str(), prefix.size()) == 0;
}

void CALLBACK created(HSWDEVICE, HRESULT, PVOID, PCWSTR) {}
}

extern "C" bool meetdesk_display_supported() {
    return !driverInf().empty();
}

extern "C" bool meetdesk_display_change(int owner, bool exclusive, bool on) {
    std::lock_guard<std::mutex> lock(mutex);
    auto& state = sessions[owner];
    if (!on) {
        if (!exclusive && state.exclusive) return false;
        if (exclusive && state.exclusive) {
            if (!state.previous.apply()) return false;
            SwDeviceClose(state.exclusive);
            state.exclusive = nullptr;
        } else if (!exclusive) {
            for (auto handle : state.extra) SwDeviceClose(handle);
            state.extra.clear();
        }
        return true;
    }
    if (exclusive && state.exclusive) return true;
    for (auto& entry : sessions) if (entry.second.exclusive) return false;
    if (state.extra.size() >= 8) return false;
    Topology previous;
    if (exclusive && !previous.read()) return false;
    auto inf = driverInf();
    if (inf.empty()) return false;
    BOOL reboot = FALSE;
    // On a previously provisioned host PnP can bind even without elevation.
    DiInstallDriverW(nullptr, inf.c_str(), 0, &reboot);
    std::wstring instance = std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring(++serial);
    SW_DEVICE_CREATE_INFO info{};
    info.cbSize = sizeof(info);
    info.pszInstanceId = instance.c_str();
    info.pszzHardwareIds = inf.stem() == L"MttVDD" ? L"MttVDD\0" : L"MeetDeskDisplay\0";
    info.pszDeviceDescription = L"MeetDesk Virtual Display";
    info.CapabilityFlags = SWDeviceCapabilitiesDriverRequired | SWDeviceCapabilitiesRemovable |
                           SWDeviceCapabilitiesSilentInstall;
    HSWDEVICE handle = nullptr;
    if (FAILED(SwDeviceCreate(L"MeetDesk", L"HTREE\\ROOT\\0", &info, 0, nullptr, created, nullptr, &handle)))
        return false;
    for (int i = 0; i < 60; ++i) {
        Topology current;
        if (current.read()) {
            for (auto path : current.paths) {
                if (!isAdapter(path, instance)) continue;
                if (!exclusive) { state.extra.push_back(handle); return true; }
                Topology only;
                if (path.sourceInfo.modeInfoIdx < current.modes.size()) {
                    only.modes.push_back(current.modes[path.sourceInfo.modeInfoIdx]);
                    only.modes.back().sourceMode.position = {0, 0};
                    path.sourceInfo.modeInfoIdx = 0;
                }
                if (path.targetInfo.modeInfoIdx < current.modes.size()) {
                    only.modes.push_back(current.modes[path.targetInfo.modeInfoIdx]);
                    path.targetInfo.modeInfoIdx = static_cast<UINT32>(only.modes.size() - 1);
                }
                only.paths.push_back(path);
                if (only.apply()) {
                    for (int attempt = 0; attempt < 20; ++attempt) {
                        Topology applied;
                        if (applied.read() && applied.paths.size() == 1 && isAdapter(applied.paths[0], instance)) {
                            state.previous = std::move(previous);
                            state.exclusive = handle;
                            return true;
                        }
                        Sleep(50);
                    }
                    if (!previous.apply())
                        SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
                }
                SwDeviceClose(handle);
                return false;
            }
        }
        Sleep(100);
    }
    SwDeviceClose(handle);
    return false;
}

extern "C" void meetdesk_display_release(int owner) {
    std::lock_guard<std::mutex> lock(mutex);
    auto it = sessions.find(owner);
    if (it == sessions.end()) return;
    if (it->second.exclusive) {
        bool restored = it->second.previous.apply();
        SwDeviceClose(it->second.exclusive);
        if (!restored) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
    }
    for (auto handle : it->second.extra) SwDeviceClose(handle);
    sessions.erase(it);
}
