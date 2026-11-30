#include "Wallpaper.h"

#include <QBuffer>
#include <QImageReader>
#include <QProcess>
#include <QStandardPaths>
#include <QUrl>
#ifdef Q_OS_WIN
#include <qt_windows.h>
#endif

namespace {
#ifdef Q_OS_LINUX
QString setting(const QString &program, const QStringList &arguments)
{
    QProcess process;
    process.start(program, arguments);
    if (!process.waitForFinished(1500) || process.exitCode() != 0) return {};
    QString result = QString::fromUtf8(process.readAllStandardOutput()).trimmed();
    if (result.startsWith('\'') && result.endsWith('\'')) result = result.mid(1, result.size() - 2);
    return result;
}
#endif

QString wallpaperPath()
{
#ifdef Q_OS_WIN
    wchar_t path[32768] = {};
    if (SystemParametersInfoW(SPI_GETDESKWALLPAPER, 32768, path, 0))
        return QString::fromWCharArray(path);
#elif defined(Q_OS_LINUX)
    const QString desktop = qEnvironmentVariable("XDG_CURRENT_DESKTOP").toLower();
    if (desktop.contains("kde")) {
        // Plasma stores the current image separately for each activity and display.
        for (const auto &name : {"qdbus6", "qdbus-qt6", "qdbus"}) {
            const auto tool = QStandardPaths::findExecutable(name);
            if (tool.isEmpty()) continue;
            const auto uri = setting(tool, {"org.kde.plasmashell", "/PlasmaShell",
                "org.kde.PlasmaShell.evaluateScript",
                "var d = desktopsForActivity(currentActivity()).filter(function(d){return d.screen === 0;})[0];"
                "if (d) {d.currentConfigGroup = ['Wallpaper', d.wallpaperPlugin, 'General']; print(d.readConfig('Image', ''));}"});
            if (!uri.isEmpty()) return uri.startsWith("file:") ? QUrl(uri).toLocalFile() : uri;
        }
        return {};
    }
    if (desktop.contains("xfce")) {
        const QStringList args{"-c", "xfce4-desktop"};
        const auto keys = setting("xfconf-query", args + QStringList{"-l"}).split('\n');
        for (const auto &key : keys)
            if (key.endsWith("/workspace0/last-image")) return setting("xfconf-query", args + QStringList{"-p", key});
        return {};
    }
    const bool mate = desktop.contains("mate");
    const QString schema = mate ? "org.mate.background" : desktop.contains("cinnamon")
        ? "org.cinnamon.desktop.background" : "org.gnome.desktop.background";
    QString path;
    if (setting("gsettings", {"get", "org.gnome.desktop.interface", "color-scheme"}) == "prefer-dark")
        path = setting("gsettings", {"get", schema, "picture-uri-dark"});
    if (path.isEmpty())
        path = setting("gsettings", {"get", schema, mate ? "picture-filename" : "picture-uri"});
    return path.startsWith("file:") ? QUrl(path).toLocalFile() : path;
#endif
    return {};
}
}

QByteArray desktopWallpaperPreview()
{
    const auto path = wallpaperPath();
    if (path.isEmpty()) return {};
    QImageReader reader(path);
    reader.setAutoTransform(true);
    const auto size = reader.size();
    if (!size.isValid()) return {};
    if (size.width() > 640 || size.height() > 640)
        reader.setScaledSize(size.scaled(640, 640, Qt::KeepAspectRatio));
    const auto image = reader.read();
    for (int quality : {72, 45, 25}) {
        QBuffer buffer;
        buffer.open(QIODevice::WriteOnly);
        if (image.save(&buffer, "JPEG", quality) && buffer.size() <= 72 * 1024)
            return buffer.data();
    }
    return {};
}
