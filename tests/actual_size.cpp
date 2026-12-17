// Run with Qt on PATH: cmake --build <qt-build> --config Release --target check-actual-size
// c++ -std=c++17 -O1 -fPIC -ffunction-sections -fdata-sections -Wl,--gc-sections tests/actual_size.cpp desktop/qt/SessionWindow.cpp $(pkg-config --cflags --libs Qt6Widgets Qt6Network Qt6Svg) -o /tmp/actual_size
// for d in 1 1.25 1.5 1.75 2; do QT_QPA_PLATFORM=offscreen QT_SCALE_FACTOR=$d /tmp/actual_size || exit 1; done
#include "../desktop/qt/RemoteWindow.cpp"
#include <QThread>
#include <cassert>
#include <cstdio>
#ifdef NDEBUG
#error "This test requires assertions"
#endif

using namespace meetdesk::session;

// Feed viewer events directly. Ignore pipe notifications (including stdin EOF).
class ReconnectWindow final : public RemoteWindow
{
public:
  explicit ReconnectWindow(bool viewOnly = true) : RemoteWindow("test", viewOnly) {}
  using RemoteWindow::receive;
  using RemoteWindow::showFrame;
  using SessionWindow::status;
  void customEvent(QEvent*) override {}
};

static void checkRestoredDisplay()
{
  const QJsonObject selected{{"device", "portal-42"}, {"name", "DP-2"},
                             {"x", 1280}, {"y", 0}, {"width", 1280}, {"height", 720}};
  auto other = selected;
  other["name"] = "DP-1";
  auto moved = selected;
  moved["device"] = "portal-67";
  moved["x"] = -1024;
  moved["width"] = 1024;
  // Both the old rectangle and the old node now belong to a different output.
  assert(restoredDisplayIndex(selected, {other, moved}) == 1);
  assert(restoredDisplayIndex(selected, {moved, other}) == 0);
  assert(restoredDisplayIndex(selected, {other}) == -1);
  assert(restoredDisplayIndex(selected, {moved, selected}) == -1);
  auto legacy = selected;
  legacy["name"] = legacy.value("device");
  auto recycled = legacy;
  recycled["x"] = 0;
  auto fresh = legacy;
  fresh["device"] = "portal-77";
  fresh["name"] = fresh.value("device");
  assert(restoredDisplayIndex(legacy, {recycled, fresh}) == 1);
  assert(restoredDisplayIndex(legacy, {legacy, fresh}) == -1);
  auto x11 = selected;
  x11["device"] = "DP-2";
  auto resized = x11;
  resized["width"] = 1920;
  assert(restoredDisplayIndex(x11, {selected, resized}) == 1);
}

