// Each software device owns one IddCx monitor. Windows removes it when its
// handle closes, including when the host process exits unexpectedly.
#include <windows.h>
#include <swdevice.h>
#include "meetdesk_display_mode.h"
#include <mmdeviceapi.h>
#include <endpointvolume.h>
#include <set>
#include <newdev.h>
#include <algorithm>
#include <filesystem>
#include <future>
#include <thread>
#include <map>
#include <mutex>
#include <memory>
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
    LONG applyStatus(bool allowChanges) {
        return SetDisplayConfig(static_cast<UINT32>(paths.size()), paths.data(),
            static_cast<UINT32>(modes.size()), modes.data(),
            SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | (allowChanges ? SDC_ALLOW_CHANGES : 0));
    }
    bool apply(bool allowChanges = true) {
        return applyStatus(allowChanges) == ERROR_SUCCESS;
    }
};

struct SessionDisplays {
    struct Extra { HSWDEVICE handle; std::wstring instance; };
    std::map<int, Extra> extra;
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

LONG changeMttVddMode(PCWSTR device, const MeetDeskDisplayMode& preferred) {
    DEVMODEW selected{};
    DEVMODEW candidate{};
    candidate.dmSize = sizeof(candidate);
    for (DWORD index = 0; EnumDisplaySettingsW(device, index, &candidate); ++index) {
        const DWORD rate = candidate.dmDisplayFrequency;
        if (candidate.dmPelsWidth != preferred.Width || candidate.dmPelsHeight != preferred.Height ||
            rate <= 1 || UINT64(rate) * preferred.Denominator < preferred.VSync) continue;
        if (!selected.dmSize || rate < selected.dmDisplayFrequency) selected = candidate;
    }
    if (!selected.dmSize) return DISP_CHANGE_BADMODE;

    DEVMODEW active{};
    active.dmSize = sizeof(active);
    if (EnumDisplaySettingsW(device, ENUM_CURRENT_SETTINGS, &active) &&
        active.dmPelsWidth == selected.dmPelsWidth && active.dmPelsHeight == selected.dmPelsHeight &&
        active.dmDisplayFrequency == selected.dmDisplayFrequency) return DISP_CHANGE_SUCCESSFUL;

    selected.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
    return ChangeDisplaySettingsExW(device, &selected, nullptr, 0, nullptr);
}

thread_local std::string displayFailure;
bool failed(const char* operation, unsigned long code) {
    displayFailure = std::string(operation) + " (" + std::to_string(code) + ")";
    return false;
}
void CALLBACK created(HSWDEVICE, HRESULT result, PVOID context, PCWSTR) {
    std::unique_ptr<std::promise<HRESULT>> completion(static_cast<std::promise<HRESULT>*>(context));
    completion->set_value(result);
}
}

