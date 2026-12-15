#define UNICODE
#define _UNICODE
#include <windows.h>
#include <sddl.h>
#include <setupapi.h>
#include <filesystem>
#include <string>
#include <shlobj.h>
#include <userenv.h>
#include <wtsapi32.h>
#include <mutex>
#include <map>
#include <set>
#include <thread>

namespace {
constexpr wchar_t serviceName[] = L"MeetDeskDevices";
SERVICE_STATUS_HANDLE statusHandle;
HANDLE stopEvent;
HANDLE logonEvent;
std::mutex logonMutex;
std::set<DWORD> pendingLogons;

void queueLogon(DWORD session) {
    if (!session) return;
    std::lock_guard<std::mutex> lock(logonMutex);
    pendingLogons.insert(session);
    SetEvent(logonEvent);
}

void report(DWORD state, DWORD error = ERROR_SUCCESS) {
    SERVICE_STATUS status{};
    status.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
    status.dwCurrentState = state;
    status.dwControlsAccepted = state == SERVICE_RUNNING
        ? SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN | SERVICE_ACCEPT_SESSIONCHANGE : 0;
    status.dwWin32ExitCode = error;
    SetServiceStatus(statusHandle, &status);
}

DWORD WINAPI control(DWORD code, DWORD event, void* data, void*) {
    if (code == SERVICE_CONTROL_STOP || code == SERVICE_CONTROL_SHUTDOWN) {
        report(SERVICE_STOP_PENDING);
        SetEvent(stopEvent);
    } else if (code == SERVICE_CONTROL_SESSIONCHANGE) {
        if (event == WTS_SESSION_LOGON && data)
            queueLogon(static_cast<WTSSESSION_NOTIFICATION*>(data)->dwSessionId);
    } else if (code != SERVICE_CONTROL_INTERROGATE) return ERROR_CALL_NOT_IMPLEMENTED;
    return NO_ERROR;
}

void logError(const wchar_t* operation, DWORD error) {
    auto source = RegisterEventSourceW(nullptr, serviceName);
    if (source) {
        auto message = std::wstring(operation) + L" (Win32 " + std::to_wstring(error) + L")";
        const wchar_t* strings[] = {message.c_str()};
        ReportEventW(source, EVENTLOG_ERROR_TYPE, 0, 1, nullptr, 1, 0, strings, nullptr);
        DeregisterEventSource(source);
    }
}

// Preserve the user's profile while keeping executable and plugin search paths
// under machine control for the elevated logon process.
DWORD dashboardEnvironment(HANDLE user, std::wstring& environment) {
    struct IgnoreCase {
        bool operator()(const std::wstring& a, const std::wstring& b) const {
            return _wcsicmp(a.c_str(), b.c_str()) < 0;
        }
    };
    std::map<std::wstring, std::wstring, IgnoreCase> values;
    for (HANDLE token : {static_cast<HANDLE>(nullptr), user}) {
        void* block = nullptr;
        if (!CreateEnvironmentBlock(&block, token, FALSE)) return GetLastError();
        for (auto p = static_cast<const wchar_t*>(block); *p; p += wcslen(p) + 1) {
            const auto equals = wcschr(p, L'=');
            if (!equals || equals == p) continue;
            std::wstring key(p, equals);
            if (token) {
                bool profile = false;
                for (auto name : {L"APPDATA", L"LOCALAPPDATA", L"USERPROFILE", L"USERNAME",
                                  L"USERDOMAIN", L"HOMEDRIVE", L"HOMEPATH", L"TEMP", L"TMP"})
                    if (!_wcsicmp(key.c_str(), name)) profile = true;
                if (!profile) continue;
            }
            values[key] = equals + 1;
        }
        DestroyEnvironmentBlock(block);
    }
    for (const auto& entry : values) {
        environment += entry.first + L"=" + entry.second;
        environment.push_back(0);
    }
    return ERROR_SUCCESS;
}

bool sameUser(HANDLE token, const std::wstring& sid) {
    if (sid.empty()) return false;
    alignas(TOKEN_USER) BYTE buffer[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE];
    DWORD size = 0;
    if (!GetTokenInformation(token, TokenUser, buffer, sizeof(buffer), &size)) return false;
    PWSTR actual = nullptr;
    if (!ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(buffer)->User.Sid, &actual))
        return false;
    const bool matches = sid == actual;
    LocalFree(actual);
    return matches;
}

DWORD launchDashboard(const std::filesystem::path& root, DWORD session, const std::wstring& installerSid) {
    HANDLE user = nullptr;
    if (!WTSQueryUserToken(session, &user)) return GetLastError();
    TOKEN_ELEVATION_TYPE elevation{};
    DWORD bytes = 0;
    DWORD error = ERROR_SUCCESS;
    if (!GetTokenInformation(user, TokenElevationType, &elevation, sizeof(elevation), &bytes))
        error = GetLastError();
    if (!error && elevation == TokenElevationTypeLimited) {
        TOKEN_LINKED_TOKEN linked{};
        if (GetTokenInformation(user, TokenLinkedToken, &linked, sizeof(linked), &bytes)) {
            CloseHandle(user);
            user = linked.LinkedToken;
        } else error = GetLastError();
    }
    DWORD tokenSession = 0;
    if (!error && !GetTokenInformation(user, TokenSessionId, &tokenSession, sizeof(tokenSession), &bytes))
        error = GetLastError();
    if (!error && tokenSession != session) error = ERROR_INVALID_DATA;
    std::wstring environment;
    if (!error) error = dashboardEnvironment(user, environment);
    if (!error) {
        const auto exe = root / L"MeetDesk.exe";
        auto command = L"\"" + exe.wstring() + L"\"";
        if (!sameUser(user, installerSid)) command += L" --installed-logon";
        wchar_t desktop[] = L"winsta0\\default";
        STARTUPINFOW startup{sizeof(startup)};
        startup.lpDesktop = desktop;
        PROCESS_INFORMATION child{};
        if (CreateProcessAsUserW(user, exe.c_str(), command.data(), nullptr, nullptr, FALSE,
                CREATE_UNICODE_ENVIRONMENT, environment.data(), root.c_str(), &startup, &child)) {
            CloseHandle(child.hThread);
            CloseHandle(child.hProcess);
        } else error = GetLastError();
    }
    CloseHandle(user);
    return error;
}

