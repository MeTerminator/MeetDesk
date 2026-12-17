#include "SessionWindowBase.h"
#include "ActualSizeViewport.h"
#include "VideoKernel.h"
#include "ElidedLabel.h"
#include "KeyboardPreferences.h"
#include "ControlMenuIcons.h"
#include "SessionWindow.h"
#include "SessionDiagnostics.h"
#include "SessionQuality.h"

#include <QAction>
#include <QActionGroup>
#include <QApplication>
#include <QByteArray>
#include <QChar>
#include <QColor>
#include <QCursor>
#include <QElapsedTimer>
#include <QEvent>
#include <QFocusEvent>
#include <QFontDatabase>
#include <QHBoxLayout>
#include <QHash>
#include <QIcon>
#include <QImage>
#include <QInputDialog>
#include <QInputMethod>
#include <QInputMethodEvent>
#include <QJsonArray>
#include <QJsonObject>
#include <QJsonValue>
#include <QKeyCombination>
#include <QKeyEvent>
#include <QKeySequence>
#include <QLabel>
#include <QLatin1String>
#include <QList>
#include <QMap>
#include <QMenu>
#include <QMouseEvent>
#include <QObject>
#include <QPaintEvent>
#include <QPainter>
#include <QPalette>
#include <QPen>
#include <QPixmap>
#include <QPoint>
#include <QPointF>
#include <QPushButton>
#include <QRect>
#include <QRectF>
#include <QScreen>
#include <QSet>
#include <QSettings>
#include <QSignalBlocker>
#include <QSize>
#include <QSizeF>
#include <QSizePolicy>
#include <QSlider>
#include <QString>
#include <QStringList>
#include <QStringLiteral>
#include <QStyle>
#include <QSysInfo>
#include <QTabBar>
#include <QTimer>
#include <QToolButton>
#include <QVBoxLayout>
#include <QWheelEvent>
#include <QWidget>
#include <QWidgetAction>

#include <algorithm>
#include <array>
#include <climits>
#include <functional>
#include <utility>
#include <vector>

#ifdef Q_OS_MACOS
#include "MacSessionToolbar.h"
#endif
#ifdef Q_OS_WIN
#include <qt_windows.h>
#include <dwmapi.h>
#endif

namespace meetdesk::session {
namespace {

QJsonObject
modifiers(Qt::KeyboardModifiers mods)
{
#ifdef Q_OS_MACOS
  const bool control = mods.testFlag(Qt::MetaModifier);
  const bool meta = mods.testFlag(Qt::ControlModifier);
#else
  const bool control = mods.testFlag(Qt::ControlModifier);
  const bool meta = mods.testFlag(Qt::MetaModifier);
#endif
  return { { "alt", mods.testFlag(Qt::AltModifier) },
           { "ctrl", control },
           { "meta", meta },
           { "shift", mods.testFlag(Qt::ShiftModifier) } };
}

QString
keyName(int key, bool remoteIme)
{
  if (remoteIme) {
    switch (key) {
      case Qt::Key_Henkan:
        return "VK_CONVERT";
      case Qt::Key_Kana_Lock:
        return "VK_KANA";
      case Qt::Key_Kanji:
        return "VK_KANJI";
      case Qt::Key_Hangul:
        return "VK_HANGUL";
      case Qt::Key_Hangul_Hanja:
        return "VK_HANJA";
      default:
        break;
    }
  }
  if (key >= Qt::Key_A && key <= Qt::Key_Z)
    return QString(QChar('a' + key - Qt::Key_A));
  if (key >= Qt::Key_0 && key <= Qt::Key_9)
    return QString(QChar(key));
  if (key >= Qt::Key_F1 && key <= Qt::Key_F12)
    return "VK_F" + QString::number(key - Qt::Key_F1 + 1);
  switch (key) {
    case Qt::Key_Escape:
      return "VK_ESCAPE";
    case Qt::Key_Tab:
    case Qt::Key_Backtab:
      return "VK_TAB";
    case Qt::Key_Space:
      return "VK_SPACE";
    case Qt::Key_Backspace:
      return "VK_BACK";
    case Qt::Key_Return:
    case Qt::Key_Enter:
      return "VK_RETURN";
    case Qt::Key_Insert:
      return "VK_INSERT";
    case Qt::Key_Delete:
      return "VK_DELETE";
    case Qt::Key_Home:
      return "VK_HOME";
    case Qt::Key_End:
      return "VK_END";
    case Qt::Key_PageUp:
      return "VK_PRIOR";
    case Qt::Key_PageDown:
      return "VK_NEXT";
    case Qt::Key_Left:
      return "VK_LEFT";
    case Qt::Key_Right:
      return "VK_RIGHT";
    case Qt::Key_Up:
      return "VK_UP";
    case Qt::Key_Down:
      return "VK_DOWN";
    case Qt::Key_Shift:
      return "VK_SHIFT";
    case Qt::Key_Alt:
      return "VK_MENU";
#ifdef Q_OS_MACOS
    case Qt::Key_Control:
      return "Meta";
    case Qt::Key_Meta:
      return "VK_CONTROL";
#else
    case Qt::Key_Control:
      return "VK_CONTROL";
    case Qt::Key_Meta:
      return "Meta";
#endif
    case Qt::Key_CapsLock:
      return "VK_CAPITAL";
    default:
      return key >= 32 && key <= 126 ? QString(QChar(key)) : QString();
  }
}

class Screen : public QWidget
{
public:
  Screen(bool view, std::function<void(QJsonObject)> command)
    : viewOnly(view)
    , send(std::move(command))
  {
    reloadKeyboard();
    setFocusPolicy(view ? Qt::NoFocus : Qt::StrongFocus);
    setMouseTracking(!view);
#ifdef Q_OS_MACOS
    if (!view) observeMeetDeskMacScroll(this, [this](QPointF delta, MacScrollPhase phase) {
      const QPoint cursor = QCursor::pos();
      const auto canvas = area();
      const bool overPhone = androidPeer && !frame.isNull() && !remote.isEmpty()
          && QApplication::widgetAt(cursor) == this && canvas.contains(mapFromGlobal(cursor));
      if (!trackpadDown && (!overPhone || !buttons.isEmpty())) return false;
      if (phase == MacScrollPhase::Momentum) return true;
      if (phase == MacScrollPhase::End || phase == MacScrollPhase::Cancel) {
        if (trackpadDown && phase == MacScrollPhase::End) {
          releasedDragPoint = last;
          stopOnNextContact = true;
        }
        finishTrackpadDrag();
        return true;
      }
      if (!trackpadDown && phase == MacScrollPhase::Contact && stopOnNextContact) {
        // Interrupt at the previous drag's endpoint, in the same scrollable view.
        sendMouse(ScrollStopMask, releasedDragPoint, {});
        stopOnNextContact = false;
      }
      if (delta.isNull()) return true;
      if (!trackpadDown) {
        stopOnNextContact = false;
        trackpadPoint = mapFromGlobal(cursor);
        trackpadDown = true;
        last = remotePoint(trackpadPoint);
        sendMouse(0, last, {});
        sendMouse(9, last, {});
      }
      trackpadPoint += delta;
      const qreal pixel = sizing == Sizing::Actual ? 1.0 / devicePixelRatioF() : 1.0;
      trackpadPoint.setX(qBound(canvas.left(), trackpadPoint.x(), canvas.right() - pixel));
      trackpadPoint.setY(qBound(canvas.top(), trackpadPoint.y(), canvas.bottom() - pixel));
      last = remotePoint(trackpadPoint);
      sendMouse(0, last, {});
      return true;
    });
#endif
    updateInputMethod();
    setAttribute(Qt::WA_OpaquePaintEvent);
    setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Expanding);
  }

  QImage frame;
  quint64 paintedFrames = 0;
  qint64 lastPaintedImage = 0;
  QRect remote;
  double remoteScale = 1.0;
  bool macPeer = false;
  bool layoutPending = false;

  void resetInput(Qt::KeyboardModifiers snapshot = {})
  {
    // Qt keeps reporting physical modifiers on subsequent key, button and
    // wheel events, even after we have forgotten the original presses.
    staleModifiers |= heldModifiers | (snapshot & (Qt::ControlModifier | Qt::ShiftModifier |
                                                   Qt::AltModifier | Qt::MetaModifier));
    heldModifiers = {};
#ifdef Q_OS_WIN
    pressedScans.clear();
#endif
    pressed.clear();
    heldKeys.clear();
    pointerKnown = false;
    wheelRemainder = {};
    pending.clear();
    localKeys.clear();
    stopOnNextContact = false;
    trackpadDown = false;
    buttons.clear();
  }

  void setFrameReady(bool ready)
  {
    // Dropping outgoing events alone cannot cancel an IME preedit. It could
    // otherwise commit into a different session or display after recovery.
    frameReady = ready;
    updateInputMethod();
  }

  void setPeerPlatform(const QString& platform)
  {
    androidPeer = platform.compare("Android", Qt::CaseInsensitive) == 0;
    windowsPeer = platform.compare("Windows", Qt::CaseInsensitive) == 0;
    macPeer = platform == "Mac OS" || platform.compare("macOS", Qt::CaseInsensitive) == 0;
    updateInputMethod();
  }

  void setLocalImeDisabled(bool disabled)
  {
    localImeDisabled = disabled;
    updateInputMethod();
  }

  void setRemoteGeometry(const QJsonObject& geometry)
  {
    const QRect next(number(geometry, "x"), number(geometry, "y"),
                     number(geometry, "width"), number(geometry, "height"));
    const auto scale = geometry["scale"].toDouble(1.0);
    const auto nextScale = scale > 0.0 ? scale : 1.0;
    if (remote != next || remoteScale != nextScale) {
      pointerKnown = false;
      wheelRemainder = {};
    }
    remote = next;
    remoteScale = nextScale;
  }
  enum class Sizing { Fit, Actual, Stretch };
  Sizing sizing = Sizing::Fit;
  ActualSizeViewport* viewport = nullptr;
  void refreshViewport()
  {
    viewport->setActualSize(sizing == Sizing::Actual ? frame.size() : QSize{}, devicePixelRatioF());
  }
  void setStats(const QString& value)
  {
    if (stats == value)
      return;
    const auto oldBounds = statsBounds();
    stats = value;
    update(oldBounds.united(statsBounds()));
  }

protected:
  void paintEvent(QPaintEvent* event) override
  {
    QPainter painter(this);
    const QRectF destination = frame.isNull() ? QRectF{} : area();
    if (!destination.contains(event->rect())) {
      // Clear partial logical pixels too, before drawing the native image over them.
      const auto inner = sizing == Sizing::Actual && !destination.isEmpty()
        ? destination.toAlignedRect().adjusted(1, 1, -1, -1) : destination.toRect();
      const auto margins = event->region().subtracted(QRegion(inner));
      for (const auto& margin : margins)
        painter.fillRect(margin, QColor("#0b1420"));
    }
    if (frame.isNull()) {
      const auto center = rect().center();
      painter.setPen(QColor("#c3d3e3"));
      static const auto displayIcon = bundledControlIcon("display", true, QColor("#b9cde8"));
      displayIcon.paint(&painter, QRect(center.x() - 16, center.y() - 29, 32, 32));
      painter.drawText(QRect(0, center.y() + 10, width(), fontMetrics().height() + 4),
                       Qt::AlignCenter, "等待远端设备传回画面…");
    } else {
      if (frame.cacheKey() != lastPaintedImage) {
        lastPaintedImage = frame.cacheKey();
        scaledFrame = {};
        ++paintedFrames;
      }
      const QSize pixels = (QSizeF(destination.size()) * devicePixelRatioF()).toSize();
      if (!pixels.isEmpty() && (pixels.width() < frame.width() || pixels.height() < frame.height())) {
        // Area resampling includes all contributing texels during minification.
        if (scaledFrame.size() != pixels)
          scaledFrame = frame.scaled(pixels, Qt::IgnoreAspectRatio, Qt::SmoothTransformation);
        painter.drawImage(destination, scaledFrame);
      } else {
        scaledFrame = {};
        painter.setRenderHint(QPainter::SmoothPixmapTransform, pixels != frame.size());
        painter.drawImage(destination, frame);
      }
    }
    const auto box = statsBounds();
    if (event->region().intersects(box)) {
      painter.setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
      painter.fillRect(box, QColor(4, 13, 24, 215));
      painter.setPen(Qt::white);
      painter.drawText(box.adjusted(10, 8, -10, -8), Qt::AlignLeft, stats);
    }
  }

  bool event(QEvent* event) override
  {
    if (!viewOnly && event->type() == QEvent::ShortcutOverride) {
      auto *key = static_cast<QKeyEvent*>(event);
      if (isLocalChord(key)) {
        reserveLocal(key);
        event->ignore();
        return false;
      }
      event->accept();
      return true;
    }
    if (!viewOnly && event->type() == QEvent::KeyPress) {
      auto* key = static_cast<QKeyEvent*>(event);
      if (key->key() == Qt::Key_Tab || key->key() == Qt::Key_Backtab) {
        if (!isLocalChord(key)) {
          keyPressEvent(key);
          return true;
        }
      }
    }
    return QWidget::event(event);
  }

  void keyPressEvent(QKeyEvent* event) override { key(event, true); }
  void keyReleaseEvent(QKeyEvent* event) override { key(event, false); }

  void inputMethodEvent(QInputMethodEvent* event) override
  {
    if (testAttribute(Qt::WA_InputMethodEnabled) && !event->commitString().isEmpty())
      send({ { "action", "text" }, { "text", event->commitString() } });
  }

  void focusInEvent(QFocusEvent* event) override
  {
    reloadKeyboard();
    QWidget::focusInEvent(event);
  }

