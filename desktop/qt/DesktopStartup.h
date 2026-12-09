#pragma once

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QSaveFile>
#include <QSettings>
#include <QXmlStreamWriter>
#ifdef Q_OS_MACOS
#include <QProcess>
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
#endif

inline bool enabled()
{
#ifdef Q_OS_MACOS
    return QFileInfo::exists(agentPath()) && registered();
#else
    return QSettings(runKey, QSettings::NativeFormat).contains("MeetDesk");
#endif
}

inline bool setEnabled(bool enable, QString *error = nullptr)
{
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
    Q_UNUSED(error);
    QSettings run(runKey, QSettings::NativeFormat);
    if (enable) {
        args.prepend(QCoreApplication::applicationFilePath());
        // Paths cannot contain quotes. Double trailing backslashes before the closing quote.
        for (auto &arg : args) {
            arg = QDir::toNativeSeparators(arg);
            int trailing = 0;
            while (trailing < arg.size() && arg[arg.size() - trailing - 1] == '\\') ++trailing;
            arg = '"' + arg + QString(trailing, '\\') + '"';
        }
        run.setValue("MeetDesk", args.join(' '));
    } else {
        run.remove("MeetDesk");
    }
    run.sync();
    return run.status() == QSettings::NoError;
#endif
}

} // namespace DesktopStartup