namespace {
std::map<int, HWND> curtains;
LRESULT CALLBACK curtainProc(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
    if (msg == WM_PAINT) {
        PAINTSTRUCT ps{};
        HDC dc = BeginPaint(hwnd, &ps);
        RECT rect{};
        GetClientRect(hwnd, &rect);
        FillRect(dc, &rect, static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
        SetTextColor(dc, RGB(255,255,255));
        SetBkMode(dc, TRANSPARENT);
        DrawTextW(dc, L"MeetDesk \u8fdc\u7a0b\u4e2d", -1, &rect, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
        EndPaint(hwnd, &ps);
        return 0;
    }
    if (msg == WM_DESTROY) { PostQuitMessage(0); return 0; }
    return DefWindowProcW(hwnd, msg, w, l);
}

bool hideCurtain(int owner) {
    auto it = curtains.find(owner);
    if (it == curtains.end()) return true;
    SendMessageW(it->second, WM_CLOSE, 0, 0);
    curtains.erase(it);
    return true;
}

std::set<int> muteOwners;
std::wstring mutedDevice;
BOOL originalMute = FALSE;
bool setSpeakerMute(bool enable) {
    const auto init = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(init) && init != RPC_E_CHANGED_MODE) return false;
    IMMDeviceEnumerator *enumerator = nullptr;
    IMMDevice *device = nullptr;
    IAudioEndpointVolume *volume = nullptr;
    LPWSTR id = nullptr;
    HRESULT hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
        __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator));
    if (SUCCEEDED(hr)) hr = enable ? enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device)
                                   : enumerator->GetDevice(mutedDevice.c_str(), &device);
    if (SUCCEEDED(hr)) hr = device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                                             reinterpret_cast<void**>(&volume));
    if (SUCCEEDED(hr) && enable) hr = device->GetId(&id);
    if (SUCCEEDED(hr) && enable) hr = volume->GetMute(&originalMute);
    if (SUCCEEDED(hr)) hr = volume->SetMute(enable ? TRUE : originalMute, nullptr);
    if (SUCCEEDED(hr) && enable) mutedDevice = id;
    CoTaskMemFree(id);
    if (volume) volume->Release();
    if (device) device->Release();
    if (enumerator) enumerator->Release();
    if (SUCCEEDED(init)) CoUninitialize();
    return SUCCEEDED(hr);
}
bool releaseMute(int owner) {
    if (!muteOwners.count(owner)) return true;
    if (muteOwners.size() == 1 && !setSpeakerMute(false)) return false;
    muteOwners.erase(owner);
    return true;
}
}

extern "C" bool meetdesk_host_mute(int owner, bool enable) {
    std::lock_guard<std::mutex> lock(mutex);
    if (!enable) return releaseMute(owner);
    if (muteOwners.empty() && !setSpeakerMute(true)) return false;
    muteOwners.insert(owner);
    return true;
}

extern "C" bool meetdesk_privacy(int owner, const char *name, bool on) {
    std::lock_guard<std::mutex> lock(mutex);
    if (!on) return hideCurtain(owner);
    if (curtains.count(owner)) return true;
    DEVMODEA mode{};
    mode.dmSize = sizeof(mode);
    if (!name || !*name || !EnumDisplaySettingsA(name, ENUM_CURRENT_SETTINGS, &mode)) return false;
    std::promise<HWND> ready;
    auto result = ready.get_future();
    std::thread([mode, ready = std::move(ready)]() mutable {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        WNDCLASSW wc{};
        wc.lpfnWndProc = curtainProc;
        wc.hInstance = GetModuleHandleW(nullptr);
        wc.lpszClassName = L"MeetDeskPrivacyCurtain";
        if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
            ready.set_value(nullptr);
            return;
        }
        HWND hwnd = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE |
            WS_EX_LAYERED | WS_EX_TRANSPARENT, wc.lpszClassName, L"MeetDesk", WS_POPUP,
            mode.dmPosition.x, mode.dmPosition.y, mode.dmPelsWidth, mode.dmPelsHeight,
            nullptr, nullptr, wc.hInstance, nullptr);
        DWORD affinity = 0;
        if (!hwnd || !SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA) ||
            !SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE) ||
            !GetWindowDisplayAffinity(hwnd, &affinity) || affinity != WDA_EXCLUDEFROMCAPTURE) {
            if (hwnd) DestroyWindow(hwnd);
            ready.set_value(nullptr);
            return;
        }
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        UpdateWindow(hwnd);
        ready.set_value(hwnd);
        MSG msg{};
        while (GetMessageW(&msg, nullptr, 0, 0) > 0) DispatchMessageW(&msg);
    }).detach();
    auto hwnd = result.get();
    if (hwnd) curtains.emplace(owner, hwnd);
    return hwnd != nullptr;
}