  void focusOutEvent(QFocusEvent* event) override
  {
    releaseInput();
    QWidget::focusOutEvent(event);
  }

public:
  void releaseInput()
  {
#ifdef Q_OS_WIN
    for (const auto scan : pressedScans)
      sendPhysicalKey(scan, false);
#endif
    for (const auto& key : pressed)
      send({ { "action", "key" }, { "key", key }, { "down", false }, { "mods", QJsonObject() } });
    pending.clear();
    finishTrackpadDrag();
    for (int button : buttons)
      sendMouse((button << 3) | 2, last, {});
    resetInput();
  }

protected:
  void mouseMoveEvent(QMouseEvent* event) override { pointer(event, 0); }

  void leaveEvent(QEvent* event) override
  {
    wheelRemainder = {};
    QWidget::leaveEvent(event);
  }

  void mousePressEvent(QMouseEvent* event) override
  {
    setFocus(Qt::MouseFocusReason);
    pointer(event, 1);
  }

  void mouseReleaseEvent(QMouseEvent* event) override { pointer(event, 2); }

  void wheelEvent(QWheelEvent* event) override
  {
    if (viewOnly || layoutPending || frame.isNull() || remote.isEmpty() || staleChord(event->modifiers()) ||
        !QRectF(area()).contains(event->position())) {
      wheelRemainder = {};
      return;
    }
    const auto pixel = event->pixelDelta();
    const auto mods = event->modifiers();
    // Wheel packets carry deltas, not a target position. A monitor switch
    // or viewport change can leave a stationary pointer on the old output.
    const auto scroll = [&](int mask, QPoint delta) {
      const auto point = remotePoint(event->position());
      if (!pointerKnown || point != last) {
        last = point;
        sendMouse(0, last, mods);
      }
      sendMouse(mask, delta, mods);
    };
    if (!pixel.isNull()) {
      wheelRemainder = {};
      scroll(4, pixel);
      return;
    }
    // Qt reports eighths of a degree. The remote wheel expects whole
    // 15-degree steps. QPoint division would round each event separately.
    // Devices without scroll phases need an idle boundary. Use the same
    // interval as the X11 host's pixel-to-notch accumulator.
    if (event->phase() == Qt::ScrollBegin || mods != wheelModifiers ||
        (wheelClock.isValid() && wheelClock.elapsed() >= 400))
      wheelRemainder = {};
    wheelClock.start();
    wheelModifiers = mods;
    const QPoint delta = wheelRemainder + event->angleDelta();
    const QPoint steps(delta.x() / 120, delta.y() / 120);
    wheelRemainder = event->phase() == Qt::ScrollEnd ? QPoint()
        : QPoint(delta.x() % 120, delta.y() % 120);
    if (!steps.isNull()) scroll(3, steps);
  }

private:
  bool viewOnly;
  QPoint wheelRemainder;
  QElapsedTimer wheelClock;
  Qt::KeyboardModifiers wheelModifiers;
  bool localImeDisabled = false;
  bool frameReady = false;
  QString stats;
  QRect statsBounds() const
  {
    if (stats.isEmpty())
      return {};
    const QFontMetrics metrics(QFontDatabase::systemFont(QFontDatabase::FixedFont), this);
    const auto bounds = metrics.boundingRect(rect(), Qt::AlignLeft, stats);
    return QRect(width() - bounds.width() - 32, height() - bounds.height() - 30,
                 bounds.width() + 20, bounds.height() + 16);
  }
  QImage scaledFrame;

  void updateInputMethod()
  {
    bool enabled = frameReady && !viewOnly && !localImeDisabled;
#ifdef Q_OS_WIN
    enabled = enabled && !macPeer;
#endif
    if (testAttribute(Qt::WA_InputMethodEnabled) == enabled) return;
    setAttribute(Qt::WA_InputMethodEnabled, enabled);
    if (hasFocus()) {
      auto* input = QGuiApplication::inputMethod();
      if (!enabled) input->reset();
      input->update(Qt::ImEnabled);
    }
  }

  bool androidPeer = false;
  // Android host extension. The low bits avoid wheel and button transformations.
  static constexpr int ScrollStopMask = 0x106;
  bool stopOnNextContact = false;
  QPoint releasedDragPoint;
  bool trackpadDown = false;
  QPointF trackpadPoint;
  void finishTrackpadDrag()
  {
    if (!trackpadDown) return;
    sendMouse(10, last, {});
    trackpadDown = false;
  }

  bool windowsPeer = false;
  KeyboardPreferences keyboard;
  QList<QKeyCombination> localChords;
  struct PendingModifier {
    std::unique_ptr<QKeyEvent> event;
    bool usedLocally = false;
  };
  std::vector<PendingModifier> pending;
  QSet<quint32> localKeys;
  QSet<quint32> heldKeys;
  Qt::KeyboardModifiers heldModifiers;
  Qt::KeyboardModifiers staleModifiers;

  bool staleChord(Qt::KeyboardModifiers flags)
  {
    // A release can go to another window while focus is elsewhere.
    staleModifiers &= flags;
    return staleModifiers != Qt::NoModifier;
  }

  void reloadKeyboard()
  {
    keyboard = KeyboardPreferences::load();
    localChords.clear();
    for (const auto &value : keyboard.localShortcuts) {
      const auto sequence = QKeySequence::fromString(value);
      if (sequence.count() == 1) localChords.append(sequence[0]);
    }
  }

  static quint32 identity(const QKeyEvent *event)
  {
    if (const auto scan = event->nativeScanCode()) return scan;
#ifdef Q_OS_MACOS
    // Cocoa supplies a virtual key code even when releasing Shift changes the Qt key.
    if (const auto code = event->nativeVirtualKey()) return 0x40000000u | code;
#endif
    return 0x80000000u | quint32(event->key());
  }

  static Qt::KeyboardModifier modifierForKey(int key)
  {
    switch (key) {
      case Qt::Key_Control: return Qt::ControlModifier;
      case Qt::Key_Meta: return Qt::MetaModifier;
      case Qt::Key_Shift: return Qt::ShiftModifier;
      case Qt::Key_Alt: return Qt::AltModifier;
      default: return Qt::NoModifier;
    }
  }

  bool isLocalChord(QKeyEvent *event) const
  {
    // Once the remote has received a press it must also receive the release,
    // even if the user changes modifiers while the key is repeating.
    if (pressed.contains(identity(event))) return false;
#ifdef Q_OS_WIN
    if (pressedScans.contains(event->nativeScanCode())) return false;
#endif
    return localChords.contains(event->keyCombination());
  }

  void reserveLocal(QKeyEvent *event)
  {
    localKeys.insert(identity(event));
    for (auto &modifier : pending) modifier.usedLocally = true;
  }

  void flushModifiers()
  {
    for (auto &modifier : pending) forwardKey(modifier.event.get(), true);
    pending.clear();
  }

  QString mappedKey(const QString &name) const
  {
#ifdef Q_OS_MACOS
    const bool map = windowsPeer;
#else
    const bool map = macPeer;
#endif
    return map ? keyboard.mapping.value(name, name) : name;
  }

  QJsonObject mappedModifiers(Qt::KeyboardModifiers flags) const
  {
    const auto original = modifiers(flags);
    if (keyboard.mapping.isEmpty()) return original;
    QJsonObject result{{"shift", original["shift"]}};
    static const QMap<QString, QString> fields{{"Meta", "meta"}, {"VK_MENU", "alt"}, {"VK_CONTROL", "ctrl"}};
    for (auto it = fields.begin(); it != fields.end(); ++it) {
      if (original[it.value()].toBool()) result[fields.value(mappedKey(it.key()))] = true;
    }
    return result;
  }
  std::function<void(QJsonObject)> send;
  QHash<quint32, QString> pressed;
#ifdef Q_OS_WIN
  QHash<quint32, quint32> pressedScans;

  void sendPhysicalKey(quint32 scan, bool down)
  {
    send({ { "action", "physicalKey" }, { "scan", int(scan) }, { "down", down } });
  }
#endif
  QSet<int> buttons;
  QPoint last;
  bool pointerKnown = false;

public:
  QRectF area() const
  {
    if (sizing == Sizing::Stretch || frame.isNull())
      return rect();
    if (sizing == Sizing::Actual)
      return viewport->canvas();
    const auto size = frame.size().scaled(this->size(), Qt::KeepAspectRatio);
    return QRect(QPoint((width() - size.width()) / 2, (height() - size.height()) / 2), size);
  }

private:
  void key(QKeyEvent* event, bool down)
  {
    if (viewOnly || frame.isNull())
      return;
    const auto id = identity(event);
    // An old repeat must not change the modifier snapshot or start a new
    // press. Track text-only keys too, since they have no entry in pressed.
    if (event->isAutoRepeat() && !heldKeys.contains(id)) return;
    const auto modifier = modifierForKey(event->key());
    if (modifier != Qt::NoModifier && !event->isAutoRepeat()) {
      // A release and re-press can leave identical flags on two wheel events.
      wheelRemainder = {};
      staleModifiers.setFlag(modifier, false);
      heldModifiers.setFlag(modifier, down);
    }
    // Suppress the whole chord. Backspace alone would still edit the document.
    if (down && staleChord(event->modifiers())) {
      if (modifier != Qt::NoModifier) staleModifiers |= modifier;
      return;
    }
    if (down && !event->isAutoRepeat()) localKeys.remove(id);
    if (down && isLocalChord(event)) reserveLocal(event);
    if (localKeys.contains(id)) {
      if (!down && !event->isAutoRepeat()) localKeys.remove(id);
      event->ignore();
      return;
    }
    if (!event->isAutoRepeat()) {
      if (down) heldKeys.insert(id);
      else heldKeys.remove(id);
    }
    if (modifier != Qt::NoModifier) {
      auto it = std::find_if(pending.begin(), pending.end(), [id](const auto &item) {
        return identity(item.event.get()) == id;
      });
      if (it != pending.end()) {
        if (!down && !event->isAutoRepeat()) {
          if (!it->usedLocally) {
            forwardKey(it->event.get(), true);
            forwardKey(event, false);
          }
          pending.erase(it);
        }
        return;
      }
      if (down && !event->isAutoRepeat() && std::any_of(localChords.begin(), localChords.end(),
            [modifier](QKeyCombination chord) { return chord.keyboardModifiers().testFlag(modifier); })) {
        pending.push_back({std::unique_ptr<QKeyEvent>(event->clone()), false});
        return;
      }
    }
    if (down) flushModifiers();
    forwardKey(event, down);
  }

  void forwardKey(QKeyEvent* event, bool down)
  {
#ifdef Q_OS_WIN
    const auto scan = event->nativeScanCode();
    if (macPeer && scan) {
      if (event->isAutoRepeat() && (!down || event->key() == Qt::Key_CapsLock))
        return;
      if (!down && !pressedScans.contains(scan)) return;
      const auto source = keyName(event->key(), localImeDisabled);
      const auto target = mappedKey(source);
      auto output = pressedScans.value(scan, scan);
      if (down && source != target) {
        // Keep left/right location when translating extended Windows scan codes.
        const bool right = scan == 0x15c || scan == 0x138 || scan == 0x11d;
        if (target == "Meta") output = right ? 0x15c : 0x15b;
        if (target == "VK_MENU") output = right ? 0x138 : 0x38;
        if (target == "VK_CONTROL") output = right ? 0x11d : 0x1d;
      }
      if (down) pressedScans.insert(scan, output);
      else pressedScans.remove(scan);
      if (down || !pressedScans.values().contains(output)) sendPhysicalKey(output, down);
      return;
    }
#endif
    const auto physical = identity(event);
    // Repeats and releases must use the name originally sent on key-down.
    const auto name = down ? pressed.value(physical, mappedKey(keyName(event->key(), localImeDisabled)))
                           : pressed.value(physical);
    const auto typed = event->text();
    const bool shortcut = event->modifiers() & (Qt::ControlModifier | Qt::AltModifier | Qt::MetaModifier);
    const bool composed = !localImeDisabled && !shortcut && std::any_of(typed.cbegin(), typed.cend(),
      [](QChar ch) { return ch.unicode() > 127; });
    if (name.isEmpty() || (down && composed)) {
      if (down && !event->text().isEmpty())
        send({ { "action", "text" }, { "text", event->text() } });
      return;
    }
    if (!down && event->isAutoRepeat())
      return;
    if (down)
      pressed.insert(physical, name);
    else {
      pressed.remove(physical);
      if (pressed.values().contains(name)) return;
    }
    send(
      { { "action", "key" }, { "key", name }, { "down", down }, { "mods", mappedModifiers(event->modifiers()) } });
  }

  QPoint remotePoint(QPointF point) const
  {
    const bool actual = sizing == Sizing::Actual && !frame.isNull();
    const QRect canvas = actual ? viewport->pixelCanvas() : area().toRect();
    if (actual) point *= devicePixelRatioF();
    const int inputWidth = qMax(1, qRound(remote.width() / (macPeer ? 1.0 : remoteScale)));
    const int inputHeight = qMax(1, qRound(remote.height() / (macPeer ? 1.0 : remoteScale)));
    // Map the first and last visible pixel to the corresponding remote desktop edges.
    auto mapPixel = [](qreal offset, int visible, int target) {
      if (visible <= 1) return 0;
      const qreal fraction = qBound(0.0, offset / (visible - 1), 1.0);
      return qRound(fraction * (target - 1));
    };
    return remote.topLeft() + QPoint(mapPixel(point.x() - canvas.x(), canvas.width(), inputWidth),
                                    mapPixel(point.y() - canvas.y(), canvas.height(), inputHeight));
  }