#ifndef Q_OS_MACOS
static void checkDisplayRestoreFrames(QApplication& app, bool viewOnly)
{
  ReconnectWindow window(viewOnly);
  window.show();
  const QJsonObject peer{{"event", "peer"}, {"platform", "Linux"}};
  const QJsonObject primary{{"event", "display"}, {"index", 0}};
  const QJsonObject secondary{{"event", "display"}, {"index", 1}};
  const QJsonObject displays{{"event", "displays"}, {"items", QJsonArray{
    QJsonObject{{"device", "DP-1"}, {"width", 1280}, {"height", 720}, {"scale", 1}},
    QJsonObject{{"device", "DP-2"}, {"x", 1280}, {"width", 1920}, {"height", 1080}, {"scale", 1}}
  }}};
  window.receive(primary);
  window.receive(displays);
  window.receive(peer);
  app.processEvents();
  auto* tabs = window.findChild<QTabBar*>();
  assert(tabs && tabs->count() == 2);
  Screen* surface = nullptr;
  for (auto* widget : window.findChildren<QWidget*>())
    if (auto* screen = dynamic_cast<Screen*>(widget)) surface = screen;
  assert(surface && (window.focusWidget() == surface) == !viewOnly);
  surface->setLocalImeDisabled(false);
  const auto imeEnabled = [&] { return surface->testAttribute(Qt::WA_InputMethodEnabled); };
  assert(!imeEnabled()); // A handshake alone must not start local composition.
  tabs->setFocus();
  tabs->tabBarClicked(1);
  assert((window.focusWidget() == surface) == !viewOnly);
  window.receive(secondary);
  QImage old(1920, 1080, QImage::Format_RGB32);
  old.fill(Qt::green);
  window.showFrame(old);
  assert(surface->frame == old);
  assert(imeEnabled() == !viewOnly);

  window.receive({{"event", "message"}, {"kind", "error"},
                  {"title", "Connection Error"}, {"text", "Timeout"}});
  assert(!imeEnabled());
  surface->setLocalImeDisabled(true);
  surface->setLocalImeDisabled(false);
  assert(!imeEnabled());
  window.receive(primary);
  window.receive(displays);
  window.receive(peer);
  QImage wrong(1280, 720, QImage::Format_RGB32);
  wrong.fill(Qt::red);
  window.showFrame(wrong);
  assert(surface->frame == old);
  window.receive(secondary);
  assert(surface->frame == old && surface->remote.x() == 1280);
  assert(!imeEnabled());
  QImage restored(old.size(), old.format());
  restored.fill(Qt::blue);
  window.showFrame(restored);
  assert(surface->frame == restored);
  assert(imeEnabled() == !viewOnly);
  surface->setLocalImeDisabled(true);

  // The host removes the preferred display while only a single static
  // frame of its remaining monitor is available.
  window.receive({{"event", "message"}, {"kind", "error"},
                  {"title", "Connection Error"}, {"text", "Timeout"}});
  window.receive(primary);
  window.receive(displays);
  window.receive(peer);
  window.showFrame(wrong);
  assert(surface->frame == restored);
  window.receive({{"event", "displays"},
                  {"items", QJsonArray{displays["items"].toArray().at(0)}}});
  assert(surface->frame == wrong && surface->remote.x() == 0);
  assert(!imeEnabled());
  surface->setLocalImeDisabled(false);

  // The user clicks the primary tab while the automatic request for DP-2
  // is still in flight. A late reply must not enable input on DP-2.
  window.receive({{"event", "message"}, {"kind", "error"},
                  {"title", "Connection Error"}, {"text", "Timeout"}});
  window.receive(primary);
  window.receive(displays);
  window.receive(peer);
  window.showFrame(wrong);
  tabs->tabBarClicked(0);
  window.receive(secondary);
  window.showFrame(restored);
  assert(surface->frame == wrong);
  window.receive(primary);
  window.showFrame(old);
  assert(surface->frame == old && surface->remote.x() == 0);

  // If the host coalesces both requests and confirms the primary directly,
  // its cached static frame is still valid.
  assert(imeEnabled() == !viewOnly);
  tabs->tabBarClicked(1);
  assert(!imeEnabled());
  window.receive(secondary);
  assert(!imeEnabled());
  window.showFrame(restored);
  assert(imeEnabled() == !viewOnly);
  window.receive({{"event", "message"}, {"kind", "error"},
                  {"title", "Connection Error"}, {"text", "Timeout"}});
  window.receive(primary);
  window.receive(displays);
  window.receive(peer);
  window.showFrame(wrong);
  tabs->tabBarClicked(0);
  window.receive(primary);
  assert(surface->frame == wrong && surface->remote.x() == 0);

  // A new output takes DP-2's old slot before its acknowledgement.
  tabs->tabBarClicked(1);
  window.receive(secondary);
  window.showFrame(restored);
  window.receive({{"event", "message"}, {"kind", "error"},
                  {"title", "Connection Error"}, {"text", "Timeout"}});
  window.receive(primary);
  window.receive(displays);
  window.receive(peer);
  auto reordered = displays["items"].toArray();
  reordered.insert(1, QJsonObject{{"device", "DP-3"}, {"x", -1280},
                                  {"width", 1280}, {"height", 720}, {"scale", 1}});
  window.receive({{"event", "displays"}, {"items", reordered}});
  window.receive(secondary);
  window.showFrame(wrong);
  assert(surface->frame == restored);
  window.receive({{"event", "display"}, {"index", 2}});
  window.showFrame(old);
  assert(surface->frame == old && surface->remote.x() == 1280);

  // The restore acknowledgement arrives before video. A newer selection
  // must keep the late DP-2 frame from opening the input gate.
  window.receive({{"event", "message"}, {"kind", "error"},
                  {"title", "Connection Error"}, {"text", "Timeout"}});
  window.receive(primary);
  window.receive(displays);
  window.receive(peer);
  window.receive(secondary);
  tabs->tabBarClicked(0);
  window.showFrame(restored);
  assert(surface->frame == old);
  window.receive(primary);
  window.showFrame(wrong);
  assert(surface->frame == wrong && surface->remote.x() == 0);

  // Two manual switches can also cross before either is acknowledged.
  tabs->tabBarClicked(1);
  tabs->tabBarClicked(0);
  window.receive(secondary);
  window.showFrame(restored);
  assert(surface->frame == wrong);
  window.receive(primary);
  window.showFrame(old);
  assert(surface->frame == old && surface->remote.x() == 0);
}