extern "C" unsigned meetdesk_physical_fps_limit(const char *name) {
    Topology topology;
    if (!name || !topology.read()) return 0;
    const std::string device(name);
    const std::wstring wide(device.begin(), device.end());
    unsigned limit = 0;
    for (const auto& path : topology.paths) {
        DISPLAYCONFIG_SOURCE_DEVICE_NAME source{};
        source.header = {DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, sizeof(source), path.sourceInfo.adapterId, path.sourceInfo.id};
        if (DisplayConfigGetDeviceInfo(&source.header) != ERROR_SUCCESS ||
            _wcsicmp(source.viewGdiDeviceName, wide.c_str()) != 0) continue;
        DISPLAYCONFIG_ADAPTER_NAME adapter{};
        adapter.header = {DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME, sizeof(adapter), path.targetInfo.adapterId, 0};
        if (path.targetInfo.outputTechnology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_VIRTUAL ||
            (DisplayConfigGetDeviceInfo(&adapter.header) == ERROR_SUCCESS &&
             _wcsnicmp(adapter.adapterDevicePath, L"\\\\?\\SWD#MeetDesk#", wcslen(L"\\\\?\\SWD#MeetDesk#")) == 0)) continue;
        const auto rate = path.targetInfo.refreshRate;
        if (!rate.Denominator) continue;
        const unsigned rounded = unsigned((UINT64(rate.Numerator) + rate.Denominator / 2) / rate.Denominator);
        if (rounded >= 5 && (!limit || rounded < limit)) limit = rounded;
    }
    return limit;
}

extern "C" unsigned meetdesk_display_rate(const char *name) {
    DEVMODEA mode{};
    mode.dmSize = sizeof(mode);
    return EnumDisplaySettingsA(name, ENUM_CURRENT_SETTINGS, &mode) ? mode.dmDisplayFrequency : 0;
}

extern "C" bool meetdesk_display_supported() {
    return !driverInf().empty();
}

extern "C" const char* meetdesk_display_failure() {
    return displayFailure.c_str();
}