  void pointer(QMouseEvent* event, int action)
  {
    if (action != 0) wheelRemainder = {};
    if (viewOnly || (layoutPending && action != 2) || frame.isNull() || remote.isEmpty())
      return;
    const auto canvas = area();
    const auto point = event->position();
    int button = 0;
    switch (event->button()) {
      case Qt::LeftButton:
        button = 1;
        break;
      case Qt::RightButton:
        button = 2;
        break;
      case Qt::MiddleButton:
        button = 4;
        break;
      case Qt::BackButton:
        button = 8;
        break;
      case Qt::ForwardButton:
        button = 16;
        break;
      default:
        break;
    }
    const bool releasing = action == 2 && buttons.contains(button);
    if (action == 2 && !releasing) return;
    if (!releasing && staleChord(event->modifiers())) return;
    if (!QRectF(canvas).contains(point) && !releasing)
      return;
    if (action == 1) stopOnNextContact = false;
    if (trackpadDown) {
      if (action == 0) return;
      finishTrackpadDrag();
    }
    last = remotePoint(point);
    if (action == 1) {
      buttons.insert(button);
      sendMouse(0, last, event->modifiers());
    } else if (action == 2) {
      buttons.remove(button);
    }
    sendMouse((button << 3) | action, last, event->modifiers());
  }

  void sendMouse(int mask, QPoint point, Qt::KeyboardModifiers mods)
  {
    if (!mask) pointerKnown = true;
    if (mask || !buttons.isEmpty()) {
      flushModifiers();
    } else {
      // Moving the pointer while typing a local chord must not leak its prefix.
      for (const auto &modifier : pending)
        mods.setFlag(modifierForKey(modifier.event->key()), false);
    }
    send({ { "action", "mouse" },
           { "mask", mask },
           { "x", point.x() },
           { "y", point.y() },
           { "mods", mappedModifiers(mods) } });
  }
};

// A portal can recycle a node ID for a different monitor after consent.
// New Linux hosts publish the approved connector as the friendly name.
static int restoredDisplayIndex(const QJsonObject& preferred, const QJsonArray& items)
{
  if (preferred.isEmpty()) return -1;
  const auto device = text(preferred, "device");
  const bool portal = device.startsWith("portal-");
  const auto connector = text(preferred, "name");
  const bool named = portal && !connector.isEmpty() && connector != device;
  int match = -1;
  for (int i = 0; i < items.size(); ++i) {
    const auto item = items.at(i).toObject();
    const auto candidate = text(item, "device");
    if (portal != candidate.startsWith("portal-")) continue;
    if (named) {
      if (text(item, "name") != connector) continue;
    } else if (!portal && !device.isEmpty()) {
      if (candidate != device) continue;
    } else {
      // Older hosts have only the logical origin and the frame dimensions.
      if (!preferred["width"].isDouble() || !preferred["height"].isDouble() ||
          item["x"] != preferred["x"] || item["y"] != preferred["y"] ||
          item["width"] != preferred["width"] || item["height"] != preferred["height"])
        continue;
    }
    if (match >= 0) return -1;
    match = i;
  }
  return match;
}

class RemoteWindow : public SessionWindow
{
public:
  RemoteWindow(const QString& device, bool viewOnly)
    : SessionWindow(device)
    , viewOnly(viewOnly)
  {
    setWindowTitle((viewOnly ? "观看模式 · " : "远程桌面 · ") + device);
    sampleClock.start();
    displayRestoreTimer.setSingleShot(true);
    connect(&displayRestoreTimer, &QTimer::timeout, this, [this] {
      useCurrentDisplay();
      refreshDisplay();
    });
    reconnectTimer.setTimerType(Qt::PreciseTimer);
    connect(&reconnectTimer, &QTimer::timeout, this, [this] {
      if (--secondsToRetry > 0) {
        showRetryCountdown();
        return;
      }
      reconnectTimer.stop();
      showConnectionProgress("连接已中断，正在重新连接…");
      send({{"action", "retry"}});
    });
    resize(1080, 700);
    setMinimumSize(550, 320);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);
    auto* controls = new QMenu("控制中心", this);
#ifndef Q_OS_MACOS
    controls->setObjectName("sessionControls");
    controls->setMinimumWidth(202);
#endif
    displayMenu = controls->addMenu("显示屏");
    withSymbol(displayMenu->menuAction(), "display", QStyle::SP_ComputerIcon);
    displayMenu->setEnabled(false);
    displayChoices = new QActionGroup(this);
    if (!viewOnly) {
      displaySeparator = displayMenu->addSeparator();
      resolution = section(displayMenu, "远端分辨率", "rectangle.resize");
      resolution->setEnabled(false);
      scaleSeparator = displayMenu->addSeparator();
      const auto addScale = [this](QMenu* menu, int percent) {
        auto* choice = menu->addAction(QString("缩放 %1%").arg(percent), this, [this, percent] {
          refreshScale();
          send({ { "action", "displayScale" }, { "index", currentDisplay }, { "percent", percent } });
        });
        choice->setCheckable(true);
        choice->setData(percent);
        scaleChoices.append(choice);
      };
      for (int percent : { 100, 125, 150, 175, 200 })
        addScale(displayMenu, percent);
      auto* otherScales = section(displayMenu, "其他缩放", "magnifyingglass");
      scaleChoices.append(otherScales->menuAction());
      for (int percent : { 225, 250, 300, 350, 400, 450, 500 })
        addScale(otherScales, percent);
      refreshScale();
    }
    nextDisplay = controls->addAction("切换下一个屏幕", this, [this] {
      const int count = displayItems.size();
      if (count > 1) selectDisplay((selectedDisplay() + 1) % count);
    });
    withSymbol(nextDisplay, "rectangle.on.rectangle", QStyle::SP_ArrowForward);
    nextDisplay->setEnabled(false);
    controls->addSeparator();
    auto* more = new QMenu("更多", controls);
    withSymbol(more->menuAction(), "command", QStyle::SP_FileDialogDetailedView);
    buildQualityMenu(controls, more);
    more->addAction("会话调试…", this, [this] { SessionDiagnostics::show(this); });
    buildWindowMenu(controls);
    buildSoundMenu(controls);

    if (!viewOnly) {
      buildControlMenus(controls);
      superScreen = securityMenu->addAction("防窥模式", this, [this] {
        superScreen->setChecked(superEnabled);
        superScreen->setEnabled(false);
        send({ { "action", "virtualDisplay" }, { "index", -2 }, { "enabled", !superEnabled } });
      });
      withSymbol(superScreen, "eye.slash");
      virtualOnlyAction = displayMenu->addAction("切换至超级屏", this, [this] {
        virtualOnlyAction->setEnabled(false);
        screen->layoutPending = screen->macPeer;
        send({ { "action", "virtualDisplay" }, { "index", -3 }, { "enabled", !virtualOnly } });
      });
      withSymbol(virtualOnlyAction, "display");
      virtualOnlyAction->setProperty("subtitle", "仅启用一个虚拟屏，退出后恢复原有显示器");
      virtualOnlyAction->setEnabled(false);
      removeVirtual = displayMenu->addAction("移除本会话的扩展屏", this, [this] {
        send({ { "action", "virtualDisplay" }, { "index", 0 }, { "enabled", false } });
      });
      withSymbol(removeVirtual, "minus.rectangle");
      removeVirtual->setEnabled(false);
      superScreen->setProperty("subtitle", "在被控端显示防窥遮罩，继续远程操作");
      superScreen->setCheckable(true);
      superScreen->setEnabled(false);
      createTimeout = new QTimer(this);
      createTimeout->setSingleShot(true);
      connect(createTimeout, &QTimer::timeout, this, [this] {
        virtualDisplay->setProperty("busy", false);
        updateVirtualDisplay();
      });
      virtualDisplay = new QAction("添加虚拟显示屏", this);
      virtualDisplay->setEnabled(false);
      connect(virtualDisplay, &QAction::triggered, this, [this] {
        createTimeout->start(30000);
        virtualDisplay->setProperty("busy", true);
        virtualDisplay->setEnabled(false);
        send({ { "action", "virtualDisplay" }, { "index", nextVirtual }, { "enabled", true } });

      });
    }
    controls->addMenu(more);
    more->addSeparator();
    auto* stats = withSymbol(more->addAction("显示网络状态"), "cellularbars");
    stats->setCheckable(true);
    showStats = QSettings("MeetDesk", "MeetDesk").value("session/showNetworkStats", false).toBool();
    stats->setChecked(showStats);
    connect(stats, &QAction::toggled, this, [this](bool enabled) {
      QSettings("MeetDesk", "MeetDesk").setValue("session/showNetworkStats", enabled);
      showStats = enabled;
      refreshStats();
    });
    controls->addSeparator();
    fullscreen = controls->addAction("进入全屏幕", this, [this] {
      isFullScreen() ? showNormal() : showFullScreen();
    });
    withSymbol(fullscreen, "arrow.up.left.and.arrow.down.right", QStyle::SP_TitleBarMaxButton);
    controls->addSeparator();
    auto* disconnect = controls->addAction("退出远控", this, &QWidget::close);
    disconnect->setProperty("destructive", true);
    withSymbol(disconnect, "rectangle.portrait.and.arrow.right", QStyle::SP_DialogCloseButton);

#ifndef Q_OS_MACOS
#ifdef Q_OS_WIN
    setWindowFlag(Qt::FramelessWindowHint);
#endif
    layout->addWidget(buildQtHeader(controls));
#endif
    layout->addWidget(status);
    screen = new Screen(viewOnly, [this](QJsonObject action) {
      // Until a new frame arrives the visible desktop can still be the old one.
      if (ready && receivedFrame) send(action);
    });
    if (!viewOnly) {
      auto* disableIme = more->addAction("远控窗口禁用输入法");
      disableIme->setCheckable(true);
      const auto setting = QStringLiteral("session/disableLocalIme");
      disableIme->setChecked(QSettings("MeetDesk", "MeetDesk").value(setting, true).toBool());
      screen->setLocalImeDisabled(disableIme->isChecked());
      connect(disableIme, &QAction::toggled, this, [this, setting](bool disabled) {
        screen->setLocalImeDisabled(disabled);
        QSettings("MeetDesk", "MeetDesk").setValue(setting, disabled);
      });
    }
    sessionToast = new QLabel(screen);
    sessionToast->setAttribute(Qt::WA_TransparentForMouseEvents);
    sessionToast->setObjectName("sessionToast");
    sessionToast->hide();
    // A missed lease renewal need not mean the video path is down. Avoid
    // moving the live image (and the pointer target) while the broker retries.
    connectionNotice = new QLabel(screen);
    connectionNotice->setAttribute(Qt::WA_TransparentForMouseEvents);
    connectionNotice->setObjectName("sessionToast");
    connectionNotice->setTextFormat(Qt::PlainText);
    connectionNotice->move(12, 8);
    connectionNotice->hide();
    toastTimer = new QTimer(this);
    toastTimer->setSingleShot(true);
    connect(toastTimer, &QTimer::timeout, sessionToast, &QWidget::hide);
    screen->viewport = new ActualSizeViewport(screen);
    screen->installEventFilter(this);
    layout->addWidget(screen->viewport, 1);
    setCentralWidget(content);
    // Put keyboard input on the desktop before the first click. The send
    // callback still blocks input until the first live frame.
    if (!viewOnly) screen->setFocus(Qt::OtherFocusReason);
#ifdef Q_OS_MACOS
    toolbar = std::make_unique<MacSessionToolbar>(*this, device, securityMenu, *controls, virtualDisplay, voice);
#endif

    auto* timer = new QTimer(this);
    connect(timer, &QTimer::timeout, this, [this] { refreshStats(); });
    timer->start(1000);
    refreshStats();
  }

protected:
  void closeEvent(QCloseEvent* event) override
  {
    reconnectTimer.stop();
    established = false;
    SessionWindow::closeEvent(event);
  }

  void showFrame(QImage image) override
  {
    // The reader may already have queued a frame when the transport fails.
    // Keep the frozen image and its viewport until a new peer is ready.
    if (!ready) {
      recycleFrame(std::move(image));
      return;
    }
    if (displayRestoreTimer.isActive()) {
      fallbackFrame.swap(image);
      recycleFrame(std::move(image));
      return;
    }
    if (!clock.isValid())
      clock.start();
    status->hide();
    const bool firstFrame = !receivedFrame;
    if (firstFrame) {
      screen->resetInput(screen->frame.isNull() ? Qt::NoModifier : QGuiApplication::keyboardModifiers());
      setFrameReady(true);
      // A handshake alone may be followed immediately by another outage.
      retryDelay = 1;
      if (!grantPending) connectionNotice->hide();
    }
    const bool resized = screen->frame.size() != image.size();
    screen->frame.swap(image);
    if (resized) screen->refreshViewport();
    if (initialSizePending && !screen->frame.isNull()) {
      initialSizePending = false;
      fitInitialViewport();
    }
    recycleFrame(std::move(image));
    if (firstFrame || resized) refreshStats();
    if (resized) applyRemoteCursor();
    screen->update();
  }

