#define UNICODE
#define _UNICODE
#include <windows.h>
#include <bcrypt.h>
#include <msiquery.h>
#include <sddl.h>
#include <shlobj.h>
#include <taskschd.h>
#include <tlhelp32.h>
#include <wincred.h>
#include <wrl/client.h>
#include <filesystem>
#include <fstream>
#include <string>
#include <system_error>

namespace fs = std::filesystem;
using Microsoft::WRL::ComPtr;

namespace {
void check(HRESULT hr, const char* operation = "MeetDesk installer") {
    if (FAILED(hr)) throw std::system_error(hr, std::system_category(), operation);
}

std::wstring property(MSIHANDLE session, const wchar_t* name) {
    DWORD length = 0;
    wchar_t empty = 0;
    UINT result = MsiGetPropertyW(session, name, &empty, &length);
    if (result == ERROR_SUCCESS) return {};
    if (result != ERROR_MORE_DATA) throw std::system_error(result, std::system_category());
    std::wstring value(length + 1, L'\0');
    ++length;
    check(HRESULT_FROM_WIN32(MsiGetPropertyW(session, name, value.data(), &length)));
    value.resize(length);
    return value;
}

fs::path folder(REFKNOWNFOLDERID id, HANDLE user = nullptr) {
    PWSTR path = nullptr;
    check(SHGetKnownFolderPath(id, KF_FLAG_DONT_VERIFY, user, &path));
    fs::path result(path);
    CoTaskMemFree(path);
    return result;
}

struct Handle {
    HANDLE value = nullptr;
    ~Handle() { if (value && value != INVALID_HANDLE_VALUE) CloseHandle(value); }
};

struct Key {
    HKEY value = nullptr;
    ~Key() { if (value) RegCloseKey(value); }
};

struct Bstr {
    BSTR value;
    explicit Bstr(const wchar_t* text) : value(SysAllocString(text)) {
        if (!value) throw std::bad_alloc();
    }
    ~Bstr() { SysFreeString(value); }
};

std::wstring installerUser(MSIHANDLE session) {
    const auto sid = property(session, L"CustomActionData");
    PSID parsed = nullptr;
    if (!ConvertStringSidToSidW(sid.c_str(), &parsed)) throw std::runtime_error("Invalid user SID");
    LocalFree(parsed);
    return sid;
}

void removePortableRun(const std::wstring& sid) {
    Key run;
    const auto path = sid + L"\\Software\\Microsoft\\Windows\\CurrentVersion\\Run";
    auto status = RegOpenKeyExW(HKEY_USERS, path.c_str(), 0, KEY_QUERY_VALUE, &run.value);
    if (status != ERROR_FILE_NOT_FOUND && status != ERROR_PATH_NOT_FOUND) {
        check(HRESULT_FROM_WIN32(status), "Read legacy MeetDesk Run key");
        wchar_t command[32768];
        DWORD size = sizeof(command);
        status = RegGetValueW(run.value, nullptr, L"MeetDesk", RRF_RT_REG_SZ, nullptr, command, &size);
        if (status != ERROR_FILE_NOT_FOUND) {
            check(HRESULT_FROM_WIN32(status), "Read legacy MeetDesk Run entry");
            int argc = 0;
            auto argv = CommandLineToArgvW(command, &argc);
            const bool owned = argv && argc >= 2 && !_wcsicmp(fs::path(argv[0]).filename().c_str(), L"MeetDesk.exe")
                && !wcscmp(argv[1], L"--background");
            LocalFree(argv);
            if (owned) {
                Key writable;
                check(HRESULT_FROM_WIN32(RegOpenKeyExW(HKEY_USERS, path.c_str(), 0, KEY_SET_VALUE,
                                                       &writable.value)), "Open legacy MeetDesk Run entry");
                check(HRESULT_FROM_WIN32(RegDeleteValueW(writable.value, L"MeetDesk")), "Remove legacy MeetDesk Run entry");
            }
        }
    }
}

void removePortableTask(const std::wstring& sid) {
    ComPtr<ITaskService> scheduler;
    check(CoCreateInstance(CLSID_TaskScheduler, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&scheduler)));
    VARIANT empty{};
    check(scheduler->Connect(empty, empty, empty, empty));
    ComPtr<ITaskFolder> root;
    check(scheduler->GetFolder(Bstr(L"\\").value, &root));
    Bstr name((L"MeetDesk Logon " + sid).c_str());
    ComPtr<IRegisteredTask> task;
    auto hr = root->GetTask(name.value, &task);
    if (hr == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND)) return;
    check(hr, "Find legacy MeetDesk logon task");
    hr = root->DeleteTask(name.value, 0);
    if (hr != HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND)) check(hr, "Remove legacy MeetDesk logon task");
}

