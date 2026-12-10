#pragma once

#include <QApplication>
#include <QFile>
#include <QIconEngine>
#include <QIcon>
#include <QPainter>
#include <QPalette>

inline QString controlMenuIconPath(const QString& symbol)
{
  return QStringLiteral(":/control-menu-icons/") + symbol + QStringLiteral(".png");
}

// Render the source mask at the requested device scale, including on fractional-DPI monitors.
class ControlGlyphEngine final : public QIconEngine {
public:
  ControlGlyphEngine(QIcon artwork, QColor ink, QColor disabledInk)
    : artwork(artwork), ink(ink), disabledInk(disabledInk) {}

  QIconEngine* clone() const override { return new ControlGlyphEngine(artwork, ink, disabledInk); }

  QPixmap pixmap(const QSize& size, QIcon::Mode mode, QIcon::State state) override
  {
    if (size.isEmpty()) return {};
    QPixmap result(size);
    result.fill(Qt::transparent);
    QPainter painter(&result);
    paint(&painter, result.rect(), mode, state);
    painter.end();
    return result;
  }

  void paint(QPainter* painter, const QRect& rect, QIcon::Mode mode, QIcon::State state) override
  {
    const auto palette = qApp->palette();
    QColor color = ink.isValid() ? ink : palette.color(
      mode == QIcon::Selected ? QPalette::HighlightedText : QPalette::ButtonText);
    if (mode == QIcon::Disabled) {
      if (disabledInk.isValid()) color = disabledInk;
      color.setAlphaF(color.alphaF() * 0.60);
    }
    const auto scale = painter->device()->devicePixelRatioF();
    auto pixels = artwork.pixmap(rect.size(), scale, QIcon::Normal, state);
    if (pixels.isNull()) return;
    QPainter mask(&pixels);
    mask.setCompositionMode(QPainter::CompositionMode_SourceIn);
    mask.fillRect(pixels.rect(), color);
    mask.end();
    QRect target(QPoint(), pixels.deviceIndependentSize().toSize());
    target.moveCenter(rect.center());
    painter->drawPixmap(target, pixels);
  }

private:
  QIcon artwork;
  QColor ink;
  QColor disabledInk;
};

inline QIcon bundledControlIcon(const char* symbol, bool tint = true, QColor ink = {}, QColor disabledInk = {})
{
  const auto vectorPath = QStringLiteral(":/session/") + QString::fromLatin1(symbol) + QStringLiteral(".svg");
  QIcon artwork;
  if (QFile::exists(vectorPath)) {
    artwork = QIcon(vectorPath);
  } else {
    QPixmap image(controlMenuIconPath(QString::fromLatin1(symbol)));
    image.setDevicePixelRatio(2);
    artwork = QIcon(image);
  }
  if (artwork.isNull() || !tint) return artwork;
  return QIcon(new ControlGlyphEngine(artwork, ink, disabledInk));
}
