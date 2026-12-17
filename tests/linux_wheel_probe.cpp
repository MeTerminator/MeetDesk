// Run inside the test desktop. F6-F8 test keyboard focus. Escape closes all panels.
// c++ -std=c++17 -fPIC tests/linux_wheel_probe.cpp $(pkg-config --cflags --libs Qt6Widgets) -o wheel-probe
#include <QtWidgets>
#include <cstdio>

class Panel final : public QWidget {
public:
  explicit Panel(QScreen* output)
  {
    setWindowFlags(Qt::FramelessWindowHint);
    setAttribute(Qt::WA_DeleteOnClose);
    setScreen(output);
    setGeometry(output->geometry());
    connect(qApp, &QGuiApplication::screenRemoved, this, [this, output](QScreen* removed) {
      if (removed == output) close();
    });
    auto* clock = new QTimer(this);
    connect(clock, &QTimer::timeout, this, [this] { update(); });
    clock->start(1000);
    showFullScreen();
  }

protected:
  void wheelEvent(QWheelEvent* event) override
  {
    const auto angle = event->angleDelta();
    const auto pixel = event->pixelDelta();
    record(event->modifiers().testFlag(Qt::ControlModifier) ? "ctrl+wheel" : "wheel",
           event->position(), event->globalPosition(), angle, pixel);
  }

  void mousePressEvent(QMouseEvent* event) override
  {
    record("press", event->position(), event->globalPosition());
  }

  void keyPressEvent(QKeyEvent* event) override
  {
    if (event->key() == Qt::Key_Escape) QApplication::closeAllWindows();
    else if (!recordTestKey(event, "down")) QWidget::keyPressEvent(event);
  }

  void keyReleaseEvent(QKeyEvent* event) override
  {
    if (!recordTestKey(event, "up")) QWidget::keyReleaseEvent(event);
  }

  void paintEvent(QPaintEvent*) override
  {
    QPainter p(this);
    p.fillRect(rect(), screen() == qApp->primaryScreen() ? QColor("#223458") : QColor("#115f5e"));
    p.setPen(Qt::white);
    p.setFont(QFont("Sans", 20));
    const auto title = QString("%1   %2 × %3   %4%   %5")
        .arg(screen()->name()).arg(width()).arg(height())
        .arg(qRound(devicePixelRatioF() * 100)).arg(QTime::currentTime().toString("HH:mm:ss"));
    p.drawText(rect(), Qt::AlignCenter, title + "\n" + lastEvent + "\n" + lastKey);
    if (!lastEvent.isEmpty()) p.drawEllipse(marker, 10, 10);
  }

private:
  QString lastEvent;
  QString lastKey;
  QPoint marker;

  bool recordTestKey(QKeyEvent* event, const char* direction)
  {
    // Limit the log to the designated test keys, never typed text.
    if (event->key() < Qt::Key_F6 || event->key() > Qt::Key_F8) return false;
    lastKey = QString("F%1 %2").arg(event->key() - Qt::Key_F1 + 1).arg(direction);
    if (event->isAutoRepeat()) lastKey += " repeat";
    std::printf("%s %s\n", qPrintable(screen()->name()), qPrintable(lastKey));
    std::fflush(stdout);
    update();
    return true;
  }

  void record(const char* kind, QPointF local, QPointF global, QPoint angle = {}, QPoint pixel = {})
  {
    marker = local.toPoint();
    const auto point = global.toPoint();
    lastEvent = QString("%1 (%2, %3)   angle (%4, %5)   pixel (%6, %7)")
        .arg(kind).arg(point.x()).arg(point.y()).arg(angle.x()).arg(angle.y())
        .arg(pixel.x()).arg(pixel.y());
    std::printf("%s %s\n", qPrintable(screen()->name()), qPrintable(lastEvent));
    std::fflush(stdout);
    update();
  }
};

int main(int argc, char** argv)
{
  QApplication app(argc, argv);
  const auto openPanel = [](QScreen* output) { new Panel(output); };
  QObject::connect(&app, &QGuiApplication::screenAdded, &app, openPanel);
  for (auto* output : app.screens()) openPanel(output);
  return app.exec();
}