  void receive(const QJsonObject& event) override
  {
    const auto type = text(event, "event");
    if (type == "grantPending") {
      // The data path may still be healthy. Pause retries, not live video.
      grantPending = true;
      reconnectTimer.stop();
      if (established) showGrantWait();
      return;
    }
    if (type == "grantUpdated" || type == "grantResumed") {
      grantPending = false;
      connectionNotice->hide();
      if (sessionEnded) return;
      if (type == "grantResumed" && (!established || ready)) {
        if (ready && !receivedFrame) showFrameWait();
        return;
      }
      established = true;
      markDisconnected();
      reconnectTimer.stop();
      retryDelay = 1;
      showConnectionProgress(type == "grantUpdated" ? "授权已更新，正在重新连接…" : "网络已恢复，正在重新连接…");
      send({{"action", "retry"}});
      return;
    } else if (type == "peer") {
      sessionEnded = false;
      established = true;
      reconnectTimer.stop();
    } else if (type == "message" && text(event, "kind") == "error" &&
               (text(event, "title") == "Connection Error" || text(event, "title") == "Login Error")) {
      const auto detail = text(event, "text");
      // The host stops accepting stale grants before the broker's presence
      // timeout. Its rejection can therefore arrive before grantPending.
      const bool grantSync = detail == "MeetDesk session authorization expired" ||
                             detail == "MeetDesk account authorization is required";
      const bool transportFailure = isTransportFailure(detail);
      if (grantPending && established && (transportFailure || grantSync)) {
        markDisconnected();
        showGrantWait();
        return;
      }
      // The native manual retry flag excludes offline and failed relay dials.
      // Only retry an established session. The parent still enforces revocation.
      if (established && (grantSync ||
          (text(event, "title") == "Connection Error" && transportFailure))) {
        markDisconnected();
        if (!reconnectTimer.isActive()) {
          secondsToRetry = retryDelay;
          showRetryCountdown();
          reconnectTimer.start(1000);
          retryDelay = qMin(15, retryDelay * 2);
        }
        return;
      }
      reconnectTimer.stop();
      established = false;
      sessionEnded = true;
      markDisconnected();
      connectionNotice->hide();
    }
    // An empty Wayland capture cache also occurs when reusing a portal session.
    // The host does not yet know whether the compositor will show a picker.
    if (type == "message" && text(event, "kind") == "nook-nocancel-hasclose" &&
        text(event, "title") == "Wayland" &&
        text(event, "text") == "Please Select the screen to be shared(Operate on the peer side).") {
      if (!receivedFrame && !grantPending && !sessionEnded)
        showConnectionProgress("正在准备 Wayland 共享，如被控端弹出请求，请在被控端确认。");
      return;
    }
    if (type == "message" && text(event, "kind") == "meetdesk-connection-stage" &&
        established && !screen->frame.isNull()) {
      if (!grantPending && !receivedFrame) {
        const auto stage = text(event, "text");
        showConnectionProgress(stage.isEmpty() ? text(event, "title") : stage);
      }
      return;
    }
    SessionWindow::receive(event);
    if (type == "peer") {
      if (grantPending) showGrantWait();
      else if (!receivedFrame && !screen->frame.isNull()) showFrameWait();
    }
    if (type == "geometry") {
      screen->setRemoteGeometry(event);
      refreshResolution();
      embeddedCursor = flag(event, "embedded");
      applyRemoteCursor();
    } else if (type == "displays") {
      if (virtualDisplay && !nativeDisplays && virtualDisplay->property("busy").toBool()
          && event["items"].toArray().size() > displayChoices->actions().size()) {
        createTimeout->stop();
        virtualDisplay->setProperty("busy", false);
        updateVirtualDisplay();
      }
      for (auto* choice : displayChoices->actions())
        delete choice;
      const auto items = event["items"].toArray();
      if (!fallbackFrame.isNull() && items.at(currentDisplay) != displayItems.at(currentDisplay))
        recycleFrame(std::exchange(fallbackFrame, QImage{}));
      displayItems = items;
      displayDpi.clear();
      displayLimits.clear();
      for (const auto value : items) {
        displayDpi.append(number(value.toObject(), "dpiScale"));
        displayLimits.append(number(value.toObject(), "fpsLimit"));
      }
      applyDisplayGeometry();
      if (displayRestoreTimer.isActive()) {
        const int match = restoredDisplayIndex(preferredDisplay, items);
        if (match < 0) useCurrentDisplay();
        // Hotplug can renumber the target before the first reply. Keep the
        // original deadline even if the host repeats the new topology.
        else if (match != requestedDisplay) selectDisplay(match);
      }
      for (int i = 0; i < items.size(); ++i) {
        const auto name = text(items.at(i).toObject(), "name").trimmed();
        auto* choice = new QAction(displayChoices);
        choice->setProperty("displayName", name);
        choice->setProperty("virtualDriver", name.compare("VDD by MTT", Qt::CaseInsensitive) == 0
                            || name == "MeetDesk Virtual Display");
        choice->setData(items.at(i).toObject()["device"].toString());
        choice->setCheckable(true);
        displayMenu->insertAction(displaySeparator, choice);
        connect(choice, &QAction::triggered, this, [this, i] {
          selectDisplay(i);
        });
      }
      nextDisplay->setEnabled(items.size() > 1);
      refreshDisplay();
    } else if (type == "display") {
      const int index = number(event, "index");
      if (index != currentDisplay) {
        // The acknowledgement can arrive after the fallback timeout, or
        // while the user is dragging on the previous display.
        suspendDisplayInput();
        recycleFrame(std::exchange(fallbackFrame, QImage{}));
        currentDisplay = index;
        applyDisplayGeometry();
      }
      if (displayRestoreTimer.isActive() && index == requestedDisplay)
        useCurrentDisplay();
      refreshDisplay();
    } else if (type == "resolutions" && resolution) {
      resolution->clear();
      for (const auto value : event["items"].toArray()) {
        const auto size = value.toObject();
        const int width = number(size, "width");
        const int height = number(size, "height");
        auto* choice = resolution->addAction(QString("%1 × %2").arg(width).arg(height), this, [this, width, height] {
          refreshResolution();
          send({ { "action", "resolution" },
                 { "index", currentDisplay },
                 { "width", width },
                 { "height", height } });
        });
        choice->setCheckable(true);
        choice->setData(QSize(width, height));
      }
      refreshResolution();
    } else if (type == "connection") {
      const bool secured = flag(event, "secured");
      modeRequest.invalidate();
      modeTimedOut = false;
      pendingColor = -1;
      superEnabled = false;
      virtualOnly = false;
      virtualOnlySupported = false;
      screen->layoutPending = false;
      if (virtualOnlyAction) {
        virtualOnlyAction->setEnabled(false);
        virtualOnlyAction->setText("切换至超级屏");
      }
      ownedDisplays = {};
      if (secureAttention) secureAttention->setEnabled(false);
      if (blockInput) blockInput->setChecked(false);
      if (hostMute) hostMute->setEnabled(false);
      if (virtualDisplay) virtualDisplay->setProperty("busy", false);
      displayProtocolKnown = false;
      nativeDisplays = false;
      if (superScreen) {
        removeVirtual->setEnabled(false);
        superScreen->setChecked(false);
        superScreen->setEnabled(false);
      }
      resetMeasurements();
      refreshVideoMode();
      transport = text(event, "transport");
      relay->setEnabled(flag(event, "direct"));
      path = flag(event, "direct") ? "直连" : "中继";
      path += secured ? " · 加密" : "";
#ifdef Q_OS_MACOS
      toolbar->setConnection(path, secured);
#else
#ifdef Q_OS_WIN
      connection->setIcon(bundledControlIcon("cellularbars", false));
#endif
      connection->setText(path);
      connection->setAccessibleName("网络状态 · " + path);
      connection->setToolTip(path + " · 查看网络状态与传输统计");
#endif
      refreshStats();
    } else if (type == "quality") {
      if (!ready) return;
      const VideoKernel kernel{text(event, "kernel")};
      if (modeRequest.isValid() || modeTimedOut) {
        const bool onTarget = targetMoonlight ? kernel.streaming() : !kernel.streaming() && !kernel.starting();
        const bool matches = modeField.isEmpty() ||
          (event.value(modeField).isBool() && event.value(modeField).toBool() == modeValue);
        if (onTarget && matches) {
          modeRequest.invalidate();
          modeTimedOut = false;
        } else if (modeRequest.isValid() && modeRequest.elapsed() >= 45000) {
          modeRequest.invalidate();
          modeTimedOut = true;
          pendingColor = -1;
        }
      }
      QStringList notices;
      if (event["kernel"].isString() && !kernel.starting()) {
        const bool moonlight = kernel.streaming();
        if (activeMoonlight != moonlight) {
          activeMoonlight = moonlight;
          applyRemoteCursor();
          notices.append(kernel.state == "secure-desktop" ? "Windows 安全桌面 · 由 RustDesk 显示"
              : moonlight ? "已切换到 Moonlight 引擎" : "已切换到 RustDesk 引擎");
        }
      }
      const auto actual = event["trueColor"];
      if (actual.isBool() && pendingColor == int(actual.toBool()) &&
          (!pendingMoonlight || kernel.streaming())) {
        pendingColor = -1;
        notices.append(actual.toBool() ? "已切换到真彩" : "已切换到常规色彩");
      }
      if (!notices.isEmpty()) {
        sessionToast->setText(notices.join(QStringLiteral(" · ")));
        sessionToast->adjustSize();
        positionToast();
        sessionToast->raise();
        sessionToast->show();
        toastTimer->start(2000);
      }
      measurements.record(event, sampleClock.elapsed());
      refreshVideoMode();
      refreshStats();
    } else if (type == "peer") {
      remotePlatform = text(event, "platform");
      refreshStats();
      restoreDisplay();
      screen->setPeerPlatform(remotePlatform);
      applyRemoteCursor();
      remoteVersion = text(event, "version");
      isWindows = remotePlatform == "Windows";
      if (secureAttention) {
        const bool available = isWindows && flag(event, "sas");
        secureAttention->setEnabled(available);
        secureAttention->setProperty("subtitle", available ? "" : "需要被控端 Windows 安全注意序列服务");
      }
      refreshScale();
      updateVirtualDisplay();
    } else if (type == "ownedDisplays") {
      ownedDisplays = event["owned"].toObject();
      refreshDisplay();
    } else if (type == "message" && hostMute && text(event, "kind").startsWith("meetdesk-mute-")) {
      hostMute->setEnabled(true);
      hostMute->setChecked(text(event, "title") == "true");
    } else if (type == "nativeDisplays") {
      ownedDisplays = event["owned"].toObject();
      if (hostMute) {
        hostMute->setEnabled(event["muted"].isBool());
        hostMute->setChecked(flag(event, "muted"));
      }
      displayProtocolKnown = true;
      nativeDisplays = flag(event, "supported");
      curtainSupported = flag(event, "curtain");
      if (superScreen) {
        virtualOnlySupported = flag(event, "virtualOnlySupported");
        setVirtualOnly(flag(event, "virtualOnly"));
        superEnabled = flag(event, "exclusive");
        superScreen->setChecked(superEnabled);
        superScreen->setEnabled(curtainSupported);
        removeVirtual->setEnabled(nativeDisplays && !virtualOnly && flag(event, "extended"));
      }
      refreshDisplay();
      updateVirtualDisplay();
    } else if (type == "message" && virtualOnlyAction && text(event, "kind").startsWith("meetdesk-virtual-only-")) {
      if (screen->layoutPending) {
        screen->frame = {};
        screen->refreshViewport();
      }
      screen->layoutPending = false;
      setVirtualOnly(text(event, "kind") == "meetdesk-virtual-only-on");
      removeVirtual->setEnabled(!virtualOnly && !ownedDisplays.isEmpty());
      refreshDisplay();
      updateVirtualDisplay();
    } else if (type == "message" && superScreen && (text(event, "kind").startsWith("meetdesk-super-") ||
               text(event, "kind").startsWith("meetdesk-display") || text(event, "kind") == "meetdesk-virtual-display-error")) {
      const auto kind = text(event, "kind");
      if (kind == "meetdesk-display-updated") removeVirtual->setEnabled(nativeDisplays);
      if (kind == "meetdesk-displays-removed") removeVirtual->setEnabled(false);
      if (kind == "meetdesk-super-on" || kind == "meetdesk-super-off")
        superEnabled = kind == "meetdesk-super-on";
      if (kind.startsWith("meetdesk-super-") || kind == "meetdesk-virtual-display-error") {
        superScreen->setChecked(superEnabled);
        superScreen->setEnabled(curtainSupported);
      }
      if (kind == "meetdesk-display-updated" || kind == "meetdesk-virtual-display-error") {
        if (kind == "meetdesk-virtual-display-error") {
          screen->layoutPending = false;
          virtualOnlyAction->setEnabled(virtualOnlySupported);
        }
        createTimeout->stop();
        virtualDisplay->setProperty("busy", false);
        updateVirtualDisplay();
      }
    } else if (type == "virtualDisplay") {
      nextVirtual = event["index"].toInt(-1);
      updateVirtualDisplay();
    } else if (type == "options") {
      if (autoLock) autoLock->setChecked(flag(event, "autoLock"));
      if (event["volume"].isDouble() && !volumeSlider->isSliderDown()) {
        volume = qBound(0, event["volume"].toInt(), 100);
        const QSignalBlocker guard(volumeSlider);
        volumeSlider->setValue(volume);
        if (volumeText) volumeText->setText(QString::number(volume) + "%");
      }
      localVersion = text(event, "version");
      const int mbps = number(event, "targetMbps");
      const bool custom = event["customBitrate"].toBool(mbps > 0 && mbps != 1 && mbps != 8 && mbps != 14 && mbps != 30);
      lastCustomBitrate = qBound(1, event["customMbps"].toInt(custom ? mbps : 20), maxBitrate);
      setBitrateLabel(event["targetKbps"].toInt(mbps * 1000), custom);
      setFrameRateLabel(number(event, "targetFps"));
      setEncoding(text(event, "quality"));
      hdrRequested = flag(event, "hdrRequested");
      softwareDecode->setChecked(flag(event, "softwareDecode"));
      trueColorRequested = flag(event, "trueColorRequested");
      refreshVideoMode();
      if (clipboard)
        clipboard->setChecked(flag(event, "clipboard"));
    } else if (type == "blocked" && blockInput) {
      blockInput->setChecked(flag(event, "enabled"));
    } else if (type == "clipboard" && clipboard) {
      clipboard->setChecked(flag(event, "enabled"));
    } else if (type == "permission" && clipboard && text(event, "name") == "clipboard") {
      clipboard->setEnabled(flag(event, "enabled"));
    } else if (type == "cursor" && !viewOnly) {
      QPixmap pixmap;
      if (pixmap.loadFromData(QByteArray::fromBase64(text(event, "png").toLatin1()), "PNG")) {
        if (cursors.size() >= 32)
          cursors.clear();
        currentCursorId = text(event, "id");
        cursors.insert(currentCursorId, {pixmap, QPoint(number(event, "x"), number(event, "y"))});
        applyRemoteCursor();
      }
    } else if (type == "cursorId" && !viewOnly) {
      currentCursorId = text(event, "id");
      applyRemoteCursor();
    } else if (type == "voice" && voice) {
      voice->setChecked(flag(event, "active"));
    } else if (type == "message" && text(event, "kind") != "success") {
      status->show();
    }
  }

