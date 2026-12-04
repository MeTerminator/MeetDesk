#pragma once

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QSaveFile>
#include <QSettings>
#include <QXmlStreamWriter>

namespace DesktopStartup {

#ifdef Q_OS_MACOS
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
    return QFileInfo::exists(agentPath());
#else
    return QSettings(runKey, QSettings::NativeFormat).contains("MeetDesk");
#endif
}

inline bool setEnabled(bool enable)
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
    if (!enable) return !QFileInfo::exists(path) || QFile::remove(path);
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
    const auto bundle = QDir::cleanPath(QCoreApplication::applicationDirPath() + "/../..");
    const QStringList command = QStringList{"/usr/bin/open", "-g", "-a", bundle, "--args"} + args;
    for (const auto &arg : command) xml.writeTextElement("string", arg);
    xml.writeEndDocument();
    return !xml.hasError() && file.commit();
#else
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