void launchWithRetry(const std::filesystem::path& root, DWORD session, const std::wstring& installerSid) {
    if (!session || WaitForSingleObject(stopEvent, 0) != WAIT_TIMEOUT) return;
    auto error = launchDashboard(root, session, installerSid);
    for (int retry = 0; retry < 10 &&
         (error == ERROR_NO_TOKEN || error == ERROR_PIPE_NOT_CONNECTED); ++retry) {
        if (WaitForSingleObject(stopEvent, 500) != WAIT_TIMEOUT) return;
        error = launchDashboard(root, session, installerSid);
    }
    if (error && error != ERROR_NO_TOKEN) logError(L"Launch installed client", error);
}

void logonWorker(std::filesystem::path root, std::wstring installerSid) {
    WTS_SESSION_INFOW* sessions = nullptr;
    DWORD count = 0;
    if (WTSEnumerateSessionsW(WTS_CURRENT_SERVER_HANDLE, 0, 1, &sessions, &count)) {
        for (DWORD i = 0; i < count; ++i)
            if (sessions[i].State == WTSActive) launchWithRetry(root, sessions[i].SessionId, installerSid);
        WTSFreeMemory(sessions);
    }
    HANDLE events[] = {stopEvent, logonEvent};
    while (WaitForMultipleObjects(2, events, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
        std::set<DWORD> sessionsToStart;
        {
            std::lock_guard<std::mutex> lock(logonMutex);
            sessionsToStart.swap(pendingLogons);
        }
        for (auto session : sessionsToStart) launchWithRetry(root, session, {});
    }
}

DWORD serve(const std::wstring& installerSid) {
    PWSTR programs = nullptr;
    if (FAILED(SHGetKnownFolderPath(FOLDERID_ProgramFilesX64, 0, nullptr, &programs)))
        return ERROR_PATH_NOT_FOUND;
    const auto root = std::filesystem::path(programs) / L"MeetDesk";
    CoTaskMemFree(programs);

    report(SERVICE_RUNNING);
    std::thread dashboards(logonWorker, root, installerSid);
    SetupSetNonInteractiveMode(TRUE);
    const auto display = root / L"display-driver";
    auto inf = display / L"MeetDeskDisplay.inf";
    if (GetFileAttributesW(inf.c_str()) == INVALID_FILE_ATTRIBUTES) inf = display / L"MttVDD.inf";
    if (!SetupCopyOEMInfW(inf.c_str(), nullptr, SPOST_PATH, 0, nullptr, 0, nullptr, nullptr))
        logError(L"Stage display driver", GetLastError());
    else if (inf.filename() == L"MttVDD.inf") {
        constexpr auto key = L"SOFTWARE\\MikeTheTech\\VirtualDisplayDriver";
        for (auto name : {L"CURSORMAXX", L"CURSORMAXY", L"ALPHACURSORSUPPORT", L"HARDWARECURSOR"}) {
            const bool minimum = name[0] == L'C';
            DWORD value = minimum ? 128 : 1;
            DWORD current = 0, bytes = sizeof(current);
            if (RegGetValueW(HKEY_LOCAL_MACHINE, key, name, RRF_RT_REG_DWORD, nullptr, &current, &bytes)
                == ERROR_SUCCESS && (minimum ? current >= value : current == value)) continue;
            const auto rc = RegSetKeyValueW(HKEY_LOCAL_MACHINE, key, name, REG_DWORD, &value, sizeof(value));
            if (rc) logError(L"Configure virtual display cursor", rc);
        }
    }

    const auto error = WaitForSingleObject(stopEvent, INFINITE) == WAIT_FAILED ? GetLastError() : ERROR_SUCCESS;
    SetEvent(stopEvent);
    dashboards.join();
    return error;
}

void WINAPI serviceMain(DWORD argc, wchar_t** argv) {
    statusHandle = RegisterServiceCtrlHandlerExW(serviceName, control, nullptr);
    if (!statusHandle) return;
    stopEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!stopEvent) { report(SERVICE_STOPPED, GetLastError()); return; }
    // SCM start arguments are transient. Never persist the installer's launch preference.
    const std::wstring installerSid = argc == 3 && wcscmp(argv[1], L"--show-after-install") == 0
        ? argv[2] : L"";
    logonEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    DWORD error = logonEvent ? serve(installerSid) : GetLastError();
    if (error) logError(L"Device service", error);
    report(SERVICE_STOPPED, error);
    if (logonEvent) CloseHandle(logonEvent);
    CloseHandle(stopEvent);
}
}

int main() {
    SERVICE_TABLE_ENTRYW table[] = {{const_cast<wchar_t*>(serviceName), serviceMain}, {nullptr, nullptr}};
    return StartServiceCtrlDispatcherW(table) ? 0 : 1;
}
