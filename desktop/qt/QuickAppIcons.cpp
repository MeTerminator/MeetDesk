#include "QuickApps.h"

#include <QCache>
#include <QDirIterator>
#include <QFileIconProvider>
#include <QStandardPaths>

namespace QuickApps {
namespace {

QHash<QString, QString> installedApps()
{
    QHash<QString, QString> files;
    auto roots = QStandardPaths::standardLocations(QStandardPaths::ApplicationsLocation);
#ifdef Q_OS_MACOS
    roots << "/Applications" << QDir::home().filePath("Applications") << "/System/Applications";
#endif
    roots.removeDuplicates();
    for (const auto &root : roots) {
#ifdef Q_OS_MACOS
        // Look inside suite folders (such as Utilities), never inside app bundles.
        auto indexFolder = [&](const QDir &dir) {
            for (const auto &app : dir.entryInfoList({"*.app"}, QDir::Dirs))
                files.insert(app.completeBaseName().toCaseFolded(), app.absoluteFilePath());
        };
        indexFolder(QDir(root));
        for (const auto &folder : QDir(root).entryInfoList(QDir::Dirs | QDir::NoDotAndDotDot))
            if (!folder.fileName().endsWith(".app", Qt::CaseInsensitive))
                indexFolder(QDir(folder.absoluteFilePath()));
#elif defined(Q_OS_WIN)
        QDirIterator it(root, {"*.lnk"}, QDir::Files, QDirIterator::Subdirectories);
        while (it.hasNext()) {
            const auto app = it.nextFileInfo();
            files.insert(app.completeBaseName().toCaseFolded(), app.absoluteFilePath());
        }
#else
        QDirIterator it(root, {"*.desktop"}, QDir::Files, QDirIterator::Subdirectories);
        while (it.hasNext()) {
            QSettings entry(it.next(), QSettings::IniFormat);
            entry.beginGroup("Desktop Entry");
            const auto icon = entry.value("Icon").toString();
            if (!icon.isEmpty()) files.insert(entry.value("Name").toString().toCaseFolded(), icon);
        }
#endif
    }
    return files;
}

QIcon clientIcon(const QString &name)
{
    static const QHash<QString, QString> artwork{
        {"123云盘", "123pan.png"}, {"123pan", "123pan.png"},
        {"amd software", "amd.svg"}, {"amd software: adrenalin edition", "amd.svg"},
        {"antigravity", "antigravity.png"}, {"bandizip", "bandizip.png"},
        {"chatgpt", "chatgpt.png"}, {"google chrome", "chrome.svg"},
        {"flclash", "flclash.png"}, {"excel", "excel.svg"}, {"onenote", "onenote.svg"},
        {"outlook", "outlook.svg"}, {"powerpoint", "powerpoint.svg"}, {"word", "word.svg"}
    };
    QString key = name.simplified().toCaseFolded();
    QString product = key;
    if (product.startsWith("microsoft ")) product.remove(0, 10);
    const auto resource = artwork.value(product);
    if (!resource.isEmpty()) return QIcon(":/quick-app-icons/" + resource);

    static const auto installed = installedApps();
    const auto file = installed.value(key);
    if (!file.isEmpty()) {
#if defined(Q_OS_MACOS) || defined(Q_OS_WIN)
        static QFileIconProvider provider;
        const auto icon = provider.icon(QFileInfo(file));
#else
        const auto icon = QDir::isAbsolutePath(file) ? QIcon(file) : QIcon::fromTheme(file);
#endif
        if (!icon.isNull()) return icon;
    }
    return QIcon(":/quick-app-icons/application.svg");
}
}

QIcon icon(const QJsonObject &app)
{
    const auto encoded = app["icon"].toString();
    if (!encoded.isEmpty() && encoded.size() <= 128 * 1024) {
        QBuffer buffer;
        buffer.setData(QByteArray::fromBase64(encoded.toLatin1()));
        buffer.open(QIODevice::ReadOnly);
        QImageReader reader(&buffer, "png");
        const auto size = reader.size();
        if (!size.isEmpty() && size.width() <= 128 && size.height() <= 128) {
            const auto image = reader.read();
            if (!image.isNull()) return QPixmap::fromImage(image);
        }
    }
    const auto name = app["name"].toString();
    static QCache<QString, QIcon> cache(512);
    if (const auto *existing = cache.object(name)) return *existing;
    const auto result = clientIcon(name);
    cache.insert(name, new QIcon(result));
    return result;
}
}
