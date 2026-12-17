// Standalone Linux Qt test for the private Screen widget and its wire commands.
// c++ -std=c++17 -O1 -fPIC -ffunction-sections -fdata-sections -Wl,--gc-sections tests/actual_size.cpp desktop/qt/SessionWindow.cpp $(pkg-config --cflags --libs Qt6Widgets Qt6Network Qt6Svg) -o /tmp/actual_size
// for d in 1 1.25 1.5 2; do QT_QPA_PLATFORM=offscreen QT_SCALE_FACTOR=$d /tmp/actual_size || exit 1; done
#include "../desktop/qt/RemoteWindow.cpp"
#include <cassert>

using namespace meetdesk::session;

int main(int argc, char** argv)
{
  QApplication app(argc, argv);
  QJsonObject last;
  auto* screen = new Screen(false, [&](QJsonObject event) { last = event; });
  ActualSizeViewport viewport(screen);
  screen->viewport = &viewport;
  viewport.resize(640, 360);
  viewport.show();
  app.processEvents();
  screen->frame = QImage(3840, 2160, QImage::Format_RGB32);
  screen->frame.fill(Qt::black);
  screen->setRemoteGeometry({{"width", 3840}, {"height", 2160},
                             {"x", -2560}, {"y", -40}, {"scale", 1.5}});
  auto mode = [&](Screen::Sizing value) {
    screen->sizing = value;
    screen->refreshViewport();
  };
  mode(Screen::Sizing::Actual);
  const auto bars = viewport.findChildren<QScrollBar*>();
  assert(bars.size() == 2);
  for (auto* bar : bars) {
    assert(bar->isVisible() && bar->focusPolicy() == Qt::NoFocus);
    assert(bar->value() == qRound(bar->maximum() * 0.5));
  }

  for (bool right : {false, true}) {
    for (bool bottom : {false, true}) {
      last = {};
      for (auto* bar : bars) {
        const bool end = bar->orientation() == Qt::Horizontal ? right : bottom;
        bar->setValue(end ? bar->maximum() : 0);
      }
      assert(last.isEmpty());
      const QPoint point(right ? screen->width() - 1 : 0, bottom ? screen->height() - 1 : 0);
      for (auto type : {QEvent::MouseButtonPress, QEvent::MouseButtonRelease}) {
        const bool down = type == QEvent::MouseButtonPress;
        QMouseEvent click(type, point, screen->mapToGlobal(point), Qt::LeftButton,
                          down ? Qt::LeftButton : Qt::NoButton, Qt::NoModifier);
        QApplication::sendEvent(screen, &click);
        assert(last["action"] == "mouse" && last["mask"].toInt() == (down ? 9 : 10));
        assert(last["x"].toInt() == (right ? -1 : -2560));
        assert(last["y"].toInt() == (bottom ? 1399 : -40));
      }
    }
  }

  for (auto* bar : bars) bar->setValue(bar->maximum() / 3);
  const QRect previous = screen->area();
  for (auto other : {Screen::Sizing::Fit, Screen::Sizing::Stretch}) {
    mode(other);
    assert(screen->size() == viewport.size());
    for (auto* bar : bars) assert(!bar->isVisible());
    mode(Screen::Sizing::Actual);
    assert(screen->area() == previous);
  }
  QImage saved;
  saved.swap(screen->frame);
  screen->refreshViewport();
  assert(screen->size() == viewport.size());
  saved.swap(screen->frame);
  screen->refreshViewport();
  viewport.resize(4096, 2400);
  assert(screen->size() == viewport.size());
  viewport.resize(640, 360);
  assert(screen->area() == previous);

  for (const auto size : {QSize(641, 360), QSize(640, 361)}) {
    viewport.setActualSize(size);
    for (auto* bar : bars) assert(bar->isVisible());
  }
  viewport.setActualSize({640, 360});
  assert(viewport.canvas() == viewport.rect());
  for (auto* bar : bars) assert(!bar->isVisible());
}