void stopInstalledProcesses() {
    const auto root = folder(FOLDERID_ProgramFilesX64) / L"MeetDesk";
    const wchar_t* paths[] = {L"MeetDesk.exe", L"meetdesk-core.exe", L"meetdesk-rustdesk.exe",
        L"streaming\\sunshine\\meetdesk-sunshine.exe", L"streaming\\moonlight\\meetdesk-moonlight.exe"};
    // Stop supervisors before their children. Verify and terminate using the same handle.
    for (auto path : paths) {
        const auto target = root / path;
        Handle snapshot{CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)};
        if (snapshot.value == INVALID_HANDLE_VALUE) check(HRESULT_FROM_WIN32(GetLastError()));
        PROCESSENTRY32W entry{sizeof(entry)};
        if (!Process32FirstW(snapshot.value, &entry)) check(HRESULT_FROM_WIN32(GetLastError()));
        do {
            if (_wcsicmp(entry.szExeFile, target.filename().c_str())) continue;
            Handle process{OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE | SYNCHRONIZE,
                                       FALSE, entry.th32ProcessID)};
            if (!process.value) continue;
            wchar_t image[32768];
            DWORD size = ARRAYSIZE(image);
            if (!QueryFullProcessImageNameW(process.value, 0, image, &size) || _wcsicmp(image, target.c_str())) continue;
            if (!TerminateProcess(process.value, 0) && WaitForSingleObject(process.value, 0) != WAIT_OBJECT_0)
                check(HRESULT_FROM_WIN32(GetLastError()));
            if (WaitForSingleObject(process.value, 10000) != WAIT_OBJECT_0)
                throw std::runtime_error("MeetDesk process is still running");
        } while (Process32NextW(snapshot.value, &entry));
    }
}

void purgeUserData(const std::wstring& expectedSid) {
    Handle user;
    if (!OpenThreadToken(GetCurrentThread(), TOKEN_QUERY | TOKEN_DUPLICATE | TOKEN_IMPERSONATE, TRUE, &user.value)) {
        if (GetLastError() != ERROR_NO_TOKEN ||
            !OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY | TOKEN_DUPLICATE, &user.value))
            check(HRESULT_FROM_WIN32(GetLastError()));
    }
    BYTE storage[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE];
    DWORD bytes = 0;
    if (!GetTokenInformation(user.value, TokenUser, storage, sizeof(storage), &bytes))
        check(HRESULT_FROM_WIN32(GetLastError()));
    PWSTR sid = nullptr;
    if (!ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(storage)->User.Sid, &sid))
        check(HRESULT_FROM_WIN32(GetLastError()));
    bool sameUser = expectedSid == sid;
    LocalFree(sid);
    if (!sameUser) throw std::runtime_error("Uninstall user changed");
    const auto roaming = folder(FOLDERID_RoamingAppData, user.value) / L"MeetDesk";
    const auto local = folder(FOLDERID_LocalAppData, user.value) / L"MeetDesk";
    // Device keys select separate Credential Manager entries for installed and portable profiles.
    std::ifstream key(roaming / L"device-key", std::ios::binary);
    if (key) {
        std::string value(std::istreambuf_iterator<char>(key), {});
        BYTE digest[32];
        if (BCryptHash(BCRYPT_SHA256_ALG_HANDLE, nullptr, 0,
                       reinterpret_cast<PUCHAR>(value.data()), static_cast<ULONG>(value.size()),
                       digest, sizeof(digest)) < 0) throw std::runtime_error("Cannot hash device key");
        const wchar_t hex[] = L"0123456789abcdef";
        std::wstring target;
        for (auto byte : digest) { target += hex[byte >> 4]; target += hex[byte & 15]; }
        target += L".com.meetdesk.client.login";
        if (!CredDeleteW(target.c_str(), CRED_TYPE_GENERIC, 0) && GetLastError() != ERROR_NOT_FOUND)
            check(HRESULT_FROM_WIN32(GetLastError()));
        key.close();
    }
    fs::remove_all(roaming);
    fs::remove_all(local);
    Key current;
    check(HRESULT_FROM_WIN32(RegOpenCurrentUser(KEY_WRITE | KEY_READ, &current.value)));
    for (auto path : {L"Software\\MeetDesk\\Client", L"Software\\MeetDesk\\MeetDesk"}) {
        auto status = RegDeleteTreeW(current.value, path);
        if (status != ERROR_FILE_NOT_FOUND && status != ERROR_PATH_NOT_FOUND) check(HRESULT_FROM_WIN32(status));
    }
}