  void positionToast()
  {
    sessionToast->move(qMax(0, (screen->width() - sessionToast->width()) / 2), 24);
  }

  bool eventFilter(QObject* object, QEvent* event) override
  {
    if (object == screen && event->type() == QEvent::Resize) {
      applyRemoteCursor();
      if (!sessionToast->isHidden()) positionToast();
    }
    return SessionWindow::eventFilter(object, event);
  }

#ifdef Q_OS_WIN
  bool nativeEvent(const QByteArray& type, void* message, qintptr* result) override
  {
    const auto* msg = static_cast<const MSG*>(message);
    // WS_THICKFRAME provides native resizing, but Qt owns the entire frame.
    // Suppress the default border repaint on focus changes and partial redraws.
    if (msg->message == WM_NCACTIVATE && !IsIconic(msg->hwnd)) {
      *result = DefWindowProcW(msg->hwnd, WM_NCACTIVATE, msg->wParam, -1);
      return true;
    }
    if (msg->message == WM_NCPAINT && !IsIconic(msg->hwnd)) {
      *result = 0;
      return true;
    }
    if (msg->message == WM_NCCALCSIZE && !IsZoomed(msg->hwnd)) {
      *result = 0;
      return true;
    }
    if (msg->message == WM_NCHITTEST && !isFullScreen()) {
      POINT client = {short(LOWORD(msg->lParam)), short(HIWORD(msg->lParam))};
      ScreenToClient(msg->hwnd, &client);
      const QPoint point = (QPointF(client.x, client.y) / devicePixelRatioF()).toPoint();
      QWidget* target = childAt(point);
      if (!isMaximized()) {
        // The normal resize band covers the center of a 12-DIP scrollbar.
        // Keep its track and thumb draggable, with a narrow outer resize edge.
        const bool overScrollBar = qobject_cast<QScrollBar*>(target) != nullptr;
        const int edge = overScrollBar ? 2 : 7;
        const bool l = point.x() < edge, r = point.x() >= width() - edge;
        const bool t = point.y() < edge, b = point.y() >= height() - edge;
        if (l || r || t || b) {
          *result = t ? (l ? HTTOPLEFT : r ? HTTOPRIGHT : HTTOP)
                      : b ? (l ? HTBOTTOMLEFT : r ? HTBOTTOMRIGHT : HTBOTTOM)
                          : l ? HTLEFT : HTRIGHT;
          return true;
        }
        if (overScrollBar) {
          *result = HTCLIENT;
          return true;
        }
      }
      if (target && (target->objectName() == "sessionBar" || target->property("caption").toBool())) {
        *result = HTCAPTION;
        return true;
      }
    }
    return SessionWindow::nativeEvent(type, message, result);
  }
#endif

  bool event(QEvent* event) override
  {
    const bool handled = SessionWindow::event(event);
#ifndef Q_OS_MACOS
    if (event->type() == QEvent::Resize && controlCenter) {
      const bool wide = width() >= 840;
      if (!displayTabs->property("wide").isValid() || displayTabs->property("wide").toBool() != wide) {
        displayTabs->setProperty("wide", wide);
        displayTabs->setStyleSheet(wide ? QStringLiteral("QTabBar::tab:only-one { padding-right: 140px; }")
                                       : QStringLiteral("QTabBar::tab:!only-one { min-width: 34px; padding: 3px 5px; }"));
        updateDisplayTabLabels();
      }
      const bool compact = width() < 640;
      const auto style = compact ? Qt::ToolButtonIconOnly : Qt::ToolButtonTextBesideIcon;
      if (controlCenter->toolButtonStyle() != style) {
        controlCenter->setToolButtonStyle(style);
        controlCenter->setMaximumWidth(compact ? 34 : QWIDGETSIZE_MAX);
        auto* header = controlCenter->parentWidget();
        header->layout()->setSpacing(compact ? 2 : 4);
        if (auto* logo = header->findChild<QLabel*>("sessionLogo"))
          logo->setVisible(!compact);
      }
    }
#endif
#ifdef Q_OS_WIN
    if (event->type() == QEvent::Show || event->type() == QEvent::WindowStateChange) {
      QTimer::singleShot(0, this, [this] {
        if (!isVisible() || isFullScreen()) return;
        const auto hwnd = reinterpret_cast<HWND>(winId());
        const auto style = GetWindowLongPtrW(hwnd, GWL_STYLE);
        const auto resizable = style | WS_THICKFRAME | WS_MAXIMIZEBOX;
        if (style != resizable) {
          SetWindowLongPtrW(hwnd, GWL_STYLE, resizable);
          SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                       SWP_FRAMECHANGED | SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOMOVE | SWP_NOSIZE);
          update();
        }
        const DWORD corner = 2; // DWMWCP_ROUND on Windows 11
        DwmSetWindowAttribute(hwnd, 33, &corner, sizeof(corner));
      });
    }
#endif
    if (event->type() == QEvent::ScreenChangeInternal
#if QT_VERSION >= QT_VERSION_CHECK(6, 6, 0)
        || event->type() == QEvent::DevicePixelRatioChange
#endif
    ) {
      if (screen && screen->viewport) screen->refreshViewport();
      applyRemoteCursor();
    }
    return handled;
  }

  void changeEvent(QEvent* event) override
  {
    SessionWindow::changeEvent(event);
    if (event->type() == QEvent::WindowStateChange && fullscreen) {
      withSymbol(fullscreen, isFullScreen() ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                 isFullScreen() ? QStyle::SP_TitleBarNormalButton : QStyle::SP_TitleBarMaxButton);
#ifdef Q_OS_WIN
      if (auto* button = findChild<QToolButton*>("captionMaximize"))
        button->setIcon(bundledControlIcon(isMaximized() || isFullScreen() ? "restore" : "max"));
#endif
      fullscreen->setText(isFullScreen() ? "退出全屏幕" : "进入全屏幕");
    }
  }

private:
  bool initialSizePending = true;

  void fitInitialViewport()
  {
    const auto* display = QWidget::screen();
    if (isMaximized() || isFullScreen() || !display)
      return;

    // Measure the toolbar and borders after the connection status has disappeared.
    layout()->activate();
    centralWidget()->layout()->activate();
    const QRect available = display->availableGeometry();
    const QSize chrome = size() - screen->size();
    const QSize decorations = frameGeometry().size() - size();
    const QSize limit = available.size() - decorations - chrome;
    if (limit.isEmpty())
      return;

    const QSize remote = screen->remote.isEmpty() ? screen->frame.size() : screen->remote.size();
    // Remote dimensions are pixels. Qt sizes windows in device-independent units.
    const auto dpr = devicePixelRatioF();
    const QSize local = display->geometry().size();
    constexpr qreal screenFraction = 0.8;
    const QSizeF threshold = (QSizeF(local) * dpr) * screenFraction;
    QSize viewport;
    if (remote.width() > threshold.width() || remote.height() > threshold.height()) {
      const int width = qMin(qRound(local.width() * screenFraction), limit.width());
      viewport = remote.scaled(width, limit.height(), Qt::KeepAspectRatio);
    } else {
      viewport = (QSizeF(remote) / dpr).toSize();
      if (viewport.width() > limit.width() || viewport.height() > limit.height())
        viewport.scale(limit, Qt::KeepAspectRatio);
    }
    const QSize target = viewport + chrome;
    setMinimumSize(minimumSize().boundedTo(target).expandedTo(minimumSizeHint()));
    resize(target);
    QRect bounds = frameGeometry();
    bounds.moveCenter(available.center());
    move(bounds.topLeft());
  }

  void applyRemoteCursor()
  {
    if (!screen || viewOnly)
      return;
    if (embeddedCursor || (activeMoonlight && screen->macPeer)) {
      screen->setCursor(Qt::BlankCursor);
      return;
    }
    const auto it = cursors.constFind(currentCursorId);
    if (it == cursors.cend()) {
      screen->setCursor(Qt::ArrowCursor);
      return;
    }
    const QSize source = screen->remote.size().isEmpty() ? screen->frame.size() : screen->remote.size();
    if (source.isEmpty()) return;
    const QSizeF canvas = screen->area().size();
    const qreal sx = qreal(canvas.width()) / source.width();
    const qreal sy = qreal(canvas.height()) / source.height();
    const qreal dpr = screen->devicePixelRatioF();
    const QSize bitmap(qMax(1, qRound(it->pixmap.width() * sx * dpr)),
                       qMax(1, qRound(it->pixmap.height() * sy * dpr)));
    auto pixmap = it->pixmap.scaled(bitmap, Qt::IgnoreAspectRatio, Qt::SmoothTransformation);
    pixmap.setDevicePixelRatio(dpr);
    screen->setCursor(QCursor(pixmap, qRound(it->hotspot.x() * sx), qRound(it->hotspot.y() * sy)));
  }

  static bool isTransportFailure(const QString& detail)
  {
    const auto reason = detail.toLower();
    return reason == "reset by the peer" || reason == "timeout" ||
           reason == "deadline has elapsed" || reason == "rendezvous connection is reset by the peer" ||
           reason == "failed to make direct connection to remote desktop" ||
           reason == "remote desktop is offline" ||
           reason.startsWith("failed to connect") ||
           reason.startsWith("failed to resolve") ||
           reason.contains("connection reset") || reason.contains("timed out") ||
           reason.contains("network is unreachable") || reason.contains("broken pipe") ||
           reason.contains("os error 10050") || reason.contains("os error 10051") ||
           reason.contains("os error 10052") || reason.contains("os error 10053") ||
           reason.contains("os error 10054") || reason.contains("os error 10060") ||
           reason.contains("os error 10061") || reason.contains("os error 10065");
  }

  QTimer reconnectTimer;
  void setFrameReady(bool readyForInput)
  {
    receivedFrame = readyForInput;
    screen->setFrameReady(readyForInput);
  }

  void resetMeasurements()
  {
    cancelDisplayRestore();
    measurements = {};
    setFrameReady(false);
    activeMoonlight = false;
    paintInterval.invalidate();
    paintFps.clear();
    lastPaintCount = screen->paintedFrames;
  }

  void markDisconnected()
  {
    ready = false;
    relay->setEnabled(false);
    path.clear();
    transport.clear();
#ifndef Q_OS_MACOS
    const auto state = sessionEnded ? QStringLiteral("连接已结束") : QStringLiteral("正在重连");
    connection->setText(state);
    connection->setAccessibleName("网络状态 · " + state);
    connection->setToolTip(state + " · 查看网络状态与传输统计");
#ifdef Q_OS_WIN
    connection->setIcon(bundledControlIcon("cellularbars"));
#endif
#endif
    resetMeasurements();
    toastTimer->stop();
    sessionToast->hide();
    refreshStats();
  }
  int secondsToRetry = 0;
  void showRetryCountdown()
  {
    showConnectionProgress(QString("连接已中断，%1 秒后自动重连…").arg(secondsToRetry));
  }
  bool grantPending = false;
  QLabel* connectionNotice;
  void showFrameWait()
  {
    showConnectionProgress(screen->frame.isNull() ? "已连接，正在等待画面…" : "已重新连接，正在等待新画面…");
  }
  void showConnectionProgress(const QString& message)
  {
    // Keep the last image and scroll ranges fixed until the first new frame.
    if (screen->frame.isNull() && !ready) {
      status->setText(message);
      status->show();
      return;
    }
    status->hide();
    connectionNotice->setText(message);
    connectionNotice->adjustSize();
    connectionNotice->raise();
    connectionNotice->show();
  }
  void showGrantWait()
  {
    showConnectionProgress(ready ? "会话授权暂时无法续期，正在重试…" : "连接已中断，正在等待会话授权…");
  }
  bool established = false;
  bool sessionEnded = false;
  int retryDelay = 1;
  const bool viewOnly;
  Screen* screen = nullptr;
  QJsonObject ownedDisplays;
  QMenu* securityMenu = nullptr;
  QAction* secureAttention = nullptr;
  QAction* blockInput = nullptr;
  QAction* hostMute = nullptr;
  QAction* autoLock = nullptr;
  QMenu* displayMenu;
  QActionGroup* displayChoices;
  QAction* displaySeparator = nullptr;
  QAction* nextDisplay;
  QTimer* createTimeout = nullptr;
  QAction* virtualDisplay = nullptr;
  QAction* superScreen = nullptr;
  QAction* virtualOnlyAction = nullptr;
  bool virtualOnlySupported = false;
  bool virtualOnly = false;
  QAction* removeVirtual = nullptr;
  bool displayProtocolKnown = false;
  bool nativeDisplays = false;
  bool curtainSupported = false;
  bool superEnabled = false;
  QAction* voice = nullptr;
  QAction* clipboard = nullptr;
  QAction* fullscreen = nullptr;
  QAction* scaleSeparator = nullptr;
  QAction* customBitrate;
  QAction* enableCustomBitrate;
  QAction* relay = nullptr;
  QList<QAction*> bitratePresets;
  QList<QAction*> frameRates;
  QMenu* resolution = nullptr;
  QMenu* encodingMenu;
  QAction* softwareDecode;
  QAction* moonlightKernel = nullptr;
  QAction* rustdeskKernel = nullptr;
  QAction* hdr = nullptr;
  QAction* trueColor;
  QAction* regularColor;
  QList<QAction*> scaleChoices;
  QList<int> displayLimits;
  QList<int> displayDpi;
#ifdef Q_OS_MACOS
  std::unique_ptr<MacSessionToolbar> toolbar;
  QSlider* bitrateSlider;
#else
  QTabBar* displayTabs;
  QToolButton* connection;
  QToolButton* controlCenter = nullptr;
  QLabel* networkDetails;
  QLabel* elapsed;