extern "C" bool meetdesk_display_change(int owner, bool exclusive, bool on) {
    std::lock_guard<std::mutex> lock(mutex);
    displayFailure.clear();
    auto& state = sessions[owner];
    if (!on) {
        if (!exclusive && state.exclusive) return false;
        if (exclusive && state.exclusive) {
            if (!state.previous.apply()) return false;
            SwDeviceClose(state.exclusive);
            state.exclusive = nullptr;
        } else if (!exclusive) {
            for (auto handle : state.extra) SwDeviceClose(handle.second.handle);
            state.extra.clear();
        }
        return true;
    }
    if (exclusive && state.exclusive) return true;
    for (auto& entry : sessions) if (entry.second.exclusive) return false;
    if (state.extra.size() >= 8) return false;
    DEVMODEW primary{};
    primary.dmSize = sizeof(primary);
    bool haveMode = EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &primary);
    Topology previous;
    if (!previous.read()) return false;
    auto inf = driverInf();
    if (inf.empty()) return failed("display-driver package", ERROR_FILE_NOT_FOUND);
    const bool usesMttVdd = inf.stem() == L"MttVDD";
    BOOL reboot = FALSE;
    // On a previously provisioned host PnP can bind even without elevation.
    const DWORD installError = DiInstallDriverW(nullptr, inf.c_str(), 0, &reboot) ? ERROR_SUCCESS : GetLastError();
    std::wstring instance = std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring(++serial);
    SW_DEVICE_CREATE_INFO info{};
    info.cbSize = sizeof(info);
    info.pszInstanceId = instance.c_str();
    info.pszzHardwareIds = usesMttVdd ? L"MttVDD\0" : L"MeetDeskDisplay\0";
    info.pszDeviceDescription = L"MeetDesk Virtual Display";
    info.CapabilityFlags = SWDeviceCapabilitiesDriverRequired | SWDeviceCapabilitiesRemovable |
                           SWDeviceCapabilitiesSilentInstall;
    HSWDEVICE handle = nullptr;
    MeetDeskDisplayMode preferred{primary.dmPelsWidth, primary.dmPelsHeight, primary.dmDisplayFrequency};
    for (const auto& path : previous.paths) {
        if (!haveMode || path.sourceInfo.modeInfoIdx >= previous.modes.size()) continue;
        const auto& source = previous.modes[path.sourceInfo.modeInfoIdx].sourceMode;
        if (source.position.x || source.position.y || source.width != preferred.Width || source.height != preferred.Height) continue;
        auto rate = path.targetInfo.refreshRate;
        if (rate.Numerator && rate.Denominator) {
            preferred.VSync = rate.Numerator;
            preferred.Denominator = rate.Denominator;
            break;
        }
    }
    DEVPROPERTY property{};
    property.CompKey.Key = MeetDeskPreferredModeKey;
    property.CompKey.Store = DEVPROP_STORE_SYSTEM;
    property.Type = DEVPROP_TYPE_BINARY;
    property.BufferSize = sizeof(preferred);
    property.Buffer = &preferred;
    auto completion = new std::promise<HRESULT>();
    auto ready = completion->get_future();
    const HRESULT create = SwDeviceCreate(L"MeetDesk", L"HTREE\\ROOT\\0", &info, haveMode ? 1 : 0,
        haveMode ? &property : nullptr, created, completion, &handle);
    if (FAILED(create)) {
        delete completion;
        return failed("SwDeviceCreate", create);
    }
    if (ready.wait_for(std::chrono::seconds(20)) != std::future_status::ready) {
        SwDeviceClose(handle);
        return failed("PnP device creation timeout", WAIT_TIMEOUT);
    }
    const HRESULT deviceStatus = ready.get();
    if (FAILED(deviceStatus)) {
        SwDeviceClose(handle);
        return failed("PnP device creation", deviceStatus);
    }
    auto rollback = [&] {
        SwDeviceClose(handle);
        previous.apply(false);
    };
    for (int i = 0; i < 60; ++i) {
        Topology current;
        if (current.read()) {
            for (auto path : current.paths) {
                if (!isAdapter(path, instance)) continue;
                DISPLAYCONFIG_SOURCE_DEVICE_NAME source{};
                source.header = {DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, sizeof(source), path.sourceInfo.adapterId, path.sourceInfo.id};
                if (DisplayConfigGetDeviceInfo(&source.header) != ERROR_SUCCESS) continue;
                const auto rate = path.targetInfo.refreshRate;
                bool matchesPrimary = false;
                if (haveMode && path.sourceInfo.modeInfoIdx < current.modes.size() && rate.Denominator) {
                    const auto& mode = current.modes[path.sourceInfo.modeInfoIdx].sourceMode;
                    matchesPrimary = mode.width == preferred.Width && mode.height == preferred.Height &&
                        UINT64(rate.Numerator) * preferred.Denominator == UINT64(preferred.VSync) * rate.Denominator;
                }
                if (haveMode && !matchesPrimary) {
                    DEVMODEW mode{};
                    mode.dmSize = sizeof(mode);
                    mode.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
                    mode.dmPelsWidth = primary.dmPelsWidth;
                    mode.dmPelsHeight = primary.dmPelsHeight;
                    mode.dmDisplayFrequency = primary.dmDisplayFrequency;
                    const LONG result = usesMttVdd ? changeMttVddMode(source.viewGdiDeviceName, preferred) :
                        ChangeDisplaySettingsExW(source.viewGdiDeviceName, &mode, nullptr, 0, nullptr);
                    // Keep MttVDD's active mode when it has no usable match for the primary.
                    if (result != DISP_CHANGE_SUCCESSFUL && !(usesMttVdd && result == DISP_CHANGE_BADMODE)) {
                        rollback();
                        return false;
                    }
                    if (!current.read()) { rollback(); return false; }
                    {
                        bool found = false;
                        for (const auto& updated : current.paths)
                            if (isAdapter(updated, instance)) { path = updated; found = true; break; }
                        if (!found) break;
                    }
                }
                if (!exclusive) {
                    // PnP may reactivate dormant physical targets. Supply exactly the
                    // pre-arrival paths and modes plus the new independent source.
                    if (path.sourceInfo.modeInfoIdx >= current.modes.size() ||
                        path.targetInfo.modeInfoIdx >= current.modes.size()) break;
                    Topology extended = previous;
                    auto virtualSource = current.modes[path.sourceInfo.modeInfoIdx];
                    LONG right = 0;
                    for (const auto& mode : previous.modes)
                        if (mode.infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
                            right = (std::max)(right, mode.sourceMode.position.x + LONG(mode.sourceMode.width));
                    virtualSource.sourceMode.position = {right, 0};
                    path.sourceInfo.modeInfoIdx = static_cast<UINT32>(extended.modes.size());
                    extended.modes.push_back(virtualSource);
                    extended.modes.push_back(current.modes[path.targetInfo.modeInfoIdx]);
                    path.targetInfo.modeInfoIdx = static_cast<UINT32>(extended.modes.size() - 1);
                    extended.paths.push_back(path);
                    if (!extended.apply(false)) {
                        // Allow Windows to choose compatible timings for this same set of paths.
                        const LONG result = extended.applyStatus(true);
                        if (result != ERROR_SUCCESS) { rollback(); return failed("SetDisplayConfig", result); }
                    }
                    state.extra.emplace(serial, SessionDisplays::Extra{handle, instance});
                    return true;
                }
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
                rollback();
                return false;
            }
        }
        Sleep(100);
    }
    rollback();
    return installError ? failed("DiInstallDriverW", installError)
                        : failed("Waiting for active virtual display path", WAIT_TIMEOUT);
}