template<class Action> UINT perform(MSIHANDLE session, Action action, bool migratingStartup = false) {
    try { action(); return ERROR_SUCCESS; }
    catch (const std::exception& error) {
        MSIHANDLE record = MsiCreateRecord(0);
        const auto* system = dynamic_cast<const std::system_error*>(&error);
        if (migratingStartup && system && system->code().value() == E_ACCESSDENIED) {
            std::string warning = std::string(error.what()) +
                " Disable the old portable MeetDesk logon entry in Windows if it is still enabled.";
            MsiRecordSetStringA(record, 0, warning.c_str());
            MsiProcessMessage(session, INSTALLMESSAGE_WARNING, record);
            MsiCloseHandle(record);
            return ERROR_SUCCESS;
        }
        MsiRecordSetStringA(record, 0, error.what());
        MsiProcessMessage(session, INSTALLMESSAGE_ERROR, record);
        MsiCloseHandle(record);
        return ERROR_INSTALL_FAILURE;
    }
}
}

#define ACTION(name) extern "C" __declspec(dllexport) UINT __stdcall name(MSIHANDLE session)

ACTION(MigrateStartup) {
    return perform(session, [&] { removePortableRun(installerUser(session)); }, true);
}

ACTION(RemoveLogonTask) {
    return perform(session, [&] {
        HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) check(hr);
        struct Apartment { bool owned; ~Apartment() { if (owned) CoUninitialize(); } } apartment{SUCCEEDED(hr)};
        removePortableTask(installerUser(session));
    }, true);
}

ACTION(StartInstalledService) {
    return perform(session, [] {
        struct ServiceHandle {
            SC_HANDLE value;
            ~ServiceHandle() { if (value) CloseServiceHandle(value); }
        };
        ServiceHandle manager{OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT)};
        if (!manager.value) check(HRESULT_FROM_WIN32(GetLastError()), "Open service manager");
        ServiceHandle service{OpenServiceW(manager.value, L"MeetDeskDevices", SERVICE_START)};
        if (!service.value) check(HRESULT_FROM_WIN32(GetLastError()), "Open MeetDeskDevices");
        if (!StartServiceW(service.value, 0, nullptr)) {
            DWORD error = GetLastError();
            if (error != ERROR_SERVICE_ALREADY_RUNNING)
                check(HRESULT_FROM_WIN32(error), "Start MeetDeskDevices");
        }
    });
}

ACTION(StopClients) {
    return perform(session, [] { stopInstalledProcesses(); });
}

ACTION(ChooseUserData) {
    MSIHANDLE record = MsiCreateRecord(0);
    MsiRecordSetStringW(record, 0, L"是否保留当前用户的 MeetDesk 数据（包括登录信息、设备配置和设置）？");
    int answer = MsiProcessMessage(session, static_cast<INSTALLMESSAGE>(
        INSTALLMESSAGE_USER | MB_YESNOCANCEL | MB_ICONQUESTION | MB_DEFBUTTON1), record);
    MsiCloseHandle(record);
    if (answer == IDCANCEL) return ERROR_INSTALL_USEREXIT;
    if (answer == IDNO) return MsiSetPropertyW(session, L"PurgeMeetDeskData", L"1");
    return ERROR_SUCCESS;
}

ACTION(RemoveUserData) {
    return perform(session, [&] { purgeUserData(property(session, L"CustomActionData")); });
}