#endif
  QSlider* volumeSlider = nullptr;
  QLabel* volumeText = nullptr;
  QElapsedTimer clock;
  struct RemoteCursor {
    QPixmap pixmap;
    QPoint hotspot;
  };
  QHash<QString, RemoteCursor> cursors;
  QString currentCursorId;
  QElapsedTimer sampleClock;
  SessionQuality measurements;
  bool receivedFrame = false;
  QString path;
  QString transport;
  QString remotePlatform;
  QString remoteVersion;
  QString localVersion;
  bool embeddedCursor = false;
  bool isWindows = false;
  int nextVirtual = -1;
  bool showStats = false;
  bool hdrRequested = false;
  bool trueColorRequested = false;
  int pendingColor = -1;
  bool activeMoonlight = false;
  bool pendingMoonlight = false;
  QElapsedTimer modeRequest;
  QString modeField;
  bool modeValue = false;
  bool targetMoonlight = false;
  bool modeTimedOut = false;
  QLabel* sessionToast;
  QTimer* toastTimer;
  int volume = 100;
  int currentDisplay = 0;
  static constexpr int maxBitrate = 500;
  int targetKbps = 0;
  int targetFps = 60;
  QElapsedTimer paintInterval;
  quint64 lastPaintCount = 0;
  QString paintFps;
  int lastCustomBitrate = 20;

  static QAction* withSymbol(QAction* action, const char* symbol,
                              QStyle::StandardPixmap fallback = QStyle::SP_FileDialogContentsView)
  {
    action->setProperty("symbol", symbol);
    action->setIconVisibleInMenu(true);
    auto icon = bundledControlIcon(symbol, !action->property("destructive").toBool());

#if !defined(Q_OS_MACOS) && !defined(Q_OS_WIN)
    if (icon.isNull())
      icon = qApp->style()->standardIcon(fallback);
#else
    Q_UNUSED(fallback);
#endif
    action->setIcon(icon);
    return action;
  }

  static QMenu* section(QMenu* parent, const QString& name, const char* symbol,
                        QStyle::StandardPixmap fallback = QStyle::SP_FileDialogContentsView)
  {
    auto* menu = parent->addMenu(name);
    withSymbol(menu->menuAction(), symbol, fallback);
    return menu;
  }

  void buildQualityMenu(QMenu* controls, QMenu* more)
  {
    auto* quality = section(controls, "画质", "photo");
#ifdef Q_OS_WIN
    quality->setMinimumWidth(310);
#endif
    const std::array<std::pair<const char*, int>, 6> presets{
      { { "自动", 0 }, { "原画 30M", 30000 }, { "超清 14M", 14000 }, { "高清 8M", 8000 }, { "弱网 1M", 1000 }, { "极弱网 500 kbps", 500 } }
    };
    for (const auto& [name, kbps] : presets) {
      auto* preset = quality->addAction(QString::fromUtf8(name), this, [this, value = kbps] {
        setBitrate(value);
      });
      if (kbps == 500)
        preset->setProperty("subtitle", "Moonlight 长边最高 640 像素，自动帧率最高 15 fps");
      else if (kbps == 1000)
        preset->setProperty("subtitle", "Moonlight 长边最高 960 像素，自动帧率最高 20 fps");
      preset->setData(kbps);
      preset->setCheckable(true);
      bitratePresets.append(preset);
    }
    auto* custom = section(quality, "自定义", "slider.horizontal.3");
    customBitrate = custom->menuAction();
    customBitrate->setCheckable(true);
    enableCustomBitrate = custom->addAction("启用自定义码率", this, [this](bool enabled) {
      setBitrate(enabled ? lastCustomBitrate * 1000 : 0, enabled);
    });
    withSymbol(enableCustomBitrate, "speedometer");
    enableCustomBitrate->setCheckable(true);
    custom->addSeparator();
#ifdef Q_OS_MACOS
    bitrateSlider = addSlider(custom, "码率", " Mbps", 1, maxBitrate, lastCustomBitrate, "speedometer");
    bitrateSlider->setProperty("showMaximum", true);
    connect(bitrateSlider, &QSlider::valueChanged, this, [this](int mbps) { setBitrate(mbps * 1000, true); });
#else
    custom->addAction("码率…", this, [this] {
      bool accepted = false;
      const int mbps = QInputDialog::getInt(this, "串流码率", "目标码率 (Mbps)",
                                          lastCustomBitrate, 1, maxBitrate, 1, &accepted);
      if (accepted)
        setBitrate(mbps * 1000, true);
    });
#endif

    quality->addSeparator();
    for (int fps : { 0, 240, 180, 165, 144, 120, 90, 60, 30 }) {
      auto* rate = quality->addAction(fps ? QString("%1 帧").arg(fps) : QStringLiteral("跟随目标显示器"), this, [this, fps] {
        send({ { "action", "frameRate" }, { "fps", fps } });
        setFrameRateLabel(fps);
      });
      rate->setCheckable(true);
      rate->setData(fps);
      frameRates.append(rate);
    }

    quality->addSeparator();
    const auto selectColor = [this](bool enabled) {
      const VideoKernel kernel{text(measurements.values(), "kernel")};
      pendingMoonlight = kernel.streaming();
      trackMode(pendingMoonlight || kernel.starting(), "trueColor", enabled);
      const auto current = measurements.values().value("trueColor");
      pendingColor = current.isBool() && current.toBool() == enabled ? -1 : int(enabled);
      trueColorRequested = enabled;
      send({ { "action", "color" }, { "trueColor", enabled } });
      refreshVideoMode();
    };
    trueColor = quality->addAction("真彩", this, [selectColor] { selectColor(true); });
    regularColor = quality->addAction("常规色彩", this, [selectColor] { selectColor(false); });
    withSymbol(trueColor, "paintpalette");
    withSymbol(regularColor, "circle.lefthalf.filled");
    trueColor->setCheckable(true);
    regularColor->setCheckable(true);
    if (!viewOnly) {
      quality->addSeparator();
      hdr = quality->addAction("HDR", this, [this] {
        hdrRequested = !hdrRequested;
        pendingColor = -1;
        trackMode(true, "hdr", hdrRequested);
        send({ { "action", "hdr" }, { "enabled", hdrRequested } });
        refreshVideoMode();
      });
      withSymbol(hdr, "sun.max");
      hdr->setCheckable(true);
    }
    auto* kernel = section(more, "远控内核", "cpu", QStyle::SP_ComputerIcon);
    moonlightKernel = kernel->addAction("Moonlight", this, [this] { selectKernel(true); });
    rustdeskKernel = kernel->addAction("RustDesk", this, [this] { selectKernel(false); });
    moonlightKernel->setCheckable(true);
    rustdeskKernel->setCheckable(true);
    quality->addSeparator();
    relay = quality->addAction("使用安全中转连接", this, [this] {
      relay->setEnabled(false);
      send({ { "action", "useRelay" } });
    });
    withSymbol(relay, "shield");
    relay->setProperty("subtitle", "画面卡顿时可尝试，仅本次会话生效。");
    relay->setEnabled(false);

    softwareDecode = more->addAction("Moonlight 软件解码", this, [this](bool enabled) {
      send({{"action", "softwareDecode"}, {"enabled", enabled}});
    });
    softwareDecode->setCheckable(true);

    encodingMenu = section(more, "编码预设", "slider.horizontal.3");
    const std::array<std::pair<const char*, const char*>, 3> levels{
      { { "均衡", "balanced" }, { "画质优先", "best" }, { "延迟优先", "low" } }
    };
    for (const auto& level : levels) {
      auto* item = encodingMenu->addAction(QString::fromUtf8(level.first), this, [this, mode = level.second] {
        send({ { "action", "quality" }, { "quality", QLatin1String(mode) } });
        setBitrateLabel(0, false);
        setEncoding(QLatin1String(mode));
      });
      item->setCheckable(true);
      item->setData(QLatin1String(level.second));
    }
    auto* customEncoding = encodingMenu->addAction("自定义码率");
    customEncoding->setData(QStringLiteral("custom"));
    customEncoding->setCheckable(true);
    customEncoding->setEnabled(false);
    customEncoding->setVisible(false);
    setBitrateLabel(0, false);
    setFrameRateLabel(0);
    refreshVideoMode();
  }

  void buildWindowMenu(QMenu* controls)
  {
    auto* menu = section(controls, "窗口", "macwindow", QStyle::SP_TitleBarNormalButton);
    auto* sizing = new QActionGroup(menu);
    const auto addMode = [this, menu, sizing](const QString& name, Screen::Sizing mode, const char* symbol) {
      auto* action = menu->addAction(name, this, [this, mode] {
        screen->sizing = mode;
        screen->refreshViewport();
        applyRemoteCursor();
        screen->update();
      });
      withSymbol(action, symbol);
      action->setCheckable(true);
      action->setChecked(mode == Screen::Sizing::Fit);
      sizing->addAction(action);
    };
    addMode("自适应", Screen::Sizing::Fit, "arrow.up.left.and.down.right.magnifyingglass");
    addMode("实际大小 1:1", Screen::Sizing::Actual, "1.square");
    addMode("铺满画面", Screen::Sizing::Stretch, "arrow.up.left.and.arrow.down.right");
#ifdef Q_OS_MACOS
    menu->addSeparator();
    auto* opacity = addSlider(section(menu, "不透明度", "circle.lefthalf.filled"),
                              "不透明度", "%", 30, 100, 100, "circle.lefthalf.filled");
    connect(opacity, &QSlider::valueChanged, this, [this](int percent) {
      setWindowOpacity(percent / 100.0);
    });
#endif
  }

  void buildSoundMenu(QMenu* controls)
  {
    auto* sound = section(controls, "声音", "speaker.wave.2", QStyle::SP_MediaVolume);
#ifdef Q_OS_MACOS
    volumeSlider = addSlider(sound, "播放音量", "%", 0, 100, volume, "speaker.wave.2");
    volumeSlider->setProperty("continuousTracking", true);
#else
    auto* action = new QWidgetAction(sound);
    auto* row = new QWidget;
    auto* layout = new QHBoxLayout(row);
    layout->setContentsMargins(12, 6, 12, 6);
    auto* label = new QLabel("播放音量");
    volumeSlider = new QSlider(Qt::Horizontal);
    volumeSlider->setAccessibleName(label->text());
    volumeSlider->setMinimumWidth(112);
    volumeSlider->setRange(0, 100);
    volumeSlider->setValue(volume);
    volumeText = new QLabel(QString::number(volume) + "%");
    volumeText->setMinimumWidth(volumeText->fontMetrics().horizontalAdvance("100%"));
    volumeText->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
    layout->addWidget(label);
    layout->addWidget(volumeSlider);
    layout->addWidget(volumeText);
    action->setDefaultWidget(row);
    sound->addAction(action);
#endif
    connect(volumeSlider, &QSlider::valueChanged, this, [this](int percent) {
      if (volumeText) volumeText->setText(QString::number(percent) + "%");
      setVolume(percent);
    });
    withSymbol(sound->addAction("切换控制端静音", this, [this] { toggle("disable-audio"); }),
               "speaker.slash", QStyle::SP_MediaVolumeMuted);
  }

  void buildControlMenus(QMenu* controls)
  {
    auto* security = securityMenu = section(controls, "安全状态", "lock.shield", QStyle::SP_VistaShield);
    hostMute = security->addAction("被控静音", this, [this](bool enabled) {
      hostMute->setChecked(!enabled);
      hostMute->setEnabled(false);
      send({ { "action", "hostMute" }, { "enabled", enabled } });
    });
    withSymbol(hostMute, "speaker.slash", QStyle::SP_MediaVolumeMuted);
    hostMute->setCheckable(true);
    hostMute->setEnabled(false);
    autoLock = security->addAction("自动锁屏", this, [this] { toggle("lock-after-session-end"); });
    withSymbol(autoLock, "lock.circle");
    autoLock->setCheckable(true);
    withSymbol(security->addAction("锁定远程桌面", this, [this] { send({ { "action", "lock" } }); }),
               "lock", QStyle::SP_VistaShield);
    secureAttention = security->addAction("发送 Ctrl+Alt+Del", this, [this] { send({ { "action", "ctrlAltDel" } }); });
    withSymbol(secureAttention, "keyboard");
    secureAttention->setEnabled(false);
    blockInput = security->addAction("阻止被控端本地输入", this, [this](bool enabled) {
      toggle(enabled ? "block-input" : "unblock-input");
    });
    withSymbol(blockInput, "hand.raised");
    blockInput->setCheckable(true);

    auto* devices = section(controls, "外设", "cable.connector");
    clipboard = withSymbol(devices->addAction("共享剪贴板", this, [this] { toggle("disable-clipboard"); }),
                           "clipboard");
    clipboard->setCheckable(true);
    voice = withSymbol(devices->addAction("语音通话"), "mic", QStyle::SP_MediaVolume);
    voice->setCheckable(true);
    connect(voice, &QAction::triggered, this, [this](bool enabled) {
      send({ { "action", "voice" }, { "enabled", enabled } });
    });

    auto* tools = section(controls, "工具", "shippingbox");
    withSymbol(tools->addAction("文件传输", this, [this] {
      send({ { "action", "openTool" }, { "tool", "files" } });
    }), "folder", QStyle::SP_DirIcon);
    withSymbol(tools->addAction("远程终端", this, [this] {
      send({ { "action", "openTool" }, { "tool", "terminal" } });
    }), "terminal");
    withSymbol(tools->addAction("端口映射", this, [this] {
      send({ { "action", "openTool" }, { "tool", "tunnel" } });
    }), "point.3.connected.trianglepath.dotted");
  }

#ifdef Q_OS_MACOS
  static QSlider* addSlider(QMenu* menu, const QString& caption, const QString& unit,
                            int minimum, int maximum, int value, const char* symbol)
  {
    auto* action = new QWidgetAction(menu);
    action->setText(caption);
    withSymbol(action, symbol);
    auto* slider = new QSlider(Qt::Horizontal);
    slider->setRange(minimum, maximum);
    slider->setValue(value);
    slider->setProperty("unit", unit);
    action->setDefaultWidget(slider);
    menu->addAction(action);
    return slider;
  }
