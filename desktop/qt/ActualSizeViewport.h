#pragma once

#include <QScrollBar>
#include <QSignalBlocker>

namespace meetdesk::session {

// Keep the paint surface and its overlays viewport-sized even on a large desktop.
class ActualSizeViewport final : public QWidget
{
public:
  explicit ActualSizeViewport(QWidget* surface) : surface(surface)
  {
    surface->setParent(this);
    setFocusProxy(surface);
    for (auto* bar : {horizontal, vertical}) {
      bar->setFocusPolicy(Qt::NoFocus);
      connect(bar, &QScrollBar::valueChanged, this, [this, bar](int value) {
        if (bar->maximum() > 0) {
          const auto position = qreal(value) / bar->maximum();
          if (bar == horizontal) anchor.setX(position);
          else anchor.setY(position);
          this->surface->update();
        }
      });
    }
    arrange();
  }

  // Empty in fit/stretch mode or while waiting for a replacement frame.
  void setActualSize(QSize size, qreal ratio)
  {
    if (source == size && dpr == ratio) return;
    source = size;
    dpr = ratio;
    arrange();
    surface->update();
  }

  QRect pixelCanvas() const
  {
    return QRect(QPoint(qMax(0, horizontal->pageStep() - source.width()) / 2 - horizontal->value(),
                        qMax(0, vertical->pageStep() - source.height()) / 2 - vertical->value()), source);
  }

  QRectF canvas() const
  {
    const auto pixels = pixelCanvas();
    return {QPointF(pixels.topLeft()) / dpr, QSizeF(pixels.size()) / dpr};
  }

protected:
  void resizeEvent(QResizeEvent*) override { arrange(); }

private:
  static void configure(QScrollBar* bar, int length, int page, qreal position)
  {
    // Only user scrolling changes the anchor. In particular, a transient zero
    // range on reconnect or maximize must not reset it.
    const QSignalBlocker blocker(bar);
    bar->setRange(0, qMax(0, length - page));
    bar->setPageStep(page);
    bar->setSingleStep(qMax(1, page / 10));
    bar->setValue(qRound(position * bar->maximum()));
    bar->setVisible(bar->maximum() > 0);
  }

  void arrange()
  {
    const int h = horizontal->sizeHint().height();
    const int w = vertical->sizeHint().width();
    // Either bar can cause overflow on the other axis.
    bool needX = source.width() > qRound(width() * dpr);
    const bool needY = source.height() > qRound((height() - (needX ? h : 0)) * dpr);
    needX = source.width() > qRound((width() - (needY ? w : 0)) * dpr);
    const int pageX = qMax(0, width() - (needY ? w : 0));
    const int pageY = qMax(0, height() - (needX ? h : 0));
    horizontal->setGeometry(0, pageY, pageX, h);
    vertical->setGeometry(pageX, 0, w, pageY);
    // A logical step can skip a source pixel at fractional display scales.
    configure(horizontal, source.width(), qRound(pageX * dpr), anchor.x());
    configure(vertical, source.height(), qRound(pageY * dpr), anchor.y());
    surface->setGeometry(0, 0, pageX, pageY);
  }

  QWidget* surface;
  QScrollBar* horizontal = new QScrollBar(Qt::Horizontal, this);
  QScrollBar* vertical = new QScrollBar(Qt::Vertical, this);
  QSize source;
  qreal dpr = 1;
  QPointF anchor{0.5, 0.5};
};

} // namespace meetdesk::session