extern "C" void meetdesk_display_release(int owner) {
    std::lock_guard<std::mutex> lock(mutex);
    hideCurtain(owner);
    releaseMute(owner);
    auto it = sessions.find(owner);
    if (it == sessions.end()) return;
    if (it->second.exclusive) {
        bool restored = it->second.previous.apply();
        SwDeviceClose(it->second.exclusive);
        if (!restored) SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
    }
    for (auto handle : it->second.extra) SwDeviceClose(handle.second.handle);
    sessions.erase(it);
}

extern "C" int meetdesk_extra_name(int owner, unsigned slot, char *out, unsigned capacity) {
    std::lock_guard<std::mutex> lock(mutex);
    auto session = sessions.find(owner);
    if (session == sessions.end() || slot >= session->second.extra.size()) return 0;
    auto it = std::next(session->second.extra.begin(), slot);
    Topology current;
    if (!current.read()) return 0;
    std::wstring sourceName;
    for (const auto& path : current.paths) {
        if (!isAdapter(path, it->second.instance)) continue;
        DISPLAYCONFIG_SOURCE_DEVICE_NAME source{};
        source.header = {DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, sizeof(source), path.sourceInfo.adapterId, path.sourceInfo.id};
        if (DisplayConfigGetDeviceInfo(&source.header) == ERROR_SUCCESS) sourceName = source.viewGdiDeviceName;
        break;
    }
    if (sourceName.empty()) return -1; // Disconnected or hidden by privacy mode.
    auto name = std::string(sourceName.begin(), sourceName.end());
    if (name.size() >= capacity) return 0;
    memcpy(out, name.c_str(), name.size() + 1);
    return it->first;
}

extern "C" bool meetdesk_extra_remove(int owner, int key) {
    std::lock_guard<std::mutex> lock(mutex);
    auto session = sessions.find(owner);
    if (session == sessions.end() || session->second.exclusive) return false;
    auto& extra = session->second.extra;
    auto it = extra.find(key);
    if (it == extra.end()) return false;
    const auto instance = it->second.instance;
    SwDeviceClose(it->second.handle);
    extra.erase(it);
    // SwDeviceClose starts asynchronous PnP removal. Wait for the topology that the reply describes.
    for (int attempt = 0; attempt < 60; ++attempt) {
        Topology current;
        if (current.read() && std::none_of(current.paths.begin(), current.paths.end(),
            [&](const auto& path) { return isAdapter(path, instance); })) break;
        Sleep(50);
    }
    return true;
}