#else
  QWidget* buildQtHeader(QMenu* controls)
  {
    auto* header = new QWidget;
    header->setObjectName("sessionBar");
    auto* bar = new QHBoxLayout(header);
    header->setMinimumHeight(40);
    bar->setContentsMargins(10, 0, 8, 0);
    bar->setSpacing(4);
    auto* deviceName = new ElidedLabel(device);
    deviceName->setObjectName("sessionDeviceName");
    deviceName->setMinimumWidth(qMin(deviceName->sizeHint().width(),
                                     deviceName->fontMetrics().horizontalAdvance("设备…")));
    deviceName->setMaximumWidth(160);
    deviceName->setSizePolicy(QSizePolicy::Maximum, QSizePolicy::Preferred);
    bar->addWidget(deviceName);
    if (securityMenu) {
      auto* security = new QToolButton;
      security->setIcon(securityMenu->menuAction()->icon());
      security->setToolTip(securityMenu->title());
      security->setAccessibleName(securityMenu->title());
      security->setFixedSize(28, 28);
      security->setMenu(securityMenu);
      security->setPopupMode(QToolButton::InstantPopup);
      bar->addWidget(security);
    }
    displayTabs = new QTabBar;
    displayTabs->setExpanding(false);
    displayTabs->setDrawBase(false);
    displayTabs->setElideMode(Qt::ElideRight);
    displayTabs->setUsesScrollButtons(true);
    displayTabs->setIconSize(QSize(20, 20));
    displayTabs->setSizePolicy(QSizePolicy::Maximum, QSizePolicy::Preferred);
    displayTabs->setAccessibleName("选择远端显示屏");
    connect(displayTabs, &QTabBar::tabBarClicked, this, [this](int i) {
      if (i < 0) return;
      if (!viewOnly) screen->setFocus(Qt::MouseFocusReason);
      // The current tab can supersede an automatic switch still in flight.
      if (i != selectedDisplay()) selectDisplay(i);
    });
    bar->addWidget(displayTabs, 0, Qt::AlignBottom);
    if (virtualDisplay) {
      auto* add = new QPushButton("＋");
      add->setFixedSize(28, 28);
      add->setAccessibleName(virtualDisplay->text());
#ifdef Q_OS_WIN
      add->setObjectName("addVirtualDisplay");
      add->setText({});
      add->setIcon(bundledControlIcon("add"));
      add->setIconSize(QSize(28,28));
#endif
      add->setToolTip(virtualDisplay->text());
      add->setEnabled(virtualDisplay->isEnabled());
      connect(add, &QPushButton::clicked, virtualDisplay, &QAction::trigger);
      connect(virtualDisplay, &QAction::changed, add, [this, add] {
#ifndef Q_OS_WIN
        add->setText(virtualDisplay->property("busy").toBool() ? QString() : QStringLiteral("＋"));
#endif
        add->setEnabled(virtualDisplay->isEnabled());
      });
      auto* spin = new QTimer(add);
      connect(spin, &QTimer::timeout, add, [add, angle = 0]() mutable {
        QPixmap ring(20, 20);
        ring.fill(Qt::transparent);
        QPainter painter(&ring);
        painter.setRenderHint(QPainter::Antialiasing);
        painter.setPen(QPen(add->palette().color(QPalette::ButtonText), 2));
        painter.drawArc(3, 3, 14, 14, angle * 16, 260 * 16);
        painter.end();
        add->setIcon(QIcon(ring));
        angle = (angle + 30) % 360;
      });
      connect(virtualDisplay, &QAction::changed, spin, [this, spin, add] {
        if (virtualDisplay->property("busy").toBool()) spin->start(65);
        else {
          spin->stop();
#ifdef Q_OS_WIN
          add->setIcon(bundledControlIcon("add"));
#else
          add->setIcon(QIcon());
#endif
        }
      });
      bar->addWidget(add);
    }
    connection = new QToolButton;
    connection->setAccessibleName("网络状态");
    connection->setToolTip("网络状态");
    connection->setIcon(bundledControlIcon("point.3.connected.trianglepath.dotted"));
    connection->setText("连接中");
    connection->setToolButtonStyle(Qt::ToolButtonIconOnly);
    connection->setFixedSize(28, 28);
    auto* network = new QMenu(connection);
    auto* details = new QWidgetAction(network);
    networkDetails = new QLabel;
    networkDetails->setTextFormat(Qt::RichText);
    networkDetails->setContentsMargins(12, 8, 12, 8);
    details->setDefaultWidget(networkDetails);
    network->addAction(details);
    connection->setMenu(network);
    connection->setPopupMode(QToolButton::InstantPopup);
    bar->addWidget(connection);
    elapsed = label("00:00:00");
    elapsed->setToolTip("连接时长");
    elapsed->setAccessibleName("连接时长");
    elapsed->setObjectName("sessionElapsed");
    elapsed->setAlignment(Qt::AlignCenter);
    elapsed->setMinimumWidth(elapsed->fontMetrics().horizontalAdvance("88:88:88"));
    bar->addWidget(elapsed);
    bar->addStretch();
    if (voice) {
      auto* microphone = new QToolButton;
      microphone->setDefaultAction(voice);
      microphone->setFixedSize(28, 28);
      microphone->setAccessibleName(voice->text());
      microphone->setToolTip(voice->text());
      const auto refreshVoiceIcon = [microphone, action = voice] {
        microphone->setIcon(bundledControlIcon(action->isChecked() ? "mic.fill" : "mic.slash"));
      };
      refreshVoiceIcon();
      connect(voice, &QAction::changed, microphone, refreshVoiceIcon);
      bar->addWidget(microphone);
    }
    controlCenter = new QToolButton;
    controlCenter->setText(controls->title());
    controlCenter->setAccessibleName(controls->title());
    controlCenter->setObjectName("controlCenter");
    controlCenter->setIcon(bundledControlIcon("command"));
    controlCenter->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    controlCenter->setToolTip("打开控制中心，调整画面、声音和会话工具");
    controlCenter->setMenu(controls);
    controlCenter->setPopupMode(QToolButton::InstantPopup);
    controlCenter->setIconSize(QSize(20, 20));
    bar->addWidget(controlCenter, 0, Qt::AlignVCenter);
#ifdef Q_OS_WIN
    header->setFixedHeight(40);
    bar->setContentsMargins(10, 0, 0, 0);
    auto* logo = new QLabel;
    logo->setObjectName("sessionLogo");
    logo->setPixmap(bundledControlIcon("display", true, palette().color(QPalette::Link)).pixmap(QSize(18,18), devicePixelRatioF()));
    logo->setProperty("caption", true);
    bar->insertWidget(0, logo);
    deviceName->setProperty("caption", true);
    elapsed->setProperty("caption", true);
    for (auto *button : header->findChildren<QToolButton*>(Qt::FindDirectChildrenOnly))
      button->setIconSize(QSize(24, 24));
    controlCenter->setIcon(bundledControlIcon("control-center"));
    connection->setIcon(bundledControlIcon("cellularbars"));
    auto* captionButtons = new QHBoxLayout;
    captionButtons->setSpacing(0);
    bar->addLayout(captionButtons);
    const auto captionButton = [captionButtons](const QString& glyph, const QString& name) {
      auto* button = new QToolButton;
      button->setIcon(bundledControlIcon(qPrintable(glyph)));
      button->setAccessibleName(name);
      button->setToolTip(name);
      button->setFixedSize(46, 40);
      button->setStyleSheet("padding:0;");
      button->setIconSize(QSize(46, 40));
      captionButtons->addWidget(button);
      return button;
    };
    connect(captionButton("min", "最小化"), &QToolButton::clicked, this, &QWidget::showMinimized);
    auto* maximize = captionButton("max", "最大化或还原");
    maximize->setObjectName("captionMaximize");
    connect(maximize, &QToolButton::clicked, this, [this] {
      isMaximized() || isFullScreen() ? showNormal() : showMaximized();
    });
    auto* closeButton = captionButton("close", "关闭");
    closeButton->setObjectName("captionClose");
    connect(closeButton, &QToolButton::clicked, this, &QWidget::close);
#endif
    return header;
  }
#endif

  QJsonArray displayItems;
  QJsonObject preferredDisplay;
  int requestedDisplay = -1; // Only meaningful while displayRestoreTimer is active.
  QTimer displayRestoreTimer;
  QImage fallbackFrame;

  void applyDisplayGeometry()
  {
    if (currentDisplay < 0 || currentDisplay >= displayItems.size()) return;
    const auto geometry = displayItems.at(currentDisplay).toObject();
    if (geometry.contains("scale") && number(geometry, "width") > 0 && number(geometry, "height") > 0) {
      screen->setRemoteGeometry(geometry);
      applyRemoteCursor();
      refreshResolution();
    }
  }

  void cancelDisplayRestore()
  {
    displayRestoreTimer.stop();
    recycleFrame(std::exchange(fallbackFrame, QImage{}));
  }

  void useCurrentDisplay()
  {
    // A static desktop may not send another frame if the host ignores a
    // switch request or the preferred output disappears during reconnect.
    displayRestoreTimer.stop();
    if (!fallbackFrame.isNull()) showFrame(std::exchange(fallbackFrame, QImage{}));
  }

  void restoreDisplay()
  {
    cancelDisplayRestore();
    const int match = restoredDisplayIndex(preferredDisplay, displayItems);
    if (match < 0 || match == currentDisplay) return;
    selectDisplay(match);
  }

  int selectedDisplay() const
  {
    return displayRestoreTimer.isActive() ? requestedDisplay : currentDisplay;
  }

  void suspendDisplayInput()
  {
    if (receivedFrame) {
      screen->releaseInput();
      setFrameReady(false);
    }
    if (ready && !grantPending) showConnectionProgress("正在切换显示屏，等待新画面…");
  }

  void selectDisplay(int index)
  {
    if (index < 0 || index >= displayItems.size()) return;
    preferredDisplay = displayItems.at(index).toObject();
    // Another request can arrive after an acknowledgement but before its
    // first frame. Only a live frame from the current session is a safe
    // fallback if the host ignores the request on a static desktop.
    if (ready && index != currentDisplay && !displayRestoreTimer.isActive()) {
      if (receivedFrame) fallbackFrame = screen->frame;
      suspendDisplayInput();
      displayRestoreTimer.start(5000);
    }
    if (displayRestoreTimer.isActive()) {
      requestedDisplay = index;
      // These settings still describe the acknowledged monitor.
      refreshResolution();
      refreshScale();
    }
    send({ { "action", "display" }, { "index", index } });
  }

  void removeDisplay(int key) {
    if (key > 0 && key < INT_MAX - 3)
      send({ { "action", "virtualDisplay" }, { "index", -3 - key }, { "enabled", false } });
  }

#ifndef Q_OS_MACOS
  void updateDisplayTabLabels()
  {
    // Keep the monitor number visible even when the full name is elided.
    const bool compact = displayTabs->count() > 1 && width() < 840;
    for (int i = 0; i < displayTabs->count(); ++i) {
      const auto label = compact ? QString::number(i + 1) : displayTabs->tabToolTip(i);
      displayTabs->setTabText(i, label);
    }
    displayTabs->setMaximumWidth(qMin(420, displayTabs->sizeHint().width()));
  }
