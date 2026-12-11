#pragma once

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QSaveFile>
#include <QSettings>
#include <QXmlStreamWriter>
#include <QProcess>
#ifdef Q_OS_WIN
#include <QProcessEnvironment>
#include <qt_windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shlwapi.h>
#endif
#ifdef Q_OS_MACOS
#include <QStorageInfo>
#include <unistd.h>
#endif

namespace DesktopStartup {

#ifdef Q_OS_MACOS
inline QString domain()
{
    return QStringLiteral("gui/%1").arg(getuid());
}

inline const QString label = QStringLiteral("com.meetdesk.client");

inline bool launchctl(const QStringList &arguments, QString *error = nullptr)
{
    QProcess process;
    process.start("/bin/launchctl", arguments);
    const bool ok = process.waitForFinished(5000) && process.exitStatus() == QProcess::NormalExit
                    && process.exitCode() == 0;
    if (!ok && error) {
        *error = QString::fromUtf8(process.readAllStandardError()).trimmed();
        if (error->isEmpty()) *error = process.errorString();
    }
    return ok;
}

inline bool registered()
{
    return launchctl({"print", domain() + "/" + label});
}

inline QString agentPath()
{
    return QDir::home().filePath("Library/LaunchAgents/com.meetdesk.client.plist");
}
#else
inline const QString runKey = QStringLiteral("HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Run");

inline bool installedClient()
{
    PWSTR programs = nullptr;
    if (FAILED(SHGetKnownFolderPath(FOLDERID_ProgramFilesX64, 0, nullptr, &programs)))
        return false;
    const QDir installDir(QDir::fromNativeSeparators(QString::fromWCharArray(programs)) + "/MeetDesk");
    CoTaskMemFree(programs);
    return installDir.filePath("MeetDesk.exe").compare(QCoreApplication::applicationFilePath(),
                                                      Qt::CaseInsensitive) == 0
        && QFileInfo::exists(installDir.filePath("meetdesk-devices.exe"));
}

inline bool matchesBackgroundEntry(const QString &command)
{
    if (command.isEmpty()) return false;
    int count = 0;
    auto argv = CommandLineToArgvW(reinterpret_cast<LPCWSTR>(command.utf16()), &count);
    if (!argv) return false;
    const bool matches = count >= 2
        && QDir::fromNativeSeparators(QString::fromWCharArray(argv[0])).compare(
               QCoreApplication::applicationFilePath(), Qt::CaseInsensitive) == 0
        && QString::fromWCharArray(argv[1]) == "--background";
    LocalFree(argv);
    return matches;
}

inline bool elevatedAdministrator(bool *known)
{
    *known = false;
    HANDLE token;
    TOKEN_ELEVATION elevation{};
    DWORD returned = 0;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return false;
    const bool queried = GetTokenInformation(token, TokenElevation, &elevation, sizeof(elevation), &returned);
    CloseHandle(token);
    *known = queried;
    if (!queried) return false;
    return elevation.TokenIsElevated && IsUserAnAdmin();
}

inline bool relaunchAsAdministrator()
{
    const auto exe = QDir::toNativeSeparators(QCoreApplication::applicationFilePath()).toStdWString();
    SHELLEXECUTEINFOW launch{};
    launch.cbSize = sizeof(launch);
    launch.fMask = SEE_MASK_NOASYNC;
    launch.lpVerb = L"runas";
    launch.lpFile = exe.c_str();
    launch.lpParameters = PathGetArgsW(GetCommandLineW());
    launch.nShow = SW_SHOWNORMAL;
    return ShellExecuteExW(&launch);
}

inline bool hasLinkedAdministratorToken()
{
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return false;
    TOKEN_ELEVATION_TYPE type{};
    DWORD bytes = 0;
    const bool limited = GetTokenInformation(token, TokenElevationType, &type, sizeof(type), &bytes)
                         && type == TokenElevationTypeLimited;
    CloseHandle(token);
    return limited;
}

inline int startupTask(const QString &operation, const QString &args = {}, QString *error = nullptr)
{
    QFile script(":/startup/WindowsStartup.ps1");
    if (!script.open(QIODevice::ReadOnly)) return -1;
    wchar_t systemDir[MAX_PATH];
    const auto size = GetSystemDirectoryW(systemDir, MAX_PATH);
    if (!size || size >= MAX_PATH) return -1;
    QProcess process;
    auto env = QProcessEnvironment::systemEnvironment();
    env.insert("MEETDESK_STARTUP_OPERATION", operation);
    env.insert("MEETDESK_STARTUP_EXE", QDir::toNativeSeparators(QCoreApplication::applicationFilePath()));
    env.insert("MEETDESK_STARTUP_ARGS", args);
    process.setProcessEnvironment(env);
    process.start(QString::fromWCharArray(systemDir) + "/WindowsPowerShell/v1.0/powershell.exe",
                  {"-NoProfile", "-NonInteractive", "-Command", QString::fromUtf8(script.readAll())});
    const int result = process.waitForFinished(10000) && process.exitStatus() == QProcess::NormalExit
                       ? process.exitCode() : -1;
    if (result != 0 && error) {
        *error = QString::fromUtf8(process.readAllStandardError()).trimmed();
        if (error->isEmpty()) *error = process.errorString();
    }
    return result;
}
#endif

inline bool enabled()
{
#ifdef Q_OS_MACOS
    return QFileInfo::exists(agentPath()) && registered();
#else
    if (installedClient())
        return QSettings("MeetDesk", "Client").value("startAtLogon", true).toBool();
    return matchesBackgroundEntry(QSettings(runKey, QSettings::NativeFormat).value("MeetDesk").toString())
        || startupTask("query") == 0;
#endif
}

inline bool setEnabled(bool enable, QString *error = nullptr)
{
#ifdef Q_OS_WIN
    if (installedClient()) {
        QSettings settings("MeetDesk", "Client");
        settings.setValue("startAtLogon", enable);
        settings.sync();
        return settings.status() == QSettings::NoError;
    }
#endif
    QStringList args{"--background"};
    const auto original = QCoreApplication::arguments().mid(1);
    for (int i = 0; i < original.size(); ++i) {
        if (original[i] == "--portable")
            args << original[i];
        else if ((original[i] == "--data-dir" || original[i] == "--engine" || original[i] == "--ca")
                 && i + 1 < original.size()) {
            args << original[i];
            args << QFileInfo(original[++i]).absoluteFilePath();
        }
    }
#ifdef Q_OS_MACOS
    const auto path = agentPath();
    const auto service = domain() + "/" + label;
    if (!enable) {
        if (registered() && !launchctl({"bootout", service}, error)) return false;
        return !QFileInfo::exists(path) || QFile::remove(path);
    }
    const auto bundle = QDir::cleanPath(QCoreApplication::applicationDirPath() + "/../..");
    if ((bundle.startsWith("/Volumes/") && QStorageInfo(bundle).isReadOnly())
        || bundle.contains("/AppTranslocation/")) {
        if (error) *error = "请先将 MeetDesk 拖入「应用程序」，从那里打开后再开启自启动。";
        return false;
    }
    if (registered() && !launchctl({"bootout", service}, error)) return false;
    if (!QDir().mkpath(QFileInfo(path).absolutePath())) return false;
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly)) return false;
    QXmlStreamWriter xml(&file);
    xml.writeStartDocument();
    xml.writeStartElement("plist");
    xml.writeAttribute("version", "1.0");
    xml.writeStartElement("dict");
    xml.writeTextElement("key", "Label");
    xml.writeTextElement("string", "com.meetdesk.client");
    xml.writeTextElement("key", "RunAtLoad");
    xml.writeEmptyElement("true");
    xml.writeTextElement("key", "ProgramArguments");
    xml.writeStartElement("array");
    const QStringList command = QStringList{"/usr/bin/open", "-g", "-a", bundle, "--args"} + args;
    for (const auto &arg : command) xml.writeTextElement("string", arg);
    xml.writeEndDocument();
    if (xml.hasError() || !file.commit()) return false;
    return launchctl({"enable", service}, error) && launchctl({"bootstrap", domain(), path}, error)
        && registered();
#else
    QSettings run(runKey, QSettings::NativeFormat);
    if (enable) {
        // Paths cannot contain quotes. Double trailing backslashes before the closing quote.
        for (auto &arg : args) {
            arg = QDir::toNativeSeparators(arg);
            int trailing = 0;
            while (trailing < arg.size() && arg[arg.size() - trailing - 1] == '\\') ++trailing;
            arg = '"' + arg + QString(trailing, '\\') + '"';
        }
        const QString arguments = args.join(' ');
        const int result = startupTask("enable", arguments, error);
        if (result == 2) {
            const auto exe = QDir::toNativeSeparators(QCoreApplication::applicationFilePath());
            run.setValue("MeetDesk", '"' + exe + "\" " + arguments);
            run.sync();
            return run.status() == QSettings::NoError && matchesBackgroundEntry(run.value("MeetDesk").toString());
        }
        if (result != 0) return false;
    } else if (startupTask("disable", {}, error) != 0) return false;
    run.remove("MeetDesk");
    run.sync();
    return run.status() == QSettings::NoError;
#endif
}

} // namespace DesktopStartup