static void checkDisplayTabs(QApplication& app)
{
  ReconnectWindow window;
  window.show();
  window.resize(640, 400);
  const QJsonArray items{QJsonObject{{"device", "portal-46"}, {"name", "Meta-0"}},
                         QJsonObject{{"device", "portal-49"}, {"name", "Meta-1"}}};
  window.receive({{"event", "displays"}, {"items", items}});
  window.receive({{"event", "display"}, {"index", 1}});
  app.processEvents();
  auto* tabs = window.findChild<QTabBar*>();
  assert(tabs && tabs->count() == 2);
  const auto full = tabs->tabToolTip(1);
  assert(full.contains("Meta-1") && tabs->accessibleTabName(1) == full);
  assert(tabs->tabText(0) == "1" && tabs->tabText(1) == "2");
  window.resize(1024, 640);
  app.processEvents();
  assert(tabs->tabText(1) == full);
  window.resize(640, 400);
  app.processEvents();
  assert(tabs->currentIndex() == 1 && tabs->tabText(1) == "2");
  const QJsonObject connected{{"event", "connection"}, {"direct", true}, {"secured", true}};
  window.receive(connected);
  window.receive({{"event", "peer"}, {"platform", "Linux"}});
  auto* bar = window.findChild<QWidget*>("sessionBar");
  assert(bar);
  QToolButton* network = nullptr;
  for (auto* button : bar->findChildren<QToolButton*>())
    if (button->accessibleName().startsWith("网络状态")) network = button;
  assert(network && network->toolTip().contains("直连"));
  window.receive({{"event", "grantPending"}});
  assert(network->toolTip().contains("直连"));
  window.receive({{"event", "message"}, {"kind", "error"},
                  {"title", "Connection Error"}, {"text", "Timeout"}});
  assert(network->toolTip().contains("正在重连"));
  assert(!network->accessibleName().contains("加密"));
  window.receive({{"event", "grantUpdated"}});
  window.receive({{"event", "connection"}, {"direct", false}, {"secured", true}});
  assert(network->toolTip().contains("中继") && network->accessibleName().contains("加密"));
}
#endif