#endif

  void refreshDisplay()
  {
    const auto choices = displayChoices->actions();
    int index = 0;
    int virtualNumber = 0;
    const auto isVirtualDisplay = [this, &choices](const QAction* choice) {
      return ownedDisplays.contains(choice->data().toString())
          || choice->property("virtualDriver").toBool() || (virtualOnly && choices.size() == 1);
    };
    for (auto* choice : choices) {
      const bool isVirtual = isVirtualDisplay(choice);
      const auto caption = isVirtual ? QString("虚拟屏 %1").arg(++virtualNumber)
                                     : QString("显示屏 %1").arg(index + 1);
      choice->setProperty("displayCaption", caption);
      const auto name = choice->property("displayName").toString();
      choice->setText(name.isEmpty() || name == caption ? caption : caption + " (" + name + ')');
      choice->setChecked(index++ == selectedDisplay());
    }
    const auto* current = choices.value(selectedDisplay());
    displayMenu->setTitle(current ? current->property("displayCaption").toString() : QStringLiteral("显示屏"));
    const bool available = !choices.isEmpty() || (nativeDisplays && !viewOnly);
    displayMenu->setEnabled(available);
    setFrameRateLabel(targetFps);
    refreshResolution();
    refreshScale();
#ifdef Q_OS_MACOS
    toolbar->setDisplays(choices, ownedDisplays, selectedDisplay(), [this](int key) { removeDisplay(key); }, !viewOnly && !superEnabled && !virtualOnly);
#else
    while (displayTabs->count()) displayTabs->removeTab(0);
    for (auto* choice : choices) {
      const int tab = displayTabs->addTab(choice->text());
      displayTabs->setTabToolTip(tab, choice->text());
      displayTabs->setAccessibleTabName(tab, choice->text());
#ifdef Q_OS_WIN
      displayTabs->setTabIcon(tab, bundledControlIcon(isVirtualDisplay(choice) ? "screen-virtual" : "screen"));
#else
      displayTabs->setTabIcon(tab, bundledControlIcon("display"));
#endif
      const int key = ownedDisplays.value(choice->data().toString()).toInt();
      if (key > 0 && !viewOnly && !superEnabled && !virtualOnly) {
        auto* close = new QToolButton;
#ifdef Q_OS_WIN
        close->setObjectName("closeVirtualDisplay");
        close->setFixedSize(24, 24);
        close->setIconSize(QSize(24, 24));
        close->setIcon(bundledControlIcon("item_close"));
#else
        close->setText("×");
#endif
        close->setToolTip("关闭虚拟显示器");
        connect(close, &QToolButton::clicked, this, [this, key] { removeDisplay(key); });
        displayTabs->setTabButton(tab, QTabBar::RightSide, close);
      }
    }
    displayTabs->setCurrentIndex(selectedDisplay());
    updateDisplayTabLabels();
#endif
  }

  void refreshResolution()
  {
    if (!resolution)
      return;
    resolution->setEnabled(!displayRestoreTimer.isActive() && !resolution->isEmpty() && currentDisplay >= 0);
    for (auto* choice : resolution->actions())
      choice->setChecked(choice->data().toSize() == screen->remote.size());
  }

  void refreshScale()
  {
    if (scaleSeparator)
      scaleSeparator->setVisible(isWindows);
    const int percent = displayDpi.value(currentDisplay);
    for (auto* choice : scaleChoices) {
      choice->setVisible(isWindows);
      choice->setEnabled(!displayRestoreTimer.isActive() && percent > 0);
      if (choice->isCheckable())
        choice->setChecked(choice->data().toInt() == percent);
    }
  }

  void setEncoding(const QString& preset)
  {
    for (auto* action : encodingMenu->actions()) {
      if (action->data().toString() == "custom")
        action->setVisible(preset == "custom");
      action->setChecked(action->data().toString() == preset);
    }
  }

  void trackMode(bool moonlight, const QString& field = {}, bool value = false)
  {
    targetMoonlight = moonlight;
    modeField = field;
    modeValue = value;
    modeTimedOut = false;
    modeRequest.start();
  }

  void selectKernel(bool moonlight)
  {
    pendingColor = -1;
    trackMode(moonlight);
    send({ { "action", "kernel" }, { "moonlight", moonlight } });
    refreshVideoMode();
  }

  void refreshVideoMode()
  {
    const auto& quality = measurements.values();
    const VideoKernel kernel{text(quality, "kernel")};
    const bool usingMoonlight = kernel.streaming();
    const QString requirement = kernel.streamRequirement();
    softwareDecode->setEnabled(requirement.isEmpty());
    softwareDecode->setText(requirement.isEmpty() ? QStringLiteral("Moonlight 软件解码")
        : QStringLiteral("Moonlight 软件解码（%1）").arg(requirement));
    const bool usingTrueColor = flag(quality, "trueColor");
    trueColor->setChecked(usingTrueColor);
    regularColor->setChecked(quality["trueColor"].isBool() && !usingTrueColor);
    regularColor->setText(pendingColor == 0 ? "常规色彩（已请求）" : "常规色彩");
    trueColor->setText(trueColorRequested && !usingTrueColor ? "真彩（已请求）" : "真彩");
    if (hdr) {
      const bool usingHdr = flag(quality, "hdr");
      hdr->setChecked(usingHdr);
      hdr->setEnabled(requirement.isEmpty());
      hdr->setText(!requirement.isEmpty() ? QStringLiteral("HDR（%1）").arg(requirement)
          : hdrRequested && !usingHdr ? QStringLiteral("HDR（已请求）") : QStringLiteral("HDR"));
      const bool pauseTrueColor = hdrRequested && (usingMoonlight || kernel.starting());
      trueColor->setEnabled(!pauseTrueColor);
      if (pauseTrueColor)
        trueColor->setText(trueColorRequested ? "真彩（关闭 HDR 后恢复）" : "真彩（需关闭 HDR）");
    }
    moonlightKernel->setEnabled(kernel.canStart());
    moonlightKernel->setChecked(usingMoonlight);
    const bool known = quality.contains("kernel");
    rustdeskKernel->setChecked(known && !usingMoonlight);
    QString moon = kernel.selectionStatus();
    QString rust = known && !usingMoonlight ? "使用中" : "";
    if ((modeRequest.isValid() || modeTimedOut) && (kernel.canStart() || kernel.starting() || usingMoonlight)) {
      auto& label = targetMoonlight ? moon : rust;
      label = modeTimedOut ? "请求未生效" : modeField == "hdr" ? "正在切换 HDR"
        : modeField == "trueColor" ? "正在切换色彩" : "切换中";
    }
    moonlightKernel->setText(QStringLiteral("Moonlight（%1）").arg(moon));
    rustdeskKernel->setText(rust.isEmpty() ? "RustDesk" : QString("RustDesk（%1）").arg(rust));
  }

  void setVirtualOnly(bool enabled)
  {
    virtualOnly = enabled;
    virtualOnlyAction->setEnabled(virtualOnlySupported);
    virtualOnlyAction->setText(enabled ? "恢复原有显示器" : "切换至超级屏");
  }

  void updateVirtualDisplay()
  {
    if (virtualDisplay)
      virtualDisplay->setEnabled(!virtualOnly && !virtualDisplay->property("busy").toBool() && (nativeDisplays || (!displayProtocolKnown && isWindows && nextVirtual >= 0)));
  }

  void toggle(const QString& option) { send({ { "action", "toggle" }, { "option", option } }); }

  void setVolume(int percent)
  {
    volume = percent;
    send({ { "action", "volume" }, { "percent", percent } });
  }

  void setBitrateLabel(int kbps, bool custom)
  {
    targetKbps = kbps;
    if (custom && kbps > 0)
      lastCustomBitrate = kbps / 1000;
    for (auto* preset : bitratePresets)
      preset->setChecked(!custom && preset->data().toInt() == kbps);
    customBitrate->setChecked(custom);
    enableCustomBitrate->setChecked(custom);
#ifdef Q_OS_MACOS
    const QSignalBlocker guard(bitrateSlider);
    bitrateSlider->setValue(lastCustomBitrate);
#endif
  }

  void setFrameRateLabel(int fps)
  {
    targetFps = fps;
    const int limit = displayLimits.value(currentDisplay);
    if (limit && fps > limit) fps = limit;
    for (auto* rate : frameRates) {
      const int preset = rate->data().toInt();
      rate->setEnabled(!limit || preset <= limit);
      rate->setChecked(preset == fps || (!preset && fps == limit && targetFps > limit &&
        std::none_of(frameRates.cbegin(), frameRates.cend(), [limit](auto* item) { return item->data().toInt() == limit; })));
      if (!preset)
        rate->setText(limit ? QString("跟随目标显示器（%1 Hz）").arg(limit) : QStringLiteral("跟随目标显示器"));
    }
  }

  void setBitrate(int kbps, bool custom = false)
  {
    send({ { "action", "bitrate" }, { "mbps", kbps / 1000 }, { "kbps", kbps }, { "custom", custom } });
    setBitrateLabel(kbps, custom);
    setEncoding(kbps == 0 ? QStringLiteral("low") : QStringLiteral("custom"));
  }

  void refreshStats()
  {
    const auto seconds = clock.isValid() ? clock.elapsed() / 1000 : 0;
    const auto time = QString("%1:%2:%3")
                        .arg(seconds / 3600, 2, 10, QChar('0'))
                        .arg((seconds / 60) % 60, 2, 10, QChar('0'))
                        .arg(seconds % 60, 2, 10, QChar('0'));
#ifdef Q_OS_MACOS
    toolbar->setElapsed(time);
#else
    elapsed->setText(time);
#endif
    const auto valueOrDash = [](const QString& value) {
      return value.isEmpty() ? QStringLiteral("—") : value;
    };
    const auto timed = [](const QJsonValue& value) {
      return value.isDouble() ? QString("%1 ms").arg(value.toDouble()) : QStringLiteral("—");
    };
    measurements.expire(sampleClock.elapsed());
    const auto& quality = measurements.values();
    const bool moonlight = VideoKernel{text(quality, "kernel")}.streaming();
    const auto kernel = !ready ? (sessionEnded ? QStringLiteral("连接已结束")
      : established ? QStringLiteral("正在重连") : QStringLiteral("正在连接"))
      : !receivedFrame ? QStringLiteral("等待画面")
      : moonlight ? QStringLiteral("Moonlight") : QStringLiteral("RustDesk");
    const auto stream = moonlight ? text(quality, "stream").split(' ', Qt::SkipEmptyParts) : QStringList{};
    const auto sample = [&stream](qsizetype field, const char* unit) {
      bool valid = false;
      const auto number = stream.value(field).toDouble(&valid);
      return valid && number >= 0 ? stream.at(field) + QLatin1String(unit) : QStringLiteral("—");
    };
    const auto delay = timed(quality.value("delay"));
    const auto streamDelay = stream.value(2).toInt() > 0 ? sample(2, " ms") : QStringLiteral("—");
    const auto observedDelay = delay == "—" ? streamDelay : delay;
    const auto headline = observedDelay == "—" ? QStringLiteral("网络延迟：—")
      : QString("网络延迟：%1").arg(observedDelay);
    const auto fps = moonlight ? sample(0, " fps")
      : quality.value("fps").isDouble() ? QString("%1 fps").arg(number(quality, "fps")) : QStringLiteral("—");
    QString speed = moonlight ? sample(1, " Mbps") : text(quality, "speed");
    if (!moonlight && speed.endsWith("kB/s")) {
      bool valid = false;
      const auto kibibytes = speed.chopped(4).toDouble(&valid);
      if (valid)
        speed = QString("%1 Mbps").arg(kibibytes * 8192.0 / 1000000.0, 0, 'f', 2);
    }
    const auto codec = moonlight
      ? stream.value(7) == "265" ? QStringLiteral("H.265")
        : stream.value(7) == "264" ? QStringLiteral("H.264") : QString()
      : text(quality, "codec");
    const auto channel = !ready ? QString() : transport.isEmpty() ? path : QString("%1 · %2").arg(transport, path);
    const auto size = receivedFrame ? screen->frame.size() : QSize{};
    const auto resolutionText = size.isEmpty() ? QStringLiteral("—")
      : QString("%1 × %2").arg(size.width()).arg(size.height());
    const auto bitrate = targetKbps == 500 ? QStringLiteral("500 kbps")
      : targetKbps > 0 ? QString("%1 Mbps").arg(targetKbps / 1000) : QStringLiteral("自动");
    auto color = quality.contains("trueColor")
      ? flag(quality, "trueColor") ? QStringLiteral("4:4:4") : QStringLiteral("4:2:0")
      : QStringLiteral("—");
    if (flag(quality, "hdr"))
      color += " · HDR";
    if (receivedFrame && !paintInterval.isValid()) {
      lastPaintCount = screen->paintedFrames;
      paintInterval.start();
    } else if (receivedFrame && paintInterval.elapsed() >= 900) {
      const auto elapsedMs = paintInterval.restart();
      if (moonlight) recordInputSample(elapsedMs);
      paintFps = QString("%1 fps").arg((screen->paintedFrames - lastPaintCount) * 1000.0 / elapsedMs, 0, 'f', 1);
      if (moonlight) send({{"action", "debugPaint"}, {"tenths", qRound((screen->paintedFrames - lastPaintCount) * 10000.0 / elapsedMs)}});
      lastPaintCount = screen->paintedFrames;
    }
    const auto speedLabel = moonlight ? QStringLiteral("实收视频码率") : QStringLiteral("接收速率");
    const NetworkRows rows{
      { "当前引擎", kernel },
      { "输出帧率", fps },
      { "本机绘制帧率", valueOrDash(paintFps) },
      { speedLabel, valueOrDash(speed) },
      { "视频丢帧率", sample(3, "%") },
      { "组帧 / 解码", QString("%1 / %2").arg(sample(5, " ms"), sample(4, " ms")) },
      { "被控端处理", sample(6, " ms") },
      {},
      { "传输通道", valueOrDash(channel) },
      { "串流 RTT", streamDelay },
      { "被控端系统", valueOrDash(remotePlatform) },
      { "被控端引擎版本", valueOrDash(remoteVersion) },
      { "本机系统", QSysInfo::prettyProductName() },
      { "本机引擎版本", valueOrDash(localVersion) },
      {},
      { "实际分辨率", resolutionText },
      { "视频编码", valueOrDash(codec) },
      { "色彩模式", color },
      { "编解码器", QString("%1 / %2").arg(
          moonlight && quality["hardwareEncode"].isBool() ? (flag(quality, "hardwareEncode") ? QStringLiteral("硬编") : QStringLiteral("软编")) : QStringLiteral("未知"),
          moonlight && quality["hardwareDecode"].isBool() ? (flag(quality, "hardwareDecode") ? QStringLiteral("硬解") : QStringLiteral("软解")) : QStringLiteral("未知")) },
      { "目标帧率 / 码率", QString("%1 / %2").arg(targetFps ? QString("%1 fps").arg(displayLimits.value(currentDisplay) ? qMin(targetFps, displayLimits.value(currentDisplay)) : targetFps) : QStringLiteral("跟随目标显示器"), bitrate) },
    };
#ifdef Q_OS_MACOS
    toolbar->setNetworkDetails(headline, rows);
#else
    QString html = QString("<b>%1</b><hr><table cellpadding='2'>").arg(headline.toHtmlEscaped());
    for (const auto& [caption, value] : rows) {
      if (caption.isEmpty())
        html += "<tr><td colspan='2'><hr></td></tr>";
      else
        html += QString("<tr><td>%1</td><td>%2</td></tr>").arg(caption.toHtmlEscaped(), value.toHtmlEscaped());
    }
    networkDetails->setText(html + "</table>");
#endif
    QString overlay;
    if (showStats) {
      overlay = time + "  " + kernel;
      if (receivedFrame) {
        overlay += QString("\n%1\n输出 %2\n绘制 %3\n%4\n延迟 %5\n%6\n目标码率 %7")
          .arg(valueOrDash(channel).replace(" · ", " "), fps, valueOrDash(paintFps),
               speedLabel + " " + valueOrDash(speed), observedDelay, resolutionText, bitrate);
      }
    }
    screen->setStats(overlay);
  }
};

} // namespace

SessionWindow* createRemoteWindow(const QString& device, bool viewOnly)
{
  return new RemoteWindow(device, viewOnly);
}

} // namespace meetdesk::session
