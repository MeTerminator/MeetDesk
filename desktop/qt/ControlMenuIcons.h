#pragma once

#include <QApplication>
#include <QIcon>
#include <QFile>
#include <QPainter>
#include <QPalette>

inline QString controlMenuIconPath(const QString& symbol)
{
  return QStringLiteral(":/control-menu-icons/") + symbol + QStringLiteral(".png");
}

inline QIcon bundledControlIcon(const char* symbol, bool tint = true, QColor color = qApp->palette().color(QPalette::WindowText))
{
#ifdef Q_OS_WIN
  Q_UNUSED(tint);
  Q_UNUSED(color);
  const auto path = QStringLiteral(":/session/") + QString::fromLatin1(symbol) + QStringLiteral(".svg");
  return QFile::exists(path) ? QIcon(path) : QIcon();
#else
  QPixmap image(controlMenuIconPath(QString::fromLatin1(symbol)));
  if (image.isNull())
    return {};
  if (tint) {
    QPainter painter(&image);
    painter.setCompositionMode(QPainter::CompositionMode_SourceIn);
    painter.fillRect(image.rect(), color);
  }
  image.setDevicePixelRatio(2);
  return QIcon(image);
#endif
}