static void checkReconnectLayout(QApplication& app)
{
  ReconnectWindow window;
  window.show();
  const QJsonObject peer{{"event", "peer"}, {"platform", "Linux"}};
  const QJsonObject timeout{{"event", "message"}, {"kind", "error"},
                            {"title", "Connection Error"}, {"text", "Timeout"}};
  QImage frame(1920, 1080, QImage::Format_RGB32);
  frame.fill(Qt::black);
  const QJsonObject portal{{"event", "message"}, {"kind", "nook-nocancel-hasclose"},
                           {"title", "Wayland"},
                           {"text", "Please Select the screen to be shared(Operate on the peer side)."}};
  window.receive(portal);
  assert(window.status->text().contains("正在准备 Wayland"));
  window.receive(peer);
  window.showFrame(frame);
  window.resize(640, 400);
  app.processEvents();
  const auto content = window.centralWidget();
  auto* layout = content->layout();
  auto* viewport = layout->itemAt(layout->count() - 1)->widget();
  Screen* surface = nullptr;
  for (auto* child : viewport->children())
    if (auto* screen = dynamic_cast<Screen*>(child)) surface = screen;
  assert(surface);
  const auto initial = viewport->geometry();
  assert(!initial.isEmpty());
  const auto check = [&](bool visible) {
    app.processEvents();
    assert(viewport->geometry() == initial);
    assert(window.status->isHidden());
    bool notice = false;
    for (auto* label : viewport->findChildren<QLabel*>("sessionToast"))
      notice |= label->isVisible() && !label->text().isEmpty();
    assert(notice == visible);
  };
  check(false);
  window.receive(timeout);
  check(true);
  window.receive({{"event", "message"}, {"kind", "meetdesk-connection-stage"}, {"text", "Relay"}});
  check(true);
  // Wayland reports initialization even when the previous selection is reusable.
  window.receive(portal);
  check(true);
  const auto notices = viewport->findChildren<QLabel*>("sessionToast");
  assert(std::any_of(notices.begin(), notices.end(), [](const QLabel* label) {
    return label->isVisible() && label->text().contains("正在准备 Wayland");
  }));
  window.receive({{"event", "grantPending"}});
  // A late frame from a different output must not replace the frozen image.
  QImage late(1280, 720, QImage::Format_RGB32);
  late.fill(Qt::red);
  window.showFrame(late);
  assert(surface->frame == frame);
  check(true);
  window.receive(peer);
  window.showFrame(frame);
  check(true);
  // A lease outage alone must still allow live frames to reach the screen.
  window.showFrame(late);
  assert(surface->frame == late);
  window.receive({{"event", "grantResumed"}});
  check(false);
  window.receive(timeout);
  window.receive(peer);
  check(true);
  // Renewal can resume after the handshake but before the first live frame.
  window.receive({{"event", "grantPending"}});
  window.receive({{"event", "grantResumed"}});
  check(true);
  assert(std::any_of(notices.begin(), notices.end(), [](const QLabel* label) {
    return label->isVisible() && label->text().contains("等待新画面");
  }));
  const auto checkCountdown = [&](int seconds) {
    window.receive(timeout);
    check(true);
    assert(std::any_of(notices.begin(), notices.end(), [seconds](const QLabel* label) {
      return label->isVisible() && label->text().contains(QString("%1 秒后自动重连").arg(seconds));
    }));
    window.receive(peer);
  };
  // Repeated handshakes without video should not reset retry backoff.
  for (int delay : {2, 4, 8, 15, 15}) checkCountdown(delay);
  assert(surface->frame == late);
  window.showFrame(frame);
  assert(surface->frame == frame);
  check(false);
  checkCountdown(1);
}

static void checkImeCommits()
{
  QStringList sent;
  Screen screen(false, [&](QJsonObject command) {
    assert(command["action"] == "text");
    sent.append(command["text"].toString());
  });
  auto commit = [&](const QString& text) {
    QInputMethodEvent event;
    event.setCommitString(text);
    QApplication::sendEvent(&screen, &event);
  };
  screen.setPeerPlatform("Linux");
  commit(QStringLiteral("未连接"));
  screen.setFrameReady(true);
  commit(QStringLiteral("连接"));
  QInputMethodEvent preedit(QStringLiteral("zhong"), {});
  QApplication::sendEvent(&screen, &preedit);
  screen.setFrameReady(false);
  commit(QStringLiteral("中"));
  screen.setFrameReady(true);
  commit(QStringLiteral("重连"));
  screen.setLocalImeDisabled(true);
  commit(QStringLiteral("禁用"));
  assert(sent == QStringList({QStringLiteral("连接"), QStringLiteral("重连")}));
}

