#pragma once

#include <QIcon>
#include <QImageReader>
#include <QBuffer>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QPainter>
#include <QSettings>
#include <QLockFile>
#include <QFileInfo>
#include <QDir>
#include <QSet>

namespace QuickApps {
inline QSettings settings()
{
    return QSettings(QSettings::IniFormat, QSettings::UserScope, "MeetDesk", "quick-apps");
}

inline QJsonArray load(const QString &key)
{
    return QJsonDocument::fromJson(settings().value(key).toByteArray()).array();
}

// The picker and the device page run in different processes. Apply each edit
// to the latest pins while preserving apps added since the dialog opened.
inline bool saveEdit(const QString &key, const QJsonArray &original, const QJsonArray &edited)
{
    auto prefs = settings();
    const QFileInfo file(prefs.fileName());
    if (!file.dir().mkpath(".")) return false;
    QLockFile lock(file.absoluteFilePath() + ".edit-lock");
    if (!lock.tryLock(1000)) return false;
    prefs.sync();
    const auto latest = QJsonDocument::fromJson(prefs.value(key).toByteArray()).array();
    QSet<QString> originalIds, latestIds, savedIds;
    for (const auto app : original) originalIds.insert(app.toObject()["id"].toString());
    for (const auto app : latest) latestIds.insert(app.toObject()["id"].toString());
    QJsonArray result;
    auto append = [&](const QJsonValue &app) {
        const auto id = app.toObject()["id"].toString();
        if (!savedIds.contains(id)) {
            result.append(app);
            savedIds.insert(id);
        }
    };
    if (original.isEmpty()) {
        // The Add picker supplies only new selections, in catalog order.
        for (const auto app : latest) append(app);
        for (const auto app : edited) append(app);
    } else {
        for (const auto app : edited)
            if (latestIds.contains(app.toObject()["id"].toString())) append(app);
        for (const auto app : latest)
            if (!originalIds.contains(app.toObject()["id"].toString())) append(app);
    }
    prefs.setValue(key, QJsonDocument(result).toJson(QJsonDocument::Compact));
    prefs.sync();
    return prefs.status() == QSettings::NoError;
}

inline QIcon icon(const QJsonObject &app)
{
    const auto data = QByteArray::fromBase64(app["icon"].toString().toLatin1());
    QBuffer buffer;
    buffer.setData(data);
    buffer.open(QIODevice::ReadOnly);
    QImageReader reader(&buffer, "png");
    if (!data.isEmpty() && reader.size().isValid() && reader.size().width() <= 128 && reader.size().height() <= 128) {
        const auto image = reader.read();
        if (!image.isNull()) return QPixmap::fromImage(image);
    }
    const QString name = app["name"].toString();
    QPixmap tile(88, 88);
    tile.fill(Qt::transparent);
    QPainter p(&tile);
    p.setRenderHint(QPainter::Antialiasing);
    p.setPen(Qt::NoPen);
    p.setBrush(QColor::fromHsv(qChecksum(name.toUtf8()) % 360, 155, 175));
    p.drawRoundedRect(tile.rect(), 18, 18);
    p.setPen(Qt::white);
    QFont font = p.font();
    font.setBold(true);
    font.setPixelSize(48);
    p.setFont(font);
    p.drawText(tile.rect(), Qt::AlignCenter, name.left(1).toUpper());
    return QIcon(tile);
}
}