static void checkHeldInput(Screen* screen, QJsonObject& last)
{
  const auto backspace = [&](bool down, bool repeat) {
    last = {};
    QKeyEvent event(down ? QEvent::KeyPress : QEvent::KeyRelease,
                    Qt::Key_Backspace, Qt::NoModifier, 14, 0, 0, {}, repeat);
    QApplication::sendEvent(screen, &event);
  };
  for (bool focusLost : {false, true}) {
    backspace(true, false);
    assert(last["key"] == "VK_BACK" && last["down"].toBool());
    backspace(false, true);
    assert(last.isEmpty());
    backspace(true, true);
    assert(last["down"].toBool());
    if (focusLost) {
      QFocusEvent lost(QEvent::FocusOut);
      QApplication::sendEvent(screen, &lost);
      assert(last["key"] == "VK_BACK" && last["down"] == false);
    } else {
      screen->resetInput(); // First frame after reconnect.
    }
    backspace(true, true);
    assert(last.isEmpty());
    backspace(false, false);
    assert(last.isEmpty());
  }
  backspace(true, false);
  assert(last["down"].toBool());
  backspace(false, false);
  assert(last["key"] == "VK_BACK" && last["down"] == false);

  const auto accent = [&](bool repeat) {
    last = {};
    QKeyEvent event(QEvent::KeyPress, Qt::Key_E, Qt::NoModifier, QStringLiteral("é"), repeat);
    QApplication::sendEvent(screen, &event);
  };
  accent(false);
  assert(last["action"] == "text");
  accent(true);
  assert(last["text"] == QStringLiteral("é"));
  screen->resetInput();
  accent(true);
  assert(last.isEmpty());

  const auto left = [&](bool down) {
    last = {};
    const QPointF point = screen->area().center();
    QMouseEvent event(down ? QEvent::MouseButtonPress : QEvent::MouseButtonRelease,
                      point, screen->mapToGlobal(point), Qt::LeftButton,
                      down ? Qt::LeftButton : Qt::NoButton, Qt::NoModifier);
    QApplication::sendEvent(screen, &event);
  };
  left(true);
  assert(last["mask"].toInt() == 9);
  screen->resetInput();
  left(false);
  assert(last.isEmpty());
  left(true);
  assert(last["mask"].toInt() == 9);
  left(false);
  assert(last["mask"].toInt() == 10);

  const auto ctrl = [&](bool down) {
    QKeyEvent event(down ? QEvent::KeyPress : QEvent::KeyRelease, Qt::Key_Control,
                    down ? Qt::NoModifier : Qt::ControlModifier);
    QApplication::sendEvent(screen, &event);
  };
  const auto chord = [&](bool down) {
    last = {};
    QKeyEvent event(down ? QEvent::KeyPress : QEvent::KeyRelease,
                    Qt::Key_Backspace, Qt::ControlModifier);
    QApplication::sendEvent(screen, &event);
  };
  ctrl(true);
  screen->resetInput();
  // On some keyboards a repeated modifier press omits its own flag.
  QKeyEvent repeatedCtrl(QEvent::KeyPress, Qt::Key_Control, Qt::ControlModifier, {}, true);
  QApplication::sendEvent(screen, &repeatedCtrl);
  chord(true);
  assert(last.isEmpty());
  chord(false);
  assert(last.isEmpty());
  const QPointF center = screen->area().center();
  QWheelEvent zoom(center, screen->mapToGlobal(center), {}, {0, 120},
                   Qt::NoButton, Qt::ControlModifier, Qt::NoScrollPhase, false);
  QApplication::sendEvent(screen, &zoom);
  assert(last.isEmpty());
  for (const bool down : {true, false}) {
    QMouseEvent click(down ? QEvent::MouseButtonPress : QEvent::MouseButtonRelease,
                      center, screen->mapToGlobal(center), Qt::LeftButton,
                      down ? Qt::LeftButton : Qt::NoButton, Qt::ControlModifier);
    QApplication::sendEvent(screen, &click);
    assert(last.isEmpty());
  }
  ctrl(false);
  assert(last.isEmpty());
  ctrl(true);
  chord(true);
  assert(last["down"].toBool() && last["key"] == "VK_BACK");
  chord(false);
  ctrl(false);

  for (const auto flag : {Qt::ControlModifier, Qt::AltModifier, Qt::ShiftModifier, Qt::MetaModifier}) {
    // The press may have gone to another widget before the new frame.
    screen->resetInput(flag);
    last = {};
    QWheelEvent scroll(center, screen->mapToGlobal(center), {0, 17}, {},
                       Qt::NoButton, flag, Qt::ScrollUpdate, false);
    QApplication::sendEvent(screen, &scroll);
    assert(last.isEmpty());
    // If another window got the release, the next unmodified click works.
    left(true);
    assert(last["mask"] == 9);
    left(false);
    assert(last["mask"] == 10);
    QApplication::sendEvent(screen, &scroll);
    assert(last["mask"] == 4);
  }
}

static void checkWheel(Screen* screen, QJsonObject& last, const int& moves)
{
  const auto wheel = [&](QPoint angle, QPoint pixel = {}, Qt::KeyboardModifiers mods = {},
                         Qt::ScrollPhase phase = Qt::NoScrollPhase) {
    last = {};
    const QPointF point = screen->rect().center();
    QWheelEvent event(point, screen->mapToGlobal(point), pixel, angle, Qt::NoButton, mods, phase, false);
    QApplication::sendEvent(screen, &event);
  };
  screen->resetInput();
  const int initialMoves = moves;
  for (int i = 0; i < 3; ++i) {
    wheel({0, 30});
    assert(last.isEmpty());
    assert(moves == initialMoves);
  }
  wheel({0, 30});
  assert(last["mask"] == 3 && last["y"] == 1);
  assert(moves == initialMoves + 1);
  wheel({-60, 180});
  assert(last["x"] == 0 && last["y"] == 1);
  assert(moves == initialMoves + 1);
  wheel({-60, 60});
  assert(last["x"] == -1 && last["y"] == 1);
  wheel({0, -90});
  assert(last.isEmpty());
  screen->resetInput();
  wheel({0, -30});
  assert(last.isEmpty());
  wheel({0, -90}, {}, Qt::ControlModifier);
  assert(last.isEmpty());
  wheel({0, -30}, {}, Qt::ControlModifier);
  assert(last["mask"] == 3 && last["y"] == -1);
  wheel({0, 90});
  wheel({}, {}, {}, Qt::ScrollEnd);
  assert(last.isEmpty());
  wheel({0, 30});
  assert(last.isEmpty());
  wheel({0, 120}, {4, -17});
  assert(last["mask"] == 4 && last["x"] == 4 && last["y"] == -17);
  wheel({0, 90});
  assert(last.isEmpty());
  // A scale-only change invalidates both the pointer and the partial step.
  const auto rect = screen->remote;
  const auto scale = screen->remoteScale;
  QJsonObject geometry{{"x", rect.x()}, {"y", rect.y()}, {"width", rect.width()},
                       {"height", rect.height()}, {"scale", scale + 0.25}};
  screen->setRemoteGeometry(geometry);
  const int beforePixel = moves;
  wheel({0, 30});
  assert(last.isEmpty() && moves == beforePixel);
  wheel({}, {0, 12});
  assert(last["mask"] == 4 && moves == beforePixel + 1);
  wheel({}, {0, 12});
  assert(last["mask"] == 4 && moves == beforePixel + 1);
  geometry["scale"] = scale;
  screen->setRemoteGeometry(geometry);
  screen->resetInput();

  // Windows wheel events may have no phase markers. Each interruption
  // must discard the old 90 units, but keep the new 30 for the next step.
  auto interrupted = [&](auto interrupt, Qt::KeyboardModifiers mods = {}) {
    wheel({-90, 90}, {}, mods);
    assert(last.isEmpty());
    interrupt();
    wheel({-30, 30}, {}, mods);
    assert(last.isEmpty());
    wheel({-90, 90}, {}, mods);
    assert(last["mask"] == 3 && last["x"] == -1 && last["y"] == 1);
  };
  interrupted([] { QThread::msleep(420); });
  interrupted([&] {
    QEvent leave(QEvent::Leave);
    QApplication::sendEvent(screen, &leave);
  });
  interrupted([&] {
    const QPointF point = screen->rect().center();
    for (const bool down : {true, false}) {
      QMouseEvent event(down ? QEvent::MouseButtonPress : QEvent::MouseButtonRelease,
                        point, screen->mapToGlobal(point), Qt::LeftButton,
                        down ? Qt::LeftButton : Qt::NoButton, Qt::NoModifier);
      QApplication::sendEvent(screen, &event);
    }
  });
  const auto ctrl = [&](bool down) {
    QKeyEvent event(down ? QEvent::KeyPress : QEvent::KeyRelease, Qt::Key_Control,
                    down ? Qt::NoModifier : Qt::ControlModifier);
    QApplication::sendEvent(screen, &event);
  };
  ctrl(true);
  interrupted([&] { ctrl(false); ctrl(true); }, Qt::ControlModifier);
  ctrl(false);
  screen->resetInput();
}

int main(int argc, char** argv)
{
  QApplication app(argc, argv);
  checkImeCommits();
  checkRestoredDisplay();
#ifndef Q_OS_MACOS
  checkDisplayTabs(app);
  checkDisplayRestoreFrames(app, true);
  checkDisplayRestoreFrames(app, false);
#endif
  checkReconnectLayout(app);
  QJsonObject last;
  int moves = 0;
  auto* screen = new Screen(false, [&](QJsonObject event) {
    if (event["action"] == "mouse" && event["mask"] == 0) ++moves;
    last = event;
  });
  ActualSizeViewport viewport(screen);
  screen->viewport = &viewport;
  viewport.resize(640, 360);
  viewport.show();
  app.processEvents();
  const auto ratio = screen->devicePixelRatioF();
  std::printf("Testing actual size at scale %g\n", ratio);
  if (qEnvironmentVariableIsSet("QT_SCALE_FACTOR"))
    assert(qFuzzyCompare(ratio, qEnvironmentVariable("QT_SCALE_FACTOR").toDouble()));
  screen->frame = QImage(3840, 2160, QImage::Format_RGB32);
  screen->frame.fill(Qt::black);
  screen->setRemoteGeometry({{"width", 3840}, {"height", 2160},
                             {"x", -2560}, {"y", -40}, {"scale", 1.5}});
  auto mode = [&](Screen::Sizing value) {
    screen->sizing = value;
    screen->refreshViewport();
  };
  mode(Screen::Sizing::Actual);
  checkHeldInput(screen, last);
  checkWheel(screen, last, moves);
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
      const auto dpr = screen->devicePixelRatioF();
      const QPointF point(right ? (qRound(screen->width() * dpr) - 1) / dpr : 0,
                          bottom ? (qRound(screen->height() * dpr) - 1) / dpr : 0);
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
  const QRectF previous = screen->area();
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
    viewport.setActualSize(size, 1);
    for (auto* bar : bars) assert(bar->isVisible());
  }
  viewport.setActualSize({640, 360}, 1);
  assert(viewport.canvas() == viewport.rect());
  for (auto* bar : bars) assert(!bar->isVisible());

  // Unaligned dimensions must not turn 1:1 into a resampled image.
  screen->frame = QImage(1366, 769, QImage::Format_RGB32);
  for (int y = 0; y < screen->frame.height(); ++y)
    for (int x = 0; x < screen->frame.width(); ++x)
      screen->frame.setPixel(x, y, qRgb(x % 256, y % 256, (x + y) % 2 ? 255 : 0));
  screen->refreshViewport();
  for (bool end : {false, true}) {
    for (auto* bar : bars) bar->setValue(end ? bar->maximum() : 0);
    const auto image = screen->grab().toImage();
    const QPoint offset = end ? QPoint(screen->frame.width() - image.width(),
                                       screen->frame.height() - image.height()) : QPoint();
    assert(!image.isNull());
    for (int y = 0; y < image.height(); ++y)
      for (int x = 0; x < image.width(); ++x)
        assert(image.pixel(x, y) == screen->frame.pixel(offset + QPoint(x, y)));
  }
}
