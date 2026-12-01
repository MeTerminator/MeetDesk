#include "SessionDiagnostics.h"
#include "KeyboardPreferences.h"
#include "SessionWindow.h"
#include "ElidedLabel.h"
#include "ControlMenuIcons.h"

#ifdef Q_OS_MACOS
#include "MacSessionToolbar.h"
#endif

#include <QActionGroup>
#include <QBuffer>
#include <QImageReader>
#include <QIntValidator>
#include <QDialogButtonBox>
#include <QDesktopServices>
#include <QUrl>
#include "TerminalScreen.h"
#include <QApplication>
#include <QCloseEvent>
#include <QComboBox>
#include <QCursor>
#include <QSettings>
#include <QTabBar>
#include <QDateTime>
#include <QDir>
#include <QElapsedTimer>
#include <QFileInfo>
#include <QFileIconProvider>
#include <QFormLayout>
#include <QFontDatabase>
#include <QHeaderView>
#include <QInputDialog>
#include <QInputMethodEvent>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QKeyEvent>
#include <QLabel>
#include <QLineEdit>
#include <QLocale>
#include <QMainWindow>
#include <QMenu>
#include <QMessageBox>
#include <QPainter>
#include <QPushButton>
#include <QSignalBlocker>
#include <QSlider>
#include <QSvgRenderer>
#include <QPixmapCache>
#include <QSpinBox>
#include <QSplitter>
#include <QStyle>
#include <QStyledItemDelegate>
#include <QStyleOptionProgressBar>
#include <QSysInfo>
#include <QTimer>
#include <QToolButton>
#include <QTreeWidget>
#include <QVBoxLayout>
#include <QWidgetAction>
#include <QtEndian>
#include <algorithm>
#include <atomic>
#include <utility>
#include <vector>
#include <array>
#include <condition_variable>
#include <cstdio>
#include <functional>
#include <memory>
#include <deque>
#include <mutex>
#include <thread>

#ifdef Q_OS_WIN
#include <qt_windows.h>
#include <dwmapi.h>
#include <shlobj.h>
#include <fcntl.h>
#include <io.h>
#else
#include <csignal>
#endif

namespace {

constexpr quint32 maximumPacket = 128 * 1024 * 1024;

#ifdef Q_OS_WIN
QIcon lightSurfaceGlyph(const char* symbol)
{
  return bundledControlIcon(symbol, true, QColor("#273039"));
}

const UINT activateSessionMessage = RegisterWindowMessageW(L"MeetDesk.ActivateControlWindow");

std::wstring controlWindowProperty(const QString& id)
{
  return (QStringLiteral("MeetDesk.ControlWindow.") + id).toStdWString();
}

struct ControlWindowLookup {
  std::wstring property;
  HWND window = nullptr;
};

BOOL CALLBACK findControlWindow(HWND window, LPARAM data)
{
  auto& lookup = *reinterpret_cast<ControlWindowLookup*>(data);
  if (!IsWindowVisible(window) || !GetPropW(window, lookup.property.c_str()))
    return TRUE;
  lookup.window = window;
  return FALSE;
}
#endif

QString
text(const QJsonObject& event, const char* key)
{
  return event.value(QLatin1String(key)).toString();
}
int
number(const QJsonObject& event, const char* key)
{
  return event.value(QLatin1String(key)).toInt();
}
bool
flag(const QJsonObject& event, const char* key)
{
  return event.value(QLatin1String(key)).toBool();
}

QLabel*
label(const QString& content = {})
{
  auto* result = new QLabel(content);
  result->setTextFormat(Qt::PlainText);
  return result;
}

QLabel*
title(const QString& content)
{
  auto* result = label(content);
  result->setProperty("type", "title");
  return result;
}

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

const auto inboxReadyEvent = static_cast<QEvent::Type>(QEvent::registerEventType());

struct Inbox
{
  std::mutex mutex;
  std::deque<QJsonObject> events;
  QImage latest;
  QImage spare;
  bool closed = false;
  QObject* receiver = nullptr;
  bool scheduled = false;

  // Called with mutex held. Keep at most one GUI wakeup pending.
  void notify()
  {
    if (receiver && !scheduled) {
      scheduled = true;
      QCoreApplication::postEvent(receiver, new QEvent(inboxReadyEvent));
    }
  }
};

struct Outbox
{
  struct Command
  {
    QByteArray line;
    bool mouseMove;
  };

  std::mutex mutex;
  std::condition_variable wake;
  std::deque<Command> commands;
  unsigned receivedMoves = 0;  // GUI thread only
  std::atomic<unsigned> writtenMoves{0};
  bool stopped = false;
};

void
writeCommands(const std::shared_ptr<Outbox>& outbox)
{
  while (true) {
    QByteArray line;
    bool moving;
    {
      std::unique_lock lock(outbox->mutex);
      outbox->wake.wait(lock, [&] { return outbox->stopped || !outbox->commands.empty(); });
      if (outbox->commands.empty())
        return;
      moving = outbox->commands.front().mouseMove;
      line = std::move(outbox->commands.front().line);
      outbox->commands.pop_front();
    }
    if (std::fwrite(line.constData(), 1, line.size(), stdout) != static_cast<size_t>(line.size()) ||
        std::fflush(stdout) != 0)
      return;
    if (moving) outbox->writtenMoves.fetch_add(1, std::memory_order_relaxed);
  }
}

void
readPackets(const std::shared_ptr<Inbox>& inbox)
{
  uchar header[4];
  while (std::fread(header, 1, sizeof(header), stdin) == sizeof(header)) {
    const quint32 size = qFromLittleEndian<quint32>(header);
    if (size < 2 || size > maximumPacket)
      break;
    const int type = std::fgetc(stdin);
    if (type == 'J') {
      QByteArray message(size - 1, Qt::Uninitialized);
      if (std::fread(message.data(), 1, message.size(), stdin) != static_cast<size_t>(message.size()))
        break;
      const auto event = QJsonDocument::fromJson(message).object();
      std::lock_guard lock(inbox->mutex);
      inbox->events.push_back(event);
      inbox->notify();
    } else if (type == 'V' && size > 9) {
      uchar dimensions[8];
      if (std::fread(dimensions, 1, sizeof(dimensions), stdin) != sizeof(dimensions))
        break;
      const auto w = qFromLittleEndian<quint32>(dimensions);
      const auto h = qFromLittleEndian<quint32>(dimensions + 4);
      if (!w || !h || w > 16384 || h > 16384 || quint64(w) * h * 4 != size - 9)
        break;
      QImage frame;
      {
        std::lock_guard lock(inbox->mutex);
        frame.swap(inbox->spare);
      }
      if (frame.size() != QSize(int(w), int(h)) || !frame.isDetached())
        frame = QImage(w, h, QImage::Format_RGB32);
      if (frame.isNull() || std::fread(frame.bits(), 1, size - 9, stdin) != size - 9)
        break;
      std::lock_guard lock(inbox->mutex);
      inbox->latest.swap(frame);
      if (!frame.isNull()) inbox->spare = std::move(frame);
      inbox->notify();
    } else {
      break;
    }
  }
  std::lock_guard lock(inbox->mutex);
  inbox->closed = true;
  inbox->notify();
}

class SessionWindow : public QMainWindow
{
public:
  explicit SessionWindow(const QString& name)
    : device(name)
  {
    setAttribute(Qt::WA_DeleteOnClose);
    status = label("正在连接…");
    status->setProperty("type", "status");
    status->setWordWrap(true);
    status->setContentsMargins(12, 5, 12, 5);
    inbox->receiver = this;
    std::thread(readPackets, inbox).detach();
    std::thread(writeCommands, outbox).detach();
  }

  void customEvent(QEvent* event) override
  {
    if (event->type() != inboxReadyEvent) {
      QMainWindow::customEvent(event);
      return;
    }
    std::deque<QJsonObject> events;
    QImage frame;
    bool closed;
    {
      std::lock_guard lock(inbox->mutex);
      inbox->scheduled = false;
      events.swap(inbox->events);
      frame.swap(inbox->latest);
      closed = inbox->closed;
    }
    for (const auto& event : events)
      receive(event);
    if (!frame.isNull())
      showFrame(std::move(frame));
    if (closed)
      close();
  }

  ~SessionWindow() override
  {
    {
      std::lock_guard lock(inbox->mutex);
      inbox->receiver = nullptr;
    }
    std::lock_guard lock(outbox->mutex);
    outbox->stopped = true;
    outbox->wake.notify_one();
  }

protected:
  const QString device;
  QLabel* status;
  bool ready = false;

  void activateSession()
  {
    setWindowState(windowState() & ~Qt::WindowMinimized);
    auto* window = QApplication::activeModalWidget();
    if (!window)
      window = this;
#ifdef Q_OS_MACOS
    activateMeetDeskMacApp();
#endif
    window->raise();
    window->activateWindow();
  }

#ifdef Q_OS_WIN
  bool nativeEvent(const QByteArray& type, void* message, qintptr* result) override
  {
    if (type == "windows_generic_MSG" && activateSessionMessage
        && static_cast<const MSG*>(message)->message == activateSessionMessage) {
      activateSession();
      *result = 0;
      return true;
    }
    return QMainWindow::nativeEvent(type, message, result);
  }
#endif

  void send(const QJsonObject& command)
  {
    const bool moving = text(command, "action") == "mouse" && number(command, "mask") == 0;
    if (moving) ++outbox->receivedMoves;
    auto payload = QJsonDocument(command).toJson(QJsonDocument::Compact) + '\n';
    {
      std::lock_guard lock(outbox->mutex);
      if (moving && !outbox->commands.empty() && outbox->commands.back().mouseMove)
        outbox->commands.back().line = std::move(payload);
      else
        outbox->commands.push_back({ std::move(payload), moving });
    }
    outbox->wake.notify_one();
  }

  void recordInputSample(qint64 elapsedMs)
  {
    const auto received = std::exchange(outbox->receivedMoves, 0u);
    const auto written = outbox->writtenMoves.exchange(0, std::memory_order_relaxed);
    if (!received && !written) return;
    const auto directory = SessionDiagnostics::directory();
    if (!directory.exists("enabled")) return;
    QFile file(directory.filePath(QString("input-%1.jsonl").arg(QCoreApplication::applicationPid())));
    if (!file.open(QIODevice::WriteOnly | QIODevice::Append)) return;
    const QJsonObject sample{
      {"utc_ms", QDateTime::currentMSecsSinceEpoch()}, {"elapsed_ms", elapsedMs},
      {"mouse_moves_received", qint64(received)}, {"mouse_moves_written", qint64(written)}
    };
    file.write(QJsonDocument(sample).toJson(QJsonDocument::Compact) + '\n');
  }

  void closeEvent(QCloseEvent* event) override
  {
    send({ { "action", "close" } });
    event->accept();
  }

  void recycleFrame(QImage image)
  {
    if (image.isNull()) return;
    std::lock_guard lock(inbox->mutex);
    if (inbox->spare.isNull()) inbox->spare = std::move(image);
  }

  virtual void showFrame(QImage) {}

  virtual void receive(const QJsonObject& event)
  {
    const auto type = text(event, "event");
    if (type == "activate") {
      activateSession();
    } else if (type == "peer" || type == "mappings") {
      ready = true;
      status->setText("已连接");
    } else if (type == "message") {
      const auto kind = text(event, "kind");
      const auto detail = text(event, "text");
      status->setText(detail);
      if (kind == "error" || kind == "meetdesk-virtual-display-error" || kind == "meetdesk-mute-error" || flag(event, "retry")) {
        auto* box = new QMessageBox(QMessageBox::Warning, "会话提示", detail, QMessageBox::Close, this);
        box->setTextFormat(Qt::PlainText);
        box->setAttribute(Qt::WA_DeleteOnClose);
        if (flag(event, "retry")) {
          auto* retry = box->addButton("重试", QMessageBox::AcceptRole);
          connect(retry, &QPushButton::clicked, this, [this] { send({ { "action", "retry" } }); });
        }
        box->open();
      }
    } else if (type == "windowsSessions") {
      const auto items = event["items"].toArray();
      QStringList names, ids;
      for (const auto item : items) {
        names.append(text(item.toObject(), "name"));
        ids.append(text(item.toObject(), "id"));
      }
      if (names.isEmpty())
        return;
      auto* dialog = new QInputDialog(this);
      dialog->setAttribute(Qt::WA_DeleteOnClose);
      dialog->setWindowTitle("Windows 会话");
      dialog->setLabelText("选择远程用户会话");
      dialog->setComboBoxItems(names);
      dialog->setTextValue(names.first());
      connect(dialog, &QDialog::accepted, this, [this, dialog, names, ids] {
        const int index = names.indexOf(dialog->textValue());
        if (index >= 0)
          send({ { "action", "windowsSession" }, { "id", ids.at(index) } });
      });
      dialog->open();
    }
  }

private:
  std::shared_ptr<Inbox> inbox = std::make_shared<Inbox>();
  std::shared_ptr<Outbox> outbox = std::make_shared<Outbox>();
};

QString
keyName(int key)
{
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
    setAttribute(Qt::WA_InputMethodEnabled, !view);
    setAttribute(Qt::WA_OpaquePaintEvent);
    setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Expanding);
  }

  QImage frame;
  quint64 paintedFrames = 0;
  qint64 lastPaintedImage = 0;
  QRect remote;
  double remoteScale = 1.0;
  bool macPeer = false;

  void setPeerPlatform(const QString& platform)
  {
    windowsPeer = platform.compare("Windows", Qt::CaseInsensitive) == 0;
    macPeer = platform == "Mac OS" || platform.compare("macOS", Qt::CaseInsensitive) == 0;
#ifdef Q_OS_WIN
    setAttribute(Qt::WA_InputMethodEnabled, !viewOnly && !macPeer);
#endif
  }

  void setRemoteGeometry(const QJsonObject& geometry)
  {
    remote = QRect(number(geometry, "x"), number(geometry, "y"),
                   number(geometry, "width"), number(geometry, "height"));
    const auto scale = geometry["scale"].toDouble(1.0);
    remoteScale = scale > 0.0 ? scale : 1.0;
  }
  enum class Sizing { Fit, Actual, Stretch };
  Sizing sizing = Sizing::Fit;
  QString stats;

protected:
  void paintEvent(QPaintEvent*) override
  {
    QPainter painter(this);
    const QRect destination = frame.isNull() ? QRect{} : area();
    if (!destination.contains(rect())) painter.fillRect(rect(), QColor("#0b1420"));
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
        ++paintedFrames;
      }
      const QSize pixels = (QSizeF(destination.size()) * devicePixelRatioF()).toSize();
      if (!pixels.isEmpty() && (pixels.width() < frame.width() || pixels.height() < frame.height())) {
        // Area resampling includes all contributing texels during minification.
        painter.drawImage(destination, frame.scaled(pixels, Qt::IgnoreAspectRatio, Qt::SmoothTransformation));
      } else {
        painter.setRenderHint(QPainter::SmoothPixmapTransform, pixels != frame.size());
        painter.drawImage(destination, frame);
      }
    }
    if (!stats.isEmpty()) {
      painter.setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
      const auto bounds = painter.fontMetrics().boundingRect(rect(), Qt::AlignLeft, stats);
      const QRect box(width() - bounds.width() - 32,
                      height() - bounds.height() - 30,
                      bounds.width() + 20,
                      bounds.height() + 16);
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
    if (!viewOnly && !event->commitString().isEmpty())
      send({ { "action", "text" }, { "text", event->commitString() } });
  }

  void focusInEvent(QFocusEvent* event) override
  {
    reloadKeyboard();
    QWidget::focusInEvent(event);
  }

  void focusOutEvent(QFocusEvent* event) override
  {
#ifdef Q_OS_WIN
    for (const auto scan : pressedScans)
      sendPhysicalKey(scan, false);
    pressedScans.clear();
#endif
    for (const auto& key : pressed)
      send({ { "action", "key" }, { "key", key }, { "down", false }, { "mods", QJsonObject() } });
    pressed.clear();
    pending.clear();
    localKeys.clear();
    for (int button : buttons)
      sendMouse((button << 3) | 2, last, {});
    buttons.clear();
    QWidget::focusOutEvent(event);
  }

  void mouseMoveEvent(QMouseEvent* event) override { pointer(event, 0); }

  void mousePressEvent(QMouseEvent* event) override
  {
    setFocus(Qt::MouseFocusReason);
    pointer(event, 1);
  }

  void mouseReleaseEvent(QMouseEvent* event) override { pointer(event, 2); }

  void wheelEvent(QWheelEvent* event) override
  {
    if (viewOnly || !QRectF(area()).contains(event->position()))
      return;
    const auto pixel = event->pixelDelta();
    const auto angle = event->angleDelta() / 120;
    sendMouse(pixel.isNull() ? 3 : 4, pixel.isNull() ? angle : pixel, event->modifiers());
  }

private:
  bool viewOnly;
  bool windowsPeer = false;
  KeyboardPreferences keyboard;
  QList<QKeyCombination> localChords;
  struct PendingModifier {
    std::unique_ptr<QKeyEvent> event;
    bool usedLocally = false;
  };
  std::vector<PendingModifier> pending;
  QSet<quint32> localKeys;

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
    return event->nativeScanCode() ? event->nativeScanCode() : (0x80000000u | quint32(event->key()));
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

public:
  QRect area() const
  {
    if (sizing == Sizing::Stretch || frame.isNull())
      return rect();
    const auto size = sizing == Sizing::Actual
      ? (QSizeF(frame.size()) / devicePixelRatioF()).toSize().expandedTo(QSize(1, 1))
      : frame.size().scaled(this->size(), Qt::KeepAspectRatio);
    return QRect(QPoint((width() - size.width()) / 2, (height() - size.height()) / 2), size);
  }

private:
  void key(QKeyEvent* event, bool down)
  {
    if (viewOnly || frame.isNull())
      return;
    const auto id = identity(event);
    if (down && !event->isAutoRepeat()) localKeys.remove(id);
    if (down && isLocalChord(event)) reserveLocal(event);
    if (localKeys.contains(id)) {
      if (!down && !event->isAutoRepeat()) localKeys.remove(id);
      event->ignore();
      return;
    }
    const auto modifier = modifierForKey(event->key());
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
    const auto scan = event->nativeScanCode();
#ifdef Q_OS_WIN
    if (macPeer && scan) {
      if (event->isAutoRepeat() && (!down || event->key() == Qt::Key_CapsLock))
        return;
      if (!down && !pressedScans.contains(scan)) return;
      const auto source = keyName(event->key());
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
    const quint32 physical = scan ? scan : (0x80000000u | quint32(event->key()));
    const auto name = down ? mappedKey(keyName(event->key())) : pressed.value(physical);
    const auto typed = event->text();
    const bool shortcut = event->modifiers() & (Qt::ControlModifier | Qt::AltModifier | Qt::MetaModifier);
    const bool composed = !shortcut && std::any_of(typed.cbegin(), typed.cend(),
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

  void pointer(QMouseEvent* event, int action)
  {
    if (viewOnly || frame.isNull() || remote.isEmpty())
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
    if (!QRectF(canvas).contains(point) && !releasing)
      return;
    const int inputWidth = qMax(1, qRound(remote.width() / (macPeer ? 1.0 : remoteScale)));
    const int inputHeight = qMax(1, qRound(remote.height() / (macPeer ? 1.0 : remoteScale)));
    last = QPoint(
      remote.x() + qBound(0, int((point.x() - canvas.x()) * inputWidth / canvas.width()), inputWidth - 1),
      remote.y() + qBound(0, int((point.y() - canvas.y()) * inputHeight / canvas.height()), inputHeight - 1));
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

class RemoteWindow : public SessionWindow
{
public:
  RemoteWindow(const QString& device, bool viewOnly)
    : SessionWindow(device)
    , viewOnly(viewOnly)
  {
    setWindowTitle((viewOnly ? "观看模式 · " : "远程桌面 · ") + device);
    resize(1080, 700);
    setMinimumSize(550, 320);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);
    auto* controls = new QMenu("控制中心", this);
#ifdef Q_OS_WIN
    controls->setMinimumWidth(254);
    controls->setStyleSheet(R"(
      QMenu {font:14px "Microsoft YaHei UI";color:#191919;background:#fafbfd;border:1px solid #dedfe1;border-radius:7px;padding:2px 0;}
      QMenu::item {height:26px;margin:3px 5px;padding:0 26px 0 9px;border-radius:3px;}
      QMenu::item:selected,QMenu::item:pressed {background:rgba(0,0,0,13);} QMenu::item:disabled {color:#93989d;}
      QMenu::separator {height:1px;background:#dedfe1;margin:2px 10px;}
      QMenu::right-arrow {image:url(:/session/menu-arrow.svg);width:14px;height:14px;}
      QMenu::indicator:checked {image:url(:/session/menu-radio.svg);width:20px;height:20px;}
    )");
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
      selectDisplay((currentDisplay + 1) % displayChoices->actions().size());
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
    screen = new Screen(viewOnly, [this](QJsonObject action) { send(action); });
    sessionToast = new QLabel(screen);
    sessionToast->setAttribute(Qt::WA_TransparentForMouseEvents);
    sessionToast->setStyleSheet("background:#18222e;color:white;padding:7px 16px;border-radius:8px;");
    sessionToast->hide();
    toastTimer = new QTimer(this);
    toastTimer->setSingleShot(true);
    connect(toastTimer, &QTimer::timeout, sessionToast, &QWidget::hide);
    screen->installEventFilter(this);
    layout->addWidget(screen, 1);
    setCentralWidget(content);
#ifdef Q_OS_MACOS
    toolbar = std::make_unique<MacSessionToolbar>(*this, device, securityMenu, *controls, virtualDisplay, voice);
#endif

    auto* timer = new QTimer(this);
    connect(timer, &QTimer::timeout, this, [this] { refreshStats(); });
    timer->start(1000);
    refreshStats();
  }

protected:
  void showFrame(QImage image) override
  {
    if (!clock.isValid())
      clock.start();
    status->hide();
    const bool resized = screen->frame.size() != image.size();
    screen->frame.swap(image);
    recycleFrame(std::move(image));
    if (resized) applyRemoteCursor();
    screen->update();
  }

  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    const auto type = text(event, "event");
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
      displayDpi.clear();
      displayLimits.clear();
      for (const auto value : items) {
        displayDpi.append(number(value.toObject(), "dpiScale"));
        displayLimits.append(number(value.toObject(), "fpsLimit"));
      }
      if (currentDisplay >= 0 && currentDisplay < items.size()) {
        const auto geometry = items.at(currentDisplay).toObject();
        if (geometry.contains("scale") && number(geometry, "width") > 0 && number(geometry, "height") > 0) {
          screen->setRemoteGeometry(geometry);
          applyRemoteCursor();
          refreshResolution();
        }
      }
      for (int i = 0; i < items.size(); ++i) {
        const auto name = text(items.at(i).toObject(), "name").trimmed();
        auto caption = QString("显示屏 %1").arg(i + 1);
        if (!name.isEmpty() && name != caption)
          caption += " (" + name + ')';
        auto* choice = new QAction(caption, displayChoices);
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
      currentDisplay = number(event, "index");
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
      quality = {};
      refreshVideoMode();
      transport = text(event, "transport");
      relay->setEnabled(flag(event, "direct"));
      path = flag(event, "direct") ? "直连" : "中继";
      path += secured ? " · 加密" : "";
#ifdef Q_OS_MACOS
      toolbar->setConnection(path, secured);
#else
      connection->setText(path);
      connection->setToolTip("查看网络状态与传输统计");
#endif
      refreshStats();
    } else if (type == "quality") {
      const auto state = text(event, "kernel");
      if (modeRequest.isValid() || modeTimedOut) {
        const bool onTarget = targetMoonlight ? state == "moonlight" : state != "moonlight" && state != "starting";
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
      if (event["kernel"].isString() && state != "starting") {
        const bool moonlight = state == "moonlight";
        if (activeMoonlight != moonlight) {
          activeMoonlight = moonlight;
          notices.append(moonlight ? "已切换到 Moonlight 引擎" : "已切换到 RustDesk 引擎");
        }
      }
      const auto actual = event["trueColor"];
      if (actual.isBool() && pendingColor == int(actual.toBool()) &&
          (!pendingMoonlight || text(event, "kernel") == "moonlight")) {
        pendingColor = -1;
        notices.append(actual.toBool() ? "已切换到真彩" : "已切换到常规色彩");
      }
      if (!notices.isEmpty()) {
        sessionToast->setText(notices.join(QStringLiteral(" · ")));
        sessionToast->adjustSize();
        sessionToast->move((screen->width() - sessionToast->width()) / 2, 24);
        sessionToast->raise();
        sessionToast->show();
        toastTimer->start(2000);
      }
      for (auto field = event.constBegin(); field != event.constEnd(); ++field) {
        if (!field.value().isNull())
          quality.insert(field.key(), field.value());
      }
      refreshVideoMode();
      refreshStats();
    } else if (type == "peer") {
      remotePlatform = text(event, "platform");
      screen->setPeerPlatform(remotePlatform);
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
        superEnabled = flag(event, "exclusive");
        superScreen->setChecked(superEnabled);
        superScreen->setEnabled(curtainSupported);
        removeVirtual->setEnabled(nativeDisplays && flag(event, "extended"));
      }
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
      const bool custom = event["customBitrate"].toBool(mbps > 0 && mbps != 8 && mbps != 14 && mbps != 30);
      lastCustomBitrate = qBound(1, event["customMbps"].toInt(custom ? mbps : 20), maxBitrate);
      setBitrateLabel(mbps, custom);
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

  bool eventFilter(QObject* object, QEvent* event) override
  {
    if (object == screen && event->type() == QEvent::Resize) applyRemoteCursor();
    return SessionWindow::eventFilter(object, event);
  }

#ifdef Q_OS_WIN
  bool nativeEvent(const QByteArray& type, void* message, qintptr* result) override
  {
    const auto* msg = static_cast<const MSG*>(message);
    if (msg->message == WM_NCCALCSIZE && msg->wParam && !IsZoomed(msg->hwnd)) {
      *result = 0;
      return true;
    }
    if (msg->message == WM_NCHITTEST && !isFullScreen()) {
      POINT client = {short(LOWORD(msg->lParam)), short(HIWORD(msg->lParam))};
      ScreenToClient(msg->hwnd, &client);
      const QPoint point = (QPointF(client.x, client.y) / devicePixelRatioF()).toPoint();
      if (!isMaximized()) {
        const bool l = point.x() < 7, r = point.x() >= width() - 7;
        const bool t = point.y() < 7, b = point.y() >= height() - 7;
        if (l || r || t || b) {
          *result = t ? (l ? HTTOPLEFT : r ? HTTOPRIGHT : HTTOP)
                      : b ? (l ? HTBOTTOMLEFT : r ? HTBOTTOMRIGHT : HTBOTTOM)
                          : l ? HTLEFT : HTRIGHT;
          return true;
        }
      }
      QWidget* target = childAt(point);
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
#ifdef Q_OS_WIN
    if (event->type() == QEvent::Show || event->type() == QEvent::WindowStateChange) {
      QTimer::singleShot(0, this, [this] {
        if (!isVisible() || isFullScreen()) return;
        const auto hwnd = reinterpret_cast<HWND>(winId());
        SetWindowLongPtrW(hwnd, GWL_STYLE, GetWindowLongPtrW(hwnd, GWL_STYLE) | WS_THICKFRAME | WS_MAXIMIZEBOX);
        SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                     SWP_FRAMECHANGED | SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOMOVE | SWP_NOSIZE);
        const DWORD corner = 2; // DWMWCP_ROUND on Windows 11
        DwmSetWindowAttribute(hwnd, 33, &corner, sizeof(corner));
      });
    }
#endif
    if (event->type() == QEvent::ScreenChangeInternal
#if QT_VERSION >= QT_VERSION_CHECK(6, 6, 0)
        || event->type() == QEvent::DevicePixelRatioChange
#endif
    )
      applyRemoteCursor();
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
        button->setIcon(lightSurfaceGlyph(isMaximized() || isFullScreen() ? "restore" : "max"));
#endif
      fullscreen->setText(isFullScreen() ? "退出全屏幕" : "进入全屏幕");
    }
  }

private:
  void applyRemoteCursor()
  {
    if (!screen || viewOnly)
      return;
    if (embeddedCursor) {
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
    const QSize canvas = screen->area().size();
    const qreal sx = qreal(canvas.width()) / source.width();
    const qreal sy = qreal(canvas.height()) / source.height();
    const qreal dpr = screen->devicePixelRatioF();
    const QSize bitmap(qMax(1, qRound(it->pixmap.width() * sx * dpr)),
                       qMax(1, qRound(it->pixmap.height() * sy * dpr)));
    auto pixmap = it->pixmap.scaled(bitmap, Qt::IgnoreAspectRatio, Qt::SmoothTransformation);
    pixmap.setDevicePixelRatio(dpr);
    screen->setCursor(QCursor(pixmap, qRound(it->hotspot.x() * sx), qRound(it->hotspot.y() * sy)));
  }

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
  QJsonObject quality;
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
  int targetBitrate = 0;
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
#ifdef Q_OS_WIN
    // The Windows control menus have a fixed light background.
    auto icon = bundledControlIcon(symbol, !action->property("destructive").toBool(), QColor("#263441"));
#else
    auto icon = bundledControlIcon(symbol, !action->property("destructive").toBool());
#endif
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
    const std::array<std::pair<const char*, int>, 4> presets{
      { { "自动", 0 }, { "原画 30M", 30 }, { "超清 14M", 14 }, { "高清 8M", 8 } }
    };
    for (const auto& [name, mbps] : presets) {
      auto* preset = quality->addAction(QString::fromUtf8(name), this, [this, value = mbps] {
        setBitrate(value);
      });
      preset->setData(mbps);
      preset->setCheckable(true);
      bitratePresets.append(preset);
    }
    auto* custom = section(quality, "自定义", "slider.horizontal.3");
    customBitrate = custom->menuAction();
    customBitrate->setCheckable(true);
    enableCustomBitrate = custom->addAction("启用自定义码率", this, [this](bool enabled) {
      setBitrate(enabled ? lastCustomBitrate : 0, enabled);
    });
    withSymbol(enableCustomBitrate, "speedometer");
    enableCustomBitrate->setCheckable(true);
    custom->addSeparator();
#ifdef Q_OS_MACOS
    bitrateSlider = addSlider(custom, "码率", " Mbps", 1, maxBitrate, lastCustomBitrate, "speedometer");
    bitrateSlider->setProperty("showMaximum", true);
    connect(bitrateSlider, &QSlider::valueChanged, this, [this](int mbps) { setBitrate(mbps, true); });
#else
    custom->addAction("码率…", this, [this] {
      bool accepted = false;
      const int mbps = QInputDialog::getInt(this, "串流码率", "目标码率 (Mbps)",
                                          lastCustomBitrate, 1, maxBitrate, 1, &accepted);
      if (accepted)
        setBitrate(mbps, true);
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
      pendingMoonlight = text(this->quality, "kernel") == "moonlight";
      trackMode(pendingMoonlight || text(this->quality, "kernel") == "starting", "trueColor", enabled);
      pendingColor = this->quality["trueColor"].isBool() && this->quality["trueColor"].toBool() == enabled ? -1 : int(enabled);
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
      auto* kernel = section(more, "远控内核", "cpu", QStyle::SP_ComputerIcon);
      moonlightKernel = kernel->addAction("Moonlight", this, [this] { selectKernel(true); });
      rustdeskKernel = kernel->addAction("RustDesk", this, [this] { selectKernel(false); });
      moonlightKernel->setCheckable(true);
      rustdeskKernel->setCheckable(true);
    }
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
#ifdef Q_OS_WIN
    row->setStyleSheet("QLabel { color: #202830; background: transparent; }"
                       "QSlider::groove:horizontal { height: 4px; background: #b6bec6; }"
                       "QSlider::sub-page:horizontal { background: #2665a6; }"
                       "QSlider::handle:horizontal { width: 14px; margin: -5px 0; "
                       "border-radius: 7px; background: #2665a6; }");
#endif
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
    bar->setContentsMargins(12, 5, 12, 5);
    header->setStyleSheet(R"(
      QToolButton, QPushButton { border:1px solid transparent; padding:2px 6px; }
      QToolButton:hover, QPushButton:hover, QTabBar::tab:hover { background:palette(alternate-base); }
      QToolButton:focus, QPushButton:focus { border-color:palette(highlight); }
      QTabBar::tab { padding:5px 8px; margin:1px; border-radius:5px; color:palette(window-text); }
      QTabBar::tab:selected { background:palette(highlight); color:palette(highlighted-text); }
    )");
    bar->setSpacing(6);
    auto* deviceName = new ElidedLabel(device);
    deviceName->setProperty("type", "title");
    bar->addWidget(deviceName);
    if (securityMenu) {
      auto* security = new QToolButton;
      security->setIcon(securityMenu->menuAction()->icon());
#ifdef Q_OS_WIN
      security->setIcon(bundledControlIcon("lock.shield", true, QColor("#765819")));
#endif
      security->setToolTip(securityMenu->title());
      security->setMenu(securityMenu);
      security->setPopupMode(QToolButton::InstantPopup);
      bar->addWidget(security);
    }
    displayTabs = new QTabBar;
    displayTabs->setExpanding(false);
    displayTabs->setDrawBase(false);
    displayTabs->setElideMode(Qt::ElideRight);
    displayTabs->setAccessibleName("选择远端显示屏");
    connect(displayTabs, &QTabBar::tabBarClicked, this, [this](int i) {
      if (i >= 0 && i != currentDisplay) selectDisplay(i);
    });
    bar->addWidget(displayTabs);
    if (virtualDisplay) {
      auto* add = new QPushButton("＋");
#ifdef Q_OS_WIN
      add->setText({});
      add->setIcon(lightSurfaceGlyph("add"));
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
          add->setIcon(lightSurfaceGlyph("add"));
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
    connection->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    auto* network = new QMenu(connection);
    auto* details = new QWidgetAction(network);
    networkDetails = new QLabel;
#ifdef Q_OS_WIN
    network->setStyleSheet("QMenu {background:white;border:1px solid rgba(0,0,0,24);border-radius:4px;padding:4px;} QLabel {background:transparent;color:#222;font:14px 'Microsoft YaHei UI';}");
#endif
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
    bar->addWidget(elapsed);
    bar->addStretch();
    if (voice) {
      auto* microphone = new QToolButton;
      microphone->setDefaultAction(voice);
      microphone->setAccessibleName(voice->text());
      microphone->setToolTip(voice->text());
      const auto refreshVoiceIcon = [microphone, action = voice] {
#ifdef Q_OS_WIN
        const QColor ink("#36414a");
#else
        const QColor ink = qApp->palette().color(QPalette::WindowText);
#endif
        microphone->setIcon(bundledControlIcon(action->isChecked() ? "mic.fill" : "mic.slash", true, ink));
      };
      refreshVoiceIcon();
      connect(voice, &QAction::changed, microphone, refreshVoiceIcon);
      bar->addWidget(microphone);
    }
    auto* control = new QToolButton;
    control->setText(controls->title());
    control->setIcon(bundledControlIcon("command"));
    control->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    control->setToolTip("打开控制中心，调整画面、声音和会话工具");
    control->setMenu(controls);
    control->setPopupMode(QToolButton::InstantPopup);
    bar->addWidget(control);
#ifdef Q_OS_WIN
    header->setFixedHeight(40);
    bar->setContentsMargins(10, 0, 0, 0);
    bar->setSpacing(3);
    header->setStyleSheet(R"(
      QWidget#sessionBar { background:#d9dfe3; border:0; }
      QWidget#sessionBar > QLabel { background:transparent; color:#273039; font:14px "Microsoft YaHei UI"; }
      QWidget#sessionBar > QToolButton, QWidget#sessionBar > QPushButton {
        background:transparent; color:#273039; border:0; border-radius:5px; padding:4px 6px; min-width:12px;
      }
      QWidget#sessionBar > QToolButton:hover, QWidget#sessionBar > QPushButton:hover { background:#c3cbd1; }
      QWidget#sessionBar > QToolButton::menu-indicator { image:none; }
      QTabBar::tab { height:30px; padding:0 10px; margin:0; color:#303841; background:transparent; }
      QTabBar::tab:selected { background:#fafbfc; border-radius:6px; }
      QWidget#sessionBar > QToolButton#controlCenter {background:#c9cfd3;border-radius:12px;padding:4px 12px;}
      QWidget#sessionBar > QToolButton#captionClose:hover { background:#df4848; color:white; }
    )");
    auto* logo = new QLabel;
    logo->setPixmap(bundledControlIcon("display", true, QColor("#116a97")).pixmap(QSize(18,18), devicePixelRatioF()));
    logo->setProperty("caption", true);
    bar->insertWidget(0, logo);
    deviceName->setProperty("caption", true);
    elapsed->setProperty("caption", true);
    displayTabs->setIconSize(QSize(24, 24));
    bar->setAlignment(displayTabs, Qt::AlignVCenter);
    for (auto *button : header->findChildren<QToolButton*>(Qt::FindDirectChildrenOnly))
      button->setIconSize(QSize(24, 24));
    control->setObjectName("controlCenter");
    control->setIcon(lightSurfaceGlyph("control-center"));
    connection->setToolButtonStyle(Qt::ToolButtonIconOnly);
    connection->setIcon(bundledControlIcon("cellularbars", true, QColor("#087447")));
    const auto captionButton = [bar](const QString& glyph, const QString& name) {
      auto* button = new QToolButton;
      button->setIcon(lightSurfaceGlyph(qPrintable(glyph)));
      button->setAccessibleName(name);
      button->setToolTip(name);
      button->setFixedSize(46, 40);
      button->setStyleSheet("padding:0;");
      button->setIconSize(QSize(46, 40));
      bar->addWidget(button);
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

  void selectDisplay(int index)
  {
    send({ { "action", "display" }, { "index", index } });
  }

  void removeDisplay(int key) {
    if (key > 0 && key < INT_MAX - 3)
      send({ { "action", "virtualDisplay" }, { "index", -3 - key }, { "enabled", false } });
  }

  void refreshDisplay()
  {
    const auto choices = displayChoices->actions();
    int index = 0;
    for (auto* choice : choices)
      choice->setChecked(index++ == currentDisplay);
    const auto* current = choices.value(currentDisplay);
    const auto name = current ? current->text() : QStringLiteral("显示屏");
    displayMenu->setTitle(name);
    const bool available = !choices.isEmpty() || (nativeDisplays && !viewOnly);
    displayMenu->setEnabled(available);
    setFrameRateLabel(targetFps);
    refreshResolution();
    refreshScale();
#ifdef Q_OS_MACOS
    toolbar->setDisplays(choices, ownedDisplays, currentDisplay, [this](int key) { removeDisplay(key); }, !viewOnly && !superEnabled);
#else
    while (displayTabs->count()) displayTabs->removeTab(0);
    for (auto* choice : choices) {
      const int tab = displayTabs->addTab(choice->text());
#ifdef Q_OS_WIN
      displayTabs->setTabIcon(tab, lightSurfaceGlyph(ownedDisplays.contains(choice->data().toString()) ? "screen-virtual" : "screen"));
#endif
      const int key = ownedDisplays.value(choice->data().toString()).toInt();
      if (key > 0 && !viewOnly && !superEnabled) {
        auto* close = new QToolButton;
#ifdef Q_OS_WIN
        close->setIcon(lightSurfaceGlyph("item_close"));
#else
        close->setText("×");
#endif
        close->setToolTip("关闭虚拟显示器");
        connect(close, &QToolButton::clicked, this, [this, key] { removeDisplay(key); });
        displayTabs->setTabButton(tab, QTabBar::RightSide, close);
      }
    }
    displayTabs->setCurrentIndex(currentDisplay);
#endif
  }

  void refreshResolution()
  {
    if (!resolution)
      return;
    resolution->setEnabled(!resolution->isEmpty() && currentDisplay >= 0);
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
      choice->setEnabled(percent > 0);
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
    const bool usingMoonlight = text(quality, "kernel") == "moonlight";
    const bool usingTrueColor = flag(quality, "trueColor");
    trueColor->setChecked(usingTrueColor);
    regularColor->setChecked(quality["trueColor"].isBool() && !usingTrueColor);
    regularColor->setText(pendingColor == 0 ? "常规色彩（已请求）" : "常规色彩");
    trueColor->setText(trueColorRequested && !usingTrueColor ? "真彩（已请求）" : "真彩");
    if (hdr) {
      const bool usingHdr = flag(quality, "hdr");
      hdr->setChecked(usingHdr);
      hdr->setText(hdrRequested && !usingHdr ? "HDR（已请求）" : "HDR");
      moonlightKernel->setChecked(usingMoonlight);
      const auto state = text(quality, "kernel");
      const bool known = quality.contains("kernel");
      rustdeskKernel->setChecked(known && !usingMoonlight);
      QString moon = usingMoonlight ? "使用中" : state == "available" ? "可切换" : "";
      QString rust = known && !usingMoonlight ? "使用中" : "";
      if (state == "starting")
        moon = "启动中";
      if (modeRequest.isValid() || modeTimedOut) {
        auto& label = targetMoonlight ? moon : rust;
        label = modeTimedOut ? "请求未生效" : modeField == "hdr" ? "正在切换 HDR"
          : modeField == "trueColor" ? "正在切换色彩" : "切换中";
      }
      if (state == "failed") moon = "连接失败";
      else if (state == "client-missing") moon = "缺少客户端组件";
      else if (state == "host-unavailable") moon = "被控端暂未就绪";
      else if (state == "relay-ports-busy") moon = "本地转发端口被占用";
      else if (state == "secure-desktop") moon = "安全桌面中";
      moonlightKernel->setText(moon.isEmpty() ? "Moonlight" : QString("Moonlight（%1）").arg(moon));
      rustdeskKernel->setText(rust.isEmpty() ? "RustDesk" : QString("RustDesk（%1）").arg(rust));
      const bool pauseTrueColor = hdrRequested && (usingMoonlight || state == "starting");
      trueColor->setEnabled(!pauseTrueColor);
      if (pauseTrueColor)
        trueColor->setText(trueColorRequested ? "真彩（关闭 HDR 后恢复）" : "真彩（需关闭 HDR）");
    }
  }

  void updateVirtualDisplay()
  {
    if (virtualDisplay)
      virtualDisplay->setEnabled(!virtualDisplay->property("busy").toBool() && (nativeDisplays || (!displayProtocolKnown && isWindows && nextVirtual >= 0)));
  }

  void toggle(const QString& option) { send({ { "action", "toggle" }, { "option", option } }); }

  void setVolume(int percent)
  {
    volume = percent;
    send({ { "action", "volume" }, { "percent", percent } });
  }

  void setBitrateLabel(int mbps, bool custom)
  {
    targetBitrate = mbps;
    if (custom && mbps > 0)
      lastCustomBitrate = mbps;
    for (auto* preset : bitratePresets)
      preset->setChecked(!custom && preset->data().toInt() == mbps);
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

  void setBitrate(int mbps, bool custom = false)
  {
    send({ { "action", "bitrate" }, { "mbps", mbps }, { "custom", custom } });
    setBitrateLabel(mbps, custom);
    setEncoding(mbps == 0 ? QStringLiteral("low") : QStringLiteral("custom"));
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
    const bool moonlight = text(quality, "kernel") == "moonlight";
    const auto kernel = moonlight ? QStringLiteral("Moonlight")
      : clock.isValid() ? QStringLiteral("RustDesk") : QStringLiteral("等待画面");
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
    const auto channel = transport.isEmpty() ? path : QString("%1 · %2").arg(transport, path);
    const auto size = screen->frame.size();
    const auto resolutionText = size.isEmpty() ? QStringLiteral("—")
      : QString("%1 × %2").arg(size.width()).arg(size.height());
    const auto bitrate = targetBitrate > 0 ? QString("%1 Mbps").arg(targetBitrate) : QStringLiteral("自动");
    auto color = quality.contains("trueColor")
      ? flag(quality, "trueColor") ? QStringLiteral("4:4:4") : QStringLiteral("4:2:0")
      : QStringLiteral("—");
    if (flag(quality, "hdr"))
      color += " · HDR";
    if (!paintInterval.isValid()) {
      paintInterval.start();
    } else if (paintInterval.elapsed() >= 900) {
      const auto elapsedMs = paintInterval.restart();
      if (moonlight) recordInputSample(elapsedMs);
      paintFps = QString("%1 fps").arg((screen->paintedFrames - lastPaintCount) * 1000.0 / elapsedMs, 0, 'f', 1);
      if (moonlight) send({{"action", "debugPaint"}, {"tenths", qRound((screen->paintedFrames - lastPaintCount) * 10000.0 / elapsedMs)}});
      lastPaintCount = screen->paintedFrames;
    }
    const NetworkRows rows{
      { "当前引擎", kernel },
      { "输出帧率", fps },
      { "本机绘制帧率", valueOrDash(paintFps) },
      { "带宽占用", valueOrDash(speed) },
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
    const auto overlay = showStats ? QString("%1\n%2\n%3\n%4\n%5\n%6\n%7\n目标 %8")
        .arg(time, kernel, valueOrDash(channel).replace(" · ", " "), fps, valueOrDash(speed), observedDelay, resolutionText, bitrate)
      : QString();
    if (screen->stats != overlay) {
      screen->stats = overlay;
      screen->update();
    }
  }
};

// Original 20-unit outlines shared by the folder toolbar and transfer queue.
namespace FileGlyph {
constexpr auto back = "M12 4l-6 6 6 6";
constexpr auto up = "M4 10l6-6 6 6 M10 4v12";
constexpr auto refresh = "M16 8a6 6 0 1 0 0 5 M16 3v5h-5";
constexpr auto create = "M2 6V4h6l2 2h8v10H2V6 M10 8v6 M7 11h6";
constexpr auto file = "M5 2h7l4 4v12H5z M12 2v5h4";
constexpr auto folder = "M2 4h6l2 2h8v10H2z";
constexpr auto drive = "M4 4h12l2 8v4H2v-4z M2 12h16 M14 14h1";
constexpr auto open = "M2 14V4h6l2 2h7v2 M2 16l3-7h14l-3 7z";
constexpr auto play = "M6 4l10 6-10 6z";
constexpr auto pause = "M7 4v12 M13 4v12";
constexpr auto cancel = "M5 5l10 10 M15 5L5 15";
constexpr auto clear = "M3 5h14 M8 5V3h4v2 M5 5l1 12h8l1-12 M8 8v6 M12 8v6";

QIcon icon(const char* path)
{
#ifdef Q_OS_WIN
  static const QHash<QByteArray, const char*> roles{
    {back, "file-back"},
    {up, "file-up"},
    {refresh, "file-refresh"},
    {create, "file-create"},
    {file, "file-file"},
    {folder, "file-folder"},
    {drive, "file-drive"},
    {open, "file-open"},
    {play, "file-play"},
    {pause, "file-pause"},
    {cancel, "file-cancel"},
    {clear, "file-clear"},
  };
  return bundledControlIcon(roles.value(path, ""), false);
#else
  const auto palette = qApp->palette();
  QIcon icon;
  for (auto mode : {QIcon::Normal, QIcon::Disabled}) {
    const auto color = palette.color(mode == QIcon::Disabled ? QPalette::Disabled : QPalette::Active,
                                     QPalette::ButtonText).name();
    const auto key = QStringLiteral("meetdesk-file/%1/%2").arg(color, QString::fromLatin1(path));
    QPixmap pixmap;
    if (!QPixmapCache::find(key, &pixmap)) {
      const auto svg = QStringLiteral("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 20'>"
          "<path d='%1' fill='none' stroke='%2' stroke-width='1.7' stroke-linecap='round' "
          "stroke-linejoin='round'/></svg>").arg(QString::fromLatin1(path), color);
      QSvgRenderer renderer(svg.toUtf8());
      pixmap = QPixmap(64, 64);
      pixmap.fill(Qt::transparent);
      QPainter painter(&pixmap);
      renderer.render(&painter);
      painter.end();
      pixmap.setDevicePixelRatio(4);
      QPixmapCache::insert(key, pixmap);
    }
    icon.addPixmap(pixmap, mode);
  }
  return icon;
#endif
}
}

QLabel* listHint(QTreeWidget* tree, const QString& message)
{
  auto* layout = new QVBoxLayout(tree->viewport());
  auto* hint = new QLabel(message);
  hint->setForegroundRole(QPalette::PlaceholderText);
  hint->setWordWrap(true);
  hint->setAlignment(Qt::AlignCenter);
  hint->setAttribute(Qt::WA_TransparentForMouseEvents);
  layout->addWidget(hint);
  return hint;
}

class FolderPane : public QWidget
{
public:
  using List = std::function<void(const QString&)>;
  using Create = std::function<void(const QString&)>;

  FolderPane(const QString& caption, bool remote, List list, Create create)
    : request(std::move(list)), remoteSide(remote)
  {
    auto* outer = new QVBoxLayout(this);
    outer->setContentsMargins(0, 0, 0, 0);
    outer->setSpacing(7);
    auto* bar = new QHBoxLayout;
    bar->setSpacing(5);
    back = new QPushButton("后退");
    up = new QPushButton("上级");
    auto* refresh = new QPushButton("刷新");
    auto* newFolder = new QPushButton("新建文件夹");
    const std::array glyphs{FileGlyph::back, FileGlyph::up, FileGlyph::refresh, FileGlyph::create};
    int symbol = 0;
    for (auto* button : { back, up, refresh, newFolder }) {
      button->setToolTip(button->text());
      button->setAccessibleName(button->text());
      button->setText({});
      button->setIcon(FileGlyph::icon(glyphs[symbol]));
      button->setObjectName("folderTool");
#ifdef Q_OS_WIN
      button->setIconSize(QSize(26, 26));
#else
      button->setIconSize(QSize(16, 16));
#endif
      button->setFixedSize(28, 28);
      ++symbol;
      bar->addWidget(button);
    }
    outer->addLayout(bar);

    locations = new QComboBox;
    locations->setEditable(true);
    locations->setInsertPolicy(QComboBox::NoInsert);
    locations->setAccessibleName(caption + "路径");
    locations->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
#ifdef Q_OS_MACOS
    locations->setAttribute(Qt::WA_MacSmallSize);
#endif
    locations->setMinimumWidth(100);
    bar->addWidget(locations, 1);
    tree = new QTreeWidget;
    tree->setHeaderLabels({ "名称", "修改日期", "类型", "大小" });
    tree->setRootIsDecorated(false);
    tree->setAlternatingRowColors(true);
    tree->setUniformRowHeights(true);
    tree->setSelectionMode(QAbstractItemView::ExtendedSelection);
    tree->setAccessibleName(caption + "文件");
    tree->setTextElideMode(Qt::ElideMiddle);
    tree->header()->setStretchLastSection(false);
    tree->header()->setMinimumSectionSize(28);
    tree->header()->setSectionResizeMode(QHeaderView::Interactive);
    tree->header()->setSectionResizeMode(0, QHeaderView::Stretch);
    tree->header()->resizeSection(1, tree->fontMetrics().horizontalAdvance("0000-00-00 00:00") + 12);
    tree->header()->resizeSection(2, 54);
    tree->header()->resizeSection(3, 72);
    hint = listHint(tree, "等待读取目录");
    outer->addWidget(tree, 1);
    setEnabled(false);

    connect(back, &QPushButton::clicked, this, [this] {
      if (!history.isEmpty()) {
        returning = true;
        request(history.constLast());
      }
    });
    connect(up, &QPushButton::clicked, this, [this] { request(parentPath()); });
    connect(refresh, &QPushButton::clicked, this, [this] { request(path); });
    connect(locations, &QComboBox::activated, this, [this](int index) {
      request(locations->itemData(index).toString());
    });
    connect(
      locations->lineEdit(), &QLineEdit::returnPressed, this, [this] { request(locations->currentText()); });
    connect(newFolder, &QPushButton::clicked, this, [this, create] {
      if (path.isEmpty() || computerRoot())
        return;
      auto* dialog = new QInputDialog(this);
      dialog->setAttribute(Qt::WA_DeleteOnClose);
      dialog->setWindowTitle("新建文件夹");
      dialog->setLabelText("名称");
      dialog->setWindowModality(Qt::WindowModal);
      const auto parent = path;
      connect(dialog, &QDialog::accepted, this, [this, create, dialog, parent] {
        const auto name = dialog->textValue().trimmed();
        if (name.isEmpty() || name == "." || name == ".." || name.contains('/') ||
            (windows && name.contains('\\'))) {
          auto* message = new QMessageBox(
            QMessageBox::Warning, "新建文件夹", "请输入单个文件夹名称。", QMessageBox::Close, this);
          message->setAttribute(Qt::WA_DeleteOnClose);
          message->open();
          return;
        }
        create(join(parent, name));
      });
      dialog->open();
    });
    connect(tree, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem* item) {
      if (item->data(0, Qt::UserRole + 1).toBool())
        request(entryPath(item));
    });
  }

  QLabel* hint;
  QTreeWidget* tree;
  QString path;
  bool windows = false;

  QString join(const QString& parent, const QString& entry) const
  {
    const QChar separator = windows ? QChar('\\') : QChar('/');
    return parent.endsWith(separator) ? parent + entry : parent + separator + entry;
  }

  bool computerRoot() const { return windows && path == "/"; }

  QString entryPath(QTreeWidgetItem* item) const
  {
    const auto entry = item->data(0, Qt::UserRole).toString();
    return item->data(0, Qt::UserRole + 2).toBool() ? entry + "\\" : join(path, entry);
  }

  void fail()
  {
    returning = false;
    locations->setEditText(path);
    if (path.isEmpty()) hint->setText("无法读取目录");
  }

  void showFolder(const QString& folder, const QJsonArray& entries)
  {
    if (folder != path) {
      if (returning && !history.isEmpty())
        history.removeLast();
      else if (!path.isEmpty())
        history.append(path);
    }
    returning = false;
    path = folder;
    hint->setText("此目录为空");
    hint->setVisible(entries.isEmpty());
    locations->setEditText(folder);
    locations->setToolTip(folder);
    back->setEnabled(!history.isEmpty());
    up->setEnabled(!folder.isEmpty() && folder != "/");
    const QSignalBlocker loading(tree);
    tree->clear();
    QFileIconProvider icons;
    QList<QIcon> received;
    const auto genericFile = FileGlyph::icon(FileGlyph::file);
    const auto genericFolder = FileGlyph::icon(FileGlyph::folder);
    const auto genericDrive = FileGlyph::icon(FileGlyph::drive);
    for (const auto item : entries) {
      const auto entry = item.toObject();
      const auto name = text(entry, "name");
      const bool directory = flag(entry, "directory");
      const bool drive = flag(entry, "drive");
      const auto modified = entry["modified"].toInteger();
      const auto date = modified > 0
                          ? QDateTime::fromSecsSinceEpoch(modified).toLocalTime().toString("yyyy-MM-dd HH:mm")
                          : QString();
      const auto size = directory ? QString() : QLocale().formattedDataSize(entry["size"].toInteger());
      const auto suffix = QFileInfo(name).suffix();
      auto* row = new QTreeWidgetItem(tree, { name, date, directory ? "文件夹" : suffix, size });
      QIcon icon;
#ifdef Q_OS_WIN
      static const QHash<QString, const char*> types{
        {"pdf","file-pdf"},{"doc","file-word"},{"docx","file-word"},{"ppt","file-ppt"},{"pptx","file-ppt"},
        {"xls","file-excel"},{"xlsx","file-excel"},{"txt","file-text"},{"png","file-picture"},{"jpg","file-picture"},
        {"jpeg","file-picture"},{"mp4","file-video"},{"mp3","file-music"}
      };
      if (!directory && !drive) icon = bundledControlIcon(types.value(suffix.toLower(), "file-file"), false);
#else
      if (remoteSide) {
        const auto encoded = text(entry, "icon");
        if (encoded.startsWith('@')) {
          bool ok;
          const int index = encoded.mid(1).toInt(&ok);
          if (ok && index >= 0 && index < received.size())
            icon = received.at(index);
        } else if (!encoded.isEmpty() && encoded.size() <= 6144) {
          QBuffer data;
          data.setData(QByteArray::fromBase64(encoded.toLatin1()));
          data.open(QIODevice::ReadOnly);
          QImageReader reader(&data, "PNG");
          const auto size = reader.size();
          if (size.isValid() && size.width() <= 32 && size.height() <= 32)
            icon = QIcon(QPixmap::fromImage(reader.read()));
        }
        received.append(icon);
      } else {
        icon = icons.icon(QFileInfo(drive ? name + "\\" : join(path, name)));
      }
#endif
      if (icon.isNull())
        icon = drive ? genericDrive : directory ? genericFolder : genericFile;
      row->setIcon(0, icon);
      row->setFlags(row->flags() & ~Qt::ItemIsUserCheckable);
      row->setData(3, Qt::UserRole, directory ? 0 : entry["size"].toInteger());
      row->setTextAlignment(3, Qt::AlignRight | Qt::AlignVCenter);
      row->setData(0, Qt::UserRole, name);
      row->setData(0, Qt::UserRole + 1, directory);
      row->setData(0, Qt::UserRole + 2, drive);
      row->setToolTip(0, name);
    }
    setEnabled(true);
  }

  void setLocations(const QJsonArray& items)
  {
    static const QMap<QString, QString> names{ { "computer", "此电脑" }, { "home", "个人文件夹" },
                                               { "desktop", "桌面" },    { "downloads", "下载" },
                                               { "documents", "文档" },  { "pictures", "图片" },
                                               { "music", "音乐" },      { "videos", "视频" } };
    const QSignalBlocker block(locations);
    locations->clear();
    for (const auto item : items) {
      const auto value = item.toObject();
      const auto location = text(value, "path");
      const auto kind = text(value, "kind");
      auto name = text(value, "name");
      if (name.isEmpty())
        name = names.value(kind, location);
#ifdef Q_OS_WIN
      static const QHash<QString, const char*> artwork{
        {"computer","location-computer"}, {"desktop","location-desktop"}, {"downloads","location-downloads"},
        {"documents","location-documents"}, {"home","file-folder"}, {"drive","file-drive"},
        {"pictures","file-picture"}, {"videos","file-video"}, {"music","file-music"}
      };
      const auto art = artwork.value(kind, nullptr);
      locations->addItem(art ? bundledControlIcon(art, false) : QIcon(), name, location);
#else
      QPixmap pixmap;
      pixmap.loadFromData(QByteArray::fromBase64(text(value, "icon").toLatin1()), "PNG");
      locations->addItem(QIcon(pixmap), name, location);
#endif
    }
    locations->setEditText(path);
  }

private:
  List request;
  bool remoteSide;
  QComboBox* locations;
  QPushButton* back;
  QPushButton* up;
  QStringList history;
  bool returning = false;

  QString parentPath() const
  {
    if (!windows) {
      const auto trimmed = path.endsWith('/') ? path.chopped(1) : path;
      return trimmed.left(qMax(1, trimmed.lastIndexOf('/')));
    }
    const auto trimmed = path.endsWith('\\') ? path.chopped(1) : path;
    const auto separator = trimmed.lastIndexOf('\\');
    if (separator < 0)
      return "/";
    return separator == 2 ? trimmed.left(3) : trimmed.left(separator);
  }
};

class TransferProgressDelegate : public QStyledItemDelegate
{
public:
  using QStyledItemDelegate::QStyledItemDelegate;
  static constexpr int ProgressRole = Qt::UserRole + 1;
  static constexpr int BytesRole = Qt::UserRole + 2;
  static constexpr int SpeedRole = Qt::UserRole + 3;

  void paint(QPainter* painter, const QStyleOptionViewItem& option, const QModelIndex& index) const override
  {
    const auto progress = index.data(ProgressRole);
    if (!progress.isValid()) {
      QStyledItemDelegate::paint(painter, option, index);
      return;
    }

    QStyleOptionViewItem cell(option);
    initStyleOption(&cell, index);
    auto* style = cell.widget ? cell.widget->style() : QApplication::style();
    cell.text.clear();
    style->drawControl(QStyle::CE_ItemViewItem, &cell, painter, cell.widget);

    const QRect bounds = cell.rect.adjusted(4, 0, -4, 0);
    auto summary = QString("%1%").arg(progress.toInt());
    const auto speed = index.data(SpeedRole).toLongLong();
    if (speed > 0) {
      const auto withSpeed = summary + " · " + QLocale().formattedDataSize(speed) + "/s";
      if (cell.fontMetrics.horizontalAdvance(withSpeed) + 32 <= bounds.width())
        summary = withSpeed;
    }
    const int textWidth = cell.fontMetrics.horizontalAdvance(summary);
    const int width = qMin(52, bounds.width() - textWidth - 8);
    int textOffset = 0;
    if (width >= 24) {
      QStyleOptionProgressBar bar;
      bar.rect = QRect(bounds.left(), bounds.top(), width, bounds.height());
      bar.state = (cell.state & (QStyle::State_Enabled | QStyle::State_Active)) | QStyle::State_Horizontal;
      bar.palette = cell.palette;
      bar.minimum = 0;
      bar.maximum = 100;
      bar.progress = progress.toInt();
      style->drawControl(QStyle::CE_ProgressBar, &bar, painter, cell.widget);
      textOffset = width + 8;
    }
    painter->save();
    painter->setClipRect(cell.rect, Qt::IntersectClip);
    painter->setFont(cell.font);
    painter->setPen(cell.palette.color(cell.state & QStyle::State_Selected
                                        ? QPalette::HighlightedText : QPalette::Text));
    painter->drawText(bounds.adjusted(textOffset, 0, 0, 0), Qt::AlignVCenter, summary);
    painter->restore();
  }
};

#ifdef Q_OS_MACOS
constexpr auto revealFileCaption = "在 Finder 中显示";
#elif defined(Q_OS_WIN)
constexpr auto revealFileCaption = "在资源管理器中显示";
#else
constexpr auto revealFileCaption = "打开本机文件夹";
#endif

void revealLocalFile(const QString& path)
{
#ifdef Q_OS_MACOS
  revealMeetDeskFileInFinder(path);
#else
  const QFileInfo file(path);
#ifdef Q_OS_WIN
  if (file.exists()) {
    const HRESULT initialized = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    if (SUCCEEDED(initialized)) {
      const auto nativePath = QDir::toNativeSeparators(file.absoluteFilePath()).toStdWString();
      auto* item = ILCreateFromPathW(nativePath.c_str());
      const bool revealed = item && SUCCEEDED(SHOpenFolderAndSelectItems(item, 0, nullptr, 0));
      if (item)
        ILFree(item);
      CoUninitialize();
      if (revealed)
        return;
    }
  }
#endif
  QDesktopServices::openUrl(QUrl::fromLocalFile(file.absolutePath()));
#endif
}

class TransferRowControls : public QWidget
{
public:
  TransferRowControls()
  {
    auto* layout = new QHBoxLayout(this);
    layout->setContentsMargins(2, 0, 2, 0);
    layout->setSpacing(4);
    for (auto* button : {primary, secondary}) {
#ifdef Q_OS_MACOS
      button->setAttribute(Qt::WA_MacSmallSize);
#endif
      button->setFixedWidth(27);
      button->setIconSize(QSize(13, 13));
      layout->addWidget(button);
    }
  }

  void setState(const QString& state)
  {
    const bool running = state == "正在传输";
    const bool waiting = state == "等待继续";
    setAction(primary, running ? "暂停传输" : waiting ? "继续传输" : revealFileCaption,
              running ? FileGlyph::pause : waiting ? FileGlyph::play : FileGlyph::open);
    setAction(secondary, running || waiting ? "取消传输" : "移除任务",
              running || waiting ? FileGlyph::cancel : FileGlyph::clear);
  }

  QPushButton* const primary = new QPushButton(this);
  QPushButton* const secondary = new QPushButton(this);

private:
  void setAction(QPushButton* button, const QString& name, const char* glyph)
  {
    if (button->accessibleName() == name)
      return;
    button->setIcon(FileGlyph::icon(glyph));
    button->setToolTip(name);
    button->setAccessibleName(name);
  }
};

class FileWindow : public SessionWindow
{
public:
  explicit FileWindow(const QString& device)
    : SessionWindow(device)
  {
    setWindowTitle("文件传输 · " + device);
    resize(962, 616);
    setMinimumSize(790, 540);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(16, 14, 16, 16);
    localName = new ElidedLabel(QSysInfo::machineHostName());
    remoteName = new ElidedLabel(device);
    for (auto* name : {localName, remoteName}) {
      auto font = name->font();
      font.setWeight(QFont::DemiBold);
      name->setFont(font);
      name->setToolTip(name->text());
    }
    upload = new QPushButton("发送");
    download = new QPushButton("接收");
#ifdef Q_OS_WIN
    upload->setIcon(bundledControlIcon("file-right", false));
    download->setIcon(bundledControlIcon("file-left", false));
#else
    upload->setIcon(style()->standardIcon(QStyle::SP_ArrowRight));
    download->setIcon(style()->standardIcon(QStyle::SP_ArrowLeft));
#endif
    upload->setAccessibleName("将所选文件发送到远端");
    download->setAccessibleName("将所选文件接收到本机");
    for (auto* button : {upload, download}) {
#ifdef Q_OS_MACOS
      button->setAttribute(Qt::WA_MacSmallSize);
#endif
      button->setToolTip(button->accessibleName());
    }

    auto* vertical = new QSplitter(Qt::Vertical);
    auto* panes = new QSplitter(Qt::Horizontal);
    local = buildPane("本机", false);
#ifdef Q_OS_WIN
    local->windows = true;
#endif
    remote = buildPane("远端 · " + device, true);
    auto addSide = [panes](FolderPane* pane, QLabel* name, QPushButton* send, bool remote) {
      auto* side = new QWidget;
      side->setObjectName("filePanel");
      auto* column = new QVBoxLayout(side);
      column->setContentsMargins(10, 8, 10, 8);
      auto* heading = new QHBoxLayout;
      column->setSpacing(8);
      name->setMinimumWidth(1);
      name->setAlignment(Qt::AlignVCenter | (remote ? Qt::AlignRight : Qt::AlignLeft));
      if (remote) {
        heading->addWidget(send);
        heading->addStretch();
        heading->addWidget(label("远端"));
        heading->addWidget(name);
      } else {
        heading->addWidget(name);
        heading->addWidget(label("本机"));
        heading->addStretch();
        heading->addWidget(send);
      }
      column->addLayout(heading);
      column->addWidget(pane, 1);
      panes->addWidget(side);
    };
    addSide(local, localName, upload, false);
    addSide(remote, remoteName, download, true);
    panes->setHandleWidth(10);
    panes->setSizes({ 450, 450 });
    panes->setChildrenCollapsible(false);
    vertical->addWidget(panes);

    auto* transfers = new QWidget;
    transfers->setObjectName("filePanel");
    auto* transferLayout = new QVBoxLayout(transfers);
    transferLayout->setContentsMargins(10, 8, 10, 8);
    status->setContentsMargins(0, 0, 0, 0);
    auto* transferBar = new QHBoxLayout;
    auto* queueTitle = label("传输列表");
    queueTitle->setFont(localName->font());
    transferBar->addWidget(queueTitle);
    counts = label();
    transferBar->addWidget(counts);
    transferBar->addWidget(status);
    transferBar->addStretch();
    resume = new QAction("全部继续", this);
    pause = new QAction("全部暂停", this);
    cancel = new QAction("全部取消", this);
    clear = new QAction("清除已结束任务", this);
    const std::array glyphs{FileGlyph::play, FileGlyph::pause, FileGlyph::cancel, FileGlyph::clear};
    size_t symbolIndex = 0;
    for (auto* action : {resume, pause, cancel, clear}) {
      auto* button = new QPushButton;
      button->setAccessibleName(action->text());
      button->setToolTip(action->text());
      button->setObjectName("folderTool");
      button->setFixedSize(28, 28);
      button->setIcon(FileGlyph::icon(glyphs[symbolIndex]));
      ++symbolIndex;
      connect(button, &QPushButton::clicked, action, &QAction::trigger);
      connect(action, &QAction::changed, button, [button, action] {
        button->setEnabled(action->isEnabled());
      });
      transferBar->addWidget(button);
    }
    transferLayout->addLayout(transferBar);
    queue = new QTreeWidget;
    queue->setHeaderLabels({ "名称", "状态", "大小", "发送路径", "接收路径", "操作" });
    queue->setRootIsDecorated(false);
    queue->setTextElideMode(Qt::ElideMiddle);
    queue->setSelectionMode(QAbstractItemView::ExtendedSelection);
    queue->setAccessibleName(queueTitle->text());
    queue->setAlternatingRowColors(true);
    queue->setItemDelegateForColumn(1, new TransferProgressDelegate(queue));
    auto* header = queue->header();
    header->setStretchLastSection(false);
    header->setMinimumSectionSize(36);
    header->setSectionResizeMode(QHeaderView::Interactive);
    header->setSectionResizeMode(0, QHeaderView::Stretch);
    header->resizeSection(1, 170);
    header->resizeSection(2, 96);
    header->resizeSection(3, 145);
    header->resizeSection(4, 145);
    header->setSectionResizeMode(5, QHeaderView::ResizeToContents);
    queueHint = listHint(queue, "选择本机文件后点击“发送”，或选择远端文件后点击“接收”。");
    transferLayout->addWidget(queue, 1);
    vertical->addWidget(transfers);
    vertical->setHandleWidth(8);
    vertical->setSizes({ 340, 165 });
    vertical->setChildrenCollapsible(false);
    layout->addWidget(vertical, 1);
    setCentralWidget(content);
#ifdef Q_OS_WIN
    content->setStyleSheet(R"(
      QWidget {background:white;color:#202124;font:14px "Microsoft YaHei UI";}
      QWidget#filePanel {background:white;border:1px solid #d9d9d9;border-radius:4px;}
      QTreeWidget {background:white;alternate-background-color:#f8fafb;color:#222;border:0;border-top:1px solid #d9d9d9;selection-color:#181818;selection-background-color:#dcdcdc;}
      QTreeWidget::item {height:27px;background:white;color:#222;} QTreeWidget::item:alternate {background:#f8fafb;} QTreeWidget::item:selected {background:#dcdcdc;color:#181818;}
      QHeaderView::section {background:transparent;color:rgba(0,0,0,156);height:28px;padding:4px 0 0 7px;border:0;border-left:1px solid #e9ecf1;font:14px "Microsoft YaHei UI";}
      QScrollBar:vertical {background:transparent;width:4px;margin-right:2px;border:0;}
      QScrollBar::handle:vertical {background:rgba(0,0,0,64);border-radius:1px;min-height:8px;}
      QScrollBar::handle:vertical:hover,QScrollBar::handle:vertical:pressed {background:rgba(0,0,0,115);}
      QScrollBar::add-page:vertical,QScrollBar::sub-page:vertical {background:transparent;}
      QScrollBar::add-line:vertical,QScrollBar::sub-line:vertical {height:0;}
      QSplitter {background:#f9fbfd;}
      QComboBox,QLineEdit,QPushButton {background:white;color:#222;border:1px solid #d9d9d9;border-radius:4px;padding:2px 6px;}
      QPushButton:disabled {color:#959595;}
      QPushButton#folderTool {background:transparent;border:0;border-radius:3px;padding:2px;}
      QPushButton#folderTool:hover:enabled {background:#e8ebed;}
      QLabel {color:#26282b;background:transparent;}
    )");
#else
    setStyleSheet(R"(
      QWidget#filePanel { background:palette(base); border:1px solid palette(midlight); border-radius:8px; }
      QTreeWidget { border:0; background:palette(base); }
      QHeaderView::section { background:palette(base); color:palette(window-text); padding:4px;
                             border:0; border-bottom:1px solid palette(midlight); }
      QPushButton#folderTool { background:transparent; border:1px solid transparent; border-radius:5px; padding:2px; }
      QPushButton#folderTool:hover:enabled { background:palette(alternate-base); border-color:palette(midlight); }
      QPushButton#folderTool:pressed, QPushButton#folderTool:focus { border-color:palette(highlight); }
    )");
#endif


    connect(local->tree, &QTreeWidget::itemSelectionChanged, this, [this] { updateActions(); });
    connect(remote->tree, &QTreeWidget::itemSelectionChanged, this, [this] { updateActions(); });
    setupDeletion(local, false);
    setupDeletion(remote, true);
    connect(upload, &QPushButton::clicked, this, [this] { transfer(false); });
    connect(download, &QPushButton::clicked, this, [this] { transfer(true); });
    connect(pause, &QAction::triggered, this, [this] {
      for (auto* row : jobs.values()) {
        if (row->text(1) == "正在传输")
          pauseJob(row);
      }
      updateQueue();
    });
    connect(cancel, &QAction::triggered, this, [this] {
      for (auto* row : jobs.values()) {
        if (row->text(1) == "已完成" || row->text(1) == "已取消" || row->text(1) == "失败")
          continue;
        cancelJob(row);
      }
      updateQueue();
    });
    connect(resume, &QAction::triggered, this, [this] {
      for (auto* row : jobs.values()) {
        if (row->text(1) == "等待继续")
          resumeJob(row);
      }
      updateQueue();
    });
    connect(clear, &QAction::triggered, this, [this] {
      for (auto it = jobs.begin(); it != jobs.end();) {
        auto* row = it.value();
        if (row->text(1) == "已完成" || row->text(1) == "失败" || row->text(1) == "已取消") {
          delete row;
          it = jobs.erase(it);
        } else {
          ++it;
        }
      }
      updateQueue();
    });
    updateQueue();
    updateActions();
  }

protected:
  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    const auto type = text(event, "event");
    auto* pane = flag(event, "remote") ? remote : local;
    if (type == "peer") {
      status->hide();
      if (!text(event, "hostname").isEmpty()) {
        remoteName->setText(text(event, "hostname"));
        remoteName->setToolTip(remoteName->text());
      }
      remote->windows = text(event, "platform") == "Windows";
      requestFolder(true, remote->path);
      updateActions();
    } else if (type == "message") {
      status->setVisible(text(event, "kind") == "error" || flag(event, "retry"));
    } else if (type == "folder") {
      pane->showFolder(text(event, "path"), event["entries"].toArray());
      updateActions();
    } else if (type == "fileError") {
      pane->fail();
      status->show();
      status->setText("无法打开文件夹 · " + text(event, "text"));
    } else if (type == "locations") {
      pane->setLocations(event["items"].toArray());
    } else if (type == "options") {
      localName->setText(text(event, "local"));
      localName->setToolTip(localName->text());
    } else if (type == "job") {
      updateJob(event);
      updateQueue();
    } else if (type == "jobSize") {
      if (auto* row = jobs.value(number(event, "id"))) {
        row->setData(2, Qt::UserRole, event["size"].toInteger());
        row->setData(2, Qt::UserRole + 1, number(event, "files"));
        updateProgress(row);
      }
    } else if (type == "deleteListing") {
      const int id = number(event, "id");
      auto deletion = removals.find(id);
      if (deletion != removals.end()) {
        deletion->files = number(event, "files");
        if (deletion->files == 0) {
          finishRemoval(id);
        } else {
          auto* source = deletion->remote ? remote : local;
          send({ { "action", "deleteContents" },
                 { "id", id },
                 { "remote", deletion->remote },
                 { "first", source->join(deletion->path, text(event, "first")) } });
        }
      }
    } else if (type == "restoreJob") {
      const auto job = event["job"].toObject();
      const int id = number(event, "id");
      if (jobs.contains(id))
        return;
      const bool incoming = flag(job, "is_remote");
      const auto source = text(job, incoming ? "remote" : "to");
      const auto target = text(job, incoming ? "to" : "remote");
      auto* restored = addRow(id, incoming, source, target);
      setJobState(restored, "等待继续");
      restored->setData(1, Qt::UserRole, number(job, "file_num"));
      updateQueue();
      send({ { "action", "restore" },
             { "id", id },
             { "remote", incoming },
             { "path", source },
             { "to", target },
             { "file", number(job, "file_num") } });
    } else if (type == "overwrite") {
      auto* box = new QMessageBox(QMessageBox::Question,
                                  "文件冲突",
                                  "目标已存在。覆盖此文件？\n" + text(event, "path"),
                                  QMessageBox::NoButton,
                                  this);
      box->setTextFormat(Qt::PlainText);
      box->setAttribute(Qt::WA_DeleteOnClose);
      box->setWindowModality(Qt::WindowModal);
      auto* replace = box->addButton("覆盖", QMessageBox::AcceptRole);
      box->addButton("跳过", QMessageBox::RejectRole);
      connect(box, &QMessageBox::finished, this, [=] {
        send({ { "action", "overwrite" },
               { "id", number(event, "id") },
               { "file", number(event, "file") },
               { "replace", box->clickedButton() == replace },
               { "upload", flag(event, "upload") } });
      });
      box->open();
    }
  }

private:
  QLabel* localName;
  QLabel* remoteName;
  FolderPane* local;
  FolderPane* remote;
  QPushButton* upload;
  QPushButton* download;
  QTreeWidget* queue;
  QAction *resume, *pause, *cancel, *clear;
  QLabel* counts;
  QLabel* queueHint;

  void updateQueue()
  {
    int completed = 0, ended = 0, running = 0, waiting = 0;
    for (auto* row : jobs) {
      const auto state = row->text(1);
      if (state == "正在传输") ++running;
      else if (state == "等待继续") ++waiting;
      else {
        ++ended;
        if (state == "已完成") ++completed;
      }
    }
    queueHint->setVisible(jobs.isEmpty());
    counts->setVisible(!jobs.isEmpty());
    counts->setText(QString("共 %1 项 · 已完成 %2 项").arg(jobs.size()).arg(completed));
    resume->setEnabled(waiting > 0);
    pause->setEnabled(running > 0);
    cancel->setEnabled(running + waiting > 0);
    clear->setEnabled(ended > 0);
  }
  QMap<int, QTreeWidgetItem*> jobs;
  QMap<int, bool> creates;
  struct Removal
  {
    QString path;
    bool remote;
    bool directory;
    int files = 0;
  };
  QMap<int, Removal> removals;
  int nextId = 100000;

  void setupDeletion(FolderPane* pane, bool remoteSide)
  {
    auto* remove = new QAction("删除所选…", pane->tree);
    pane->tree->addAction(remove);
    pane->tree->setContextMenuPolicy(Qt::ActionsContextMenu);
    remove->setEnabled(false);
    connect(pane->tree, &QTreeWidget::itemSelectionChanged, this, [pane, remove] {
      remove->setEnabled(!pane->computerRoot() && !pane->tree->selectedItems().isEmpty());
    });
    connect(remove, &QAction::triggered, this, [this, pane, remoteSide] {
      QList<Removal> targets;
      QStringList paths;
      for (auto* item : pane->tree->selectedItems()) {
        const auto path = pane->entryPath(item);
        targets.append({ path, remoteSide, item->data(0, Qt::UserRole + 1).toBool() });
        paths.append(path);
      }
      if (targets.isEmpty() || pane->computerRoot())
        return;
      auto* box = new QMessageBox(QMessageBox::Warning,
                                  "删除文件",
                                  "删除以下项目及所选文件夹中的内容？\n" + paths.join('\n'),
                                  QMessageBox::NoButton,
                                  this);
      box->setTextFormat(Qt::PlainText);
      box->setAttribute(Qt::WA_DeleteOnClose);
      box->setWindowModality(Qt::WindowModal);
      auto* confirm = box->addButton("删除", QMessageBox::DestructiveRole);
      box->setDefaultButton(box->addButton("取消", QMessageBox::RejectRole));
      connect(confirm, &QPushButton::clicked, this, [this, targets] {
        for (const auto& target : targets) {
          const int id = nextId++;
          removals.insert(id, target);
          send({ { "action", "delete" },
                 { "id", id },
                 { "remote", target.remote },
                 { "path", target.path },
                 { "directory", target.directory } });
        }
      });
      box->open();
    });
  }

  void finishRemoval(int id)
  {
    const auto deletion = removals.take(id);
    if (deletion.directory)
      send({ { "action", "finishDelete" },
             { "id", id },
             { "remote", deletion.remote },
             { "path", deletion.path } });
    requestFolder(deletion.remote, (deletion.remote ? remote : local)->path);
  }

  FolderPane* buildPane(const QString& name, bool remote)
  {
    return new FolderPane(
      name, remote,
      [this, remote](const QString& path) { requestFolder(remote, path); },
      [this, remote](const QString& path) {
        const int id = nextId++;
        creates.insert(id, remote);
        send({ { "action", "createDir" }, { "remote", remote }, { "id", id }, { "path", path } });
      });
  }

  void requestFolder(bool remote, const QString& path)
  {
    send({ { "action", "list" }, { "remote", remote }, { "path", path } });
  }

  void updateActions()
  {
    const bool usable = ready && !local->path.isEmpty() && !remote->path.isEmpty() &&
                        !local->computerRoot() && !remote->computerRoot();
    upload->setEnabled(usable && !local->tree->selectedItems().isEmpty());
    download->setEnabled(usable && !remote->tree->selectedItems().isEmpty());
  }

  void transfer(bool incoming)
  {
    auto* from = incoming ? remote : local;
    auto* to = incoming ? local : remote;
    for (auto* selected : from->tree->selectedItems()) {
      const auto source = from->entryPath(selected);
      const auto target = to->join(to->path, selected->data(0, Qt::UserRole).toString());
      const int id = nextId++;
      auto* row = addRow(id, incoming, source, target, selected->icon(0));
      if (!selected->data(0, Qt::UserRole + 1).toBool()) {
        row->setData(2, Qt::UserRole, selected->data(3, Qt::UserRole));
        updateProgress(row);
      }
      send({ { "action", "transfer" },
             { "id", id },
             { "remote", incoming },
             { "path", source },
             { "to", target } });
    }
  }

  QTreeWidgetItem* addRow(int id, bool incoming, const QString& source, const QString& target, const QIcon& sourceIcon = {})
  {
    auto name = source;
    if ((incoming ? remote : local)->windows)
      name.replace('\\', '/');
    auto* row = new QTreeWidgetItem(queue, { QFileInfo(name).fileName(), "正在传输", {}, source, target });
    row->setData(0, Qt::UserRole, id);
    row->setData(0, Qt::UserRole + 1, incoming);
    if (!sourceIcon.isNull())
      row->setIcon(0, sourceIcon);
#ifdef Q_OS_WIN
    else
      row->setIcon(0, FileGlyph::icon(FileGlyph::file));
#else
    else if (incoming)
      row->setIcon(0, FileGlyph::icon(FileGlyph::file));
    else
      row->setIcon(0, QFileIconProvider().icon(QFileInfo(source)));
#endif
    row->setToolTip(0, row->text(0));
    row->setTextAlignment(2, Qt::AlignRight | Qt::AlignVCenter);
    row->setToolTip(3, source);
    row->setToolTip(4, target);
    row->setText(3, (incoming ? "远端  " : "本机  ") + source);
    row->setText(4, (incoming ? "本机  " : "远端  ") + target);
    auto* actions = new TransferRowControls;
    actions->setState(row->text(1));
    connect(actions->primary, &QPushButton::clicked, this, [this, row, incoming, source, target] {
      const auto state = row->text(1);
      if (state == "正在传输")
        pauseJob(row);
      else if (state == "等待继续")
        resumeJob(row);
      else
        revealLocalFile(incoming ? target : source);
      updateQueue();
    });
    connect(actions->secondary, &QPushButton::clicked, this, [this, row] {
      const auto state = row->text(1);
      if (state == "正在传输" || state == "等待继续")
        cancelJob(row);
      else
        delete jobs.take(row->data(0, Qt::UserRole).toInt());
      updateQueue();
    });
    queue->setItemWidget(row, 5, actions);
    jobs.insert(id, row);
    updateQueue();
    return row;
  }

  void setJobState(QTreeWidgetItem* row, const QString& state)
  {
    if (row->text(1) != state) {
      row->setText(1, state);
      static_cast<TransferRowControls*>(queue->itemWidget(row, 5))->setState(state);
    }
    updateProgress(row);
  }

  void pauseJob(QTreeWidgetItem* row)
  {
    // Late completions for the cancelled operation must never finish the replacement job.
    const int oldId = row->data(0, Qt::UserRole).toInt();
    send({ { "action", "cancel" }, { "id", oldId } });
    jobs.remove(oldId);
    const int id = nextId++;
    jobs.insert(id, row);
    row->setData(0, Qt::UserRole, id);
    setJobState(row, "等待继续");
    send({ { "action", "restore" },
           { "id", id },
           { "remote", row->data(0, Qt::UserRole + 1).toBool() },
           { "path", row->toolTip(3) },
           { "to", row->toolTip(4) },
           { "file", row->data(1, Qt::UserRole).toInt() } });
  }

  void resumeJob(QTreeWidgetItem* row)
  {
    send({ { "action", "resume" },
           { "id", row->data(0, Qt::UserRole).toInt() },
           { "remote", row->data(0, Qt::UserRole + 1).toBool() } });
    setJobState(row, "正在传输");
  }

  void cancelJob(QTreeWidgetItem* row)
  {
    send({ { "action", "cancel" }, { "id", row->data(0, Qt::UserRole).toInt() } });
    setJobState(row, "已取消");
  }

  void updateProgress(QTreeWidgetItem* row)
  {
    const auto size = row->data(2, Qt::UserRole);
    const auto bytes = row->data(1, TransferProgressDelegate::BytesRole);
    const auto speed = row->data(1, TransferProgressDelegate::SpeedRole).toLongLong();
    const auto state = row->text(1);
    const bool running = state == "正在传输";
    const auto total = size.toLongLong();
    const bool showsProgress = running && total > 0 && bytes.isValid();
    auto amount = size.isValid() ? QLocale().formattedDataSize(total) : QString();
    auto detailAmount = amount;
    if (running && bytes.isValid()) {
      const auto sent = QLocale().formattedDataSize(bytes.toLongLong());
      detailAmount = total > 0 ? sent + " / " + amount : sent;
      if (!size.isValid())
        amount = sent;
    }
    row->setText(2, amount);
    row->setToolTip(2, detailAmount);
    const int percentage = showsProgress ? qRound(qBound(0.0, 100.0 * bytes.toLongLong() / total, 100.0)) : 0;
    row->setData(1, TransferProgressDelegate::ProgressRole, showsProgress ? QVariant(percentage) : QVariant());
    if (state != "失败") {
      auto detail = state;
      if (showsProgress)
        detail += QString(" · %1%").arg(percentage);
      if (running && speed > 0)
        detail += " · " + QLocale().formattedDataSize(speed) + "/s";
      row->setToolTip(1, detail);
      row->setData(1, Qt::AccessibleTextRole, detail);
    } else {
      row->setData(1, Qt::AccessibleTextRole, state + " · " + row->toolTip(1));
    }
  }

  void updateJob(const QJsonObject& event)
  {
    const int id = number(event, "id");
    const auto state = text(event, "state");
    if (auto removal = removals.find(id); removal != removals.end()) {
      if (state == "error") {
        status->show();
        status->setText("删除失败 · " + text(event, "text"));
        removals.erase(removal);
      } else if (state == "done" && number(event, "file") >= removal->files - 1) {
        finishRemoval(id);
      }
      return;
    }
    if (creates.contains(id)) {
      const bool incoming = creates.take(id);
      if (state == "done")
        requestFolder(incoming, (incoming ? remote : local)->path);
      else {
        status->show();
        status->setText(text(event, "text"));
      }
      return;
    }
    if (auto* row = jobs.value(id); row && row->text(1) != "已取消") {
      if (state == "done") {
        const int count = row->data(2, Qt::UserRole + 1).toInt();
        const int file = number(event, "file");
        if (file >= 0 && file < count - 1)
          return;
        setJobState(row, "已完成");
        const bool incoming = row->data(0, Qt::UserRole + 1).toBool();
        requestFolder(!incoming, (incoming ? local : remote)->path);
      } else if (state == "error") {
        row->setToolTip(1, text(event, "text"));
        setJobState(row, "失败");
      } else {
        row->setData(1, Qt::UserRole, qMax(0, number(event, "file")));
        row->setData(1, TransferProgressDelegate::BytesRole, event["bytes"].toInteger());
        row->setData(1, TransferProgressDelegate::SpeedRole, event["speed"].toVariant().toLongLong());
        setJobState(row, "正在传输");
      }
    }
  }
};

class TunnelWindow : public SessionWindow
{
public:
  explicit TunnelWindow(const QString& device) : SessionWindow(device)
  {
    setWindowTitle("端口映射");
    resize(920, 680);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(24, 16, 24, 24);
    auto* heading = new QHBoxLayout;
    auto* deviceHeading = new ElidedLabel(device);
    deviceHeading->setProperty("type", "title");
    deviceHeading->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    heading->addWidget(deviceHeading, 1);
    heading->addWidget(status);
    layout->addLayout(heading);
    auto* card = new QWidget;
    card->setObjectName("card");
    auto* list = new QVBoxLayout(card);
    auto* toolbar = new QHBoxLayout;
    toolbar->addWidget(label("映射列表"));
    toolbar->addStretch();
    add = new QPushButton("⊕ 添加");
    toolbar->addWidget(add);
    list->addLayout(toolbar);
    mappings = new QTreeWidget;
    mappings->setRootIsDecorated(false);
    mappings->setHeaderLabels({"名称", "本地端口", "目标地址", "目标端口", "映射状态", "操作"});
    mappings->header()->setSectionResizeMode(QHeaderView::Stretch);
    list->addWidget(mappings, 1);
    auto* emptyLayout = new QVBoxLayout(mappings->viewport());
    empty = new QWidget;
    auto* prompt = new QVBoxLayout(empty);
    auto* illustration = label();
    illustration->setAlignment(Qt::AlignCenter);
#ifdef Q_OS_WIN
    illustration->setPixmap(lightSurfaceGlyph("point.3.connected.trianglepath.dotted").pixmap(48,48));
#else
    illustration->setPixmap(style()->standardIcon(QStyle::SP_DirOpenIcon).pixmap(56, 56));
#endif
    prompt->addWidget(illustration);
    prompt->addWidget(label("暂无映射规则"), 0, Qt::AlignCenter);
    auto* first = new QPushButton("添加");
    prompt->addWidget(first, 0, Qt::AlignCenter);
    emptyLayout->addWidget(empty, 0, Qt::AlignCenter);
    layout->addWidget(card, 1);
    setCentralWidget(content);
    for (auto* button : {add, first})
      connect(button, &QPushButton::clicked, this, [this] { addRule(); });
    add->setEnabled(false);
    empty->setEnabled(false);
  }

protected:
  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    if (text(event, "event") == "mappings" || text(event, "event") == "peer")
      status->setText("🟢 已连接");
    if (text(event, "event") == "mappingListener") {
      const auto port = QString::number(number(event, "local"));
      const auto state = flag(event, "listening") ? "监听中" : "监听失败";
      listenerStates.insert(port, state);
      for (auto* row : mappings->findItems(port, Qt::MatchExactly, 1))
        row->setText(4, state);
      return;
    }
    if (text(event, "event") != "mappings")
      return;
    mappings->clear();
    const auto names = event["names"].toObject();
    for (const auto value : event["items"].toArray()) {
      const auto rule = value.toArray();
      if (rule.size() < 3) continue;
      const int local = rule[0].toInt();
      const auto key = QString::number(local);
      const auto host = rule[1].toString(), port = QString::number(rule[2].toInt());
      auto name = names[key].toString();
      auto* row = new QTreeWidgetItem(mappings, {name.isEmpty() ? host + ":" + port : name,
                                                 key, host, port, listenerStates.value(key, "正在启用")});
      auto* remove = new QPushButton("移除");
      mappings->setItemWidget(row, 5, remove);
      connect(remove, &QPushButton::clicked, this, [this, local] {
        listenerStates.remove(QString::number(local));
        send({{"action", "removeMapping"}, {"local", local}});
      });
    }
    empty->setVisible(mappings->topLevelItemCount() == 0);
    empty->setEnabled(true);
    add->setEnabled(true);
  }

private:
  QTreeWidget* mappings;
  QMap<QString, QString> listenerStates;
  QPushButton* add;
  QWidget* empty;

  void addRule()
  {
    auto* dialog = new QDialog(this);
    dialog->setWindowTitle("添加映射规则");
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->setWindowModality(Qt::WindowModal);
    dialog->resize(496, 380);
    auto* layout = new QVBoxLayout(dialog);
    layout->setContentsMargins(20, 18, 20, 18);
    layout->addWidget(title("添加映射规则"));
    auto* card = new QWidget;
    card->setObjectName("card");
    auto* form = new QFormLayout(card);
    form->setRowWrapPolicy(QFormLayout::WrapLongRows);
    form->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);
    form->setVerticalSpacing(22);
    form->setContentsMargins(12, 20, 12, 20);
    auto* name = new QLineEdit;
    name->setPlaceholderText("名称");
    auto* local = new QLineEdit;
    auto* host = new QLineEdit("127.0.0.1");
    auto* port = new QLineEdit;
    for (auto* field : {local, port}) {
      field->setValidator(new QIntValidator(1, 65535, field));
      field->setPlaceholderText("请输入端口");
    }
    form->setLabelAlignment(Qt::AlignLeft | Qt::AlignVCenter);
    form->setFormAlignment(Qt::AlignVCenter);
    form->setHorizontalSpacing(18);
    form->addRow("名称", name);
    form->addRow("本地端口", local);
    form->addRow("目标地址", host);
    form->addRow("目标端口", port);
    layout->addWidget(card);
    auto* error = label();
    layout->addWidget(error);
    auto* buttons = new QDialogButtonBox;
    auto* save = buttons->addButton("保存后立即启用", QDialogButtonBox::AcceptRole);
    buttons->addButton("取消", QDialogButtonBox::RejectRole);
    layout->addWidget(buttons);
    save->setEnabled(false);
    for (auto* field : {name, local, host, port})
      connect(field, &QLineEdit::textChanged, dialog, [=] {
        const bool duplicate = !mappings->findItems(QString::number(local->text().toInt()), Qt::MatchExactly, 1).isEmpty();
        error->setText(duplicate ? "该本地端口已有映射。" : "");
        save->setEnabled(!duplicate && !name->text().trimmed().isEmpty() && !host->text().trimmed().isEmpty()
                         && local->hasAcceptableInput() && port->hasAcceptableInput());
      });
    connect(buttons, &QDialogButtonBox::accepted, dialog, [=] {
      send({{"action","addMapping"}, {"name",name->text().trimmed()}, {"local",local->text().toInt()},
            {"host",host->text().trimmed()}, {"port",port->text().toInt()}});
      dialog->accept();
    });
    connect(buttons, &QDialogButtonBox::rejected, dialog, &QDialog::reject);
    dialog->open();
    name->setFocus();
  }
};

class TerminalWindow : public SessionWindow
{
public:
  explicit TerminalWindow(const QString& device) : SessionWindow(device)
  {
    setWindowTitle("终端远控");
    resize(680, 480);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(20, 20, 20, 20);
    auto* header = new QHBoxLayout;
    header->setSpacing(12);
    header->addWidget(title(device));
    status->setContentsMargins(0, 5, 0, 5);
    header->addWidget(status, 1);
    create = new QPushButton("创建会话");
    create->setEnabled(false);
    header->addWidget(create);
    layout->addLayout(header);
    sessions = new QTreeWidget;
    sessions->setHeaderHidden(true);
    sessions->setRootIsDecorated(false);
    sessions->setColumnCount(2);
    sessions->header()->setStretchLastSection(false);
    sessions->header()->setSectionResizeMode(0, QHeaderView::Stretch);
    sessions->header()->setSectionResizeMode(1, QHeaderView::ResizeToContents);
    layout->addWidget(sessions, 1);
    setCentralWidget(content);
    connect(create, &QPushButton::clicked, this, [this] {
      send({{"action","terminalOpen"}, {"id",nextId++}});
    });
  }

protected:
  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    const auto type = text(event, "event");
    const int id = number(event, "id");
    if (type == "peer") {
      status->setText("🟢 已连接");
      create->setEnabled(true);
    } else if (type == "terminalOpened" && flag(event, "success")) {
      if (!screens.contains(id))
        addSession(id);
    } else if (type == "terminalOpened" || type == "terminalError") {
      status->setText(text(event, "text"));
    } else if (type == "terminalData") {
      if (auto* screen = screens.value(id))
        screen->append(QByteArray::fromBase64(text(event, "data").toLatin1()));
    } else if (type == "terminalClosed") {
      delete screens.take(id);
      delete rows.take(id);
      status->setText(QString("会话已结束 · 退出码 %1").arg(number(event, "code")));
    } else if (type == "message" && (flag(event, "retry") || text(event, "kind") == "error")) {
      create->setEnabled(false);
      qDeleteAll(screens);
      screens.clear();
      rows.clear();
      sessions->clear();
    }
  }

private:
  QPushButton* create;
  QTreeWidget* sessions;
  QMap<int, TerminalScreen*> screens;
  QMap<int, QTreeWidgetItem*> rows;
  int nextId = 1;

  void addSession(int id)
  {
    auto* screen = new TerminalScreen(this,
      [this, id](const QString& data) { send({{"action","terminalInput"},{"id",id},{"data",data}}); },
      [this, id](int rows, int cols) { send({{"action","terminalResize"},{"id",id},{"rows",rows},{"cols",cols}}); });
    screens.insert(id, screen);
    screen->setWindowTitle(QString("session%1").arg(id));
    auto* row = new QTreeWidgetItem;
    rows.insert(id, row);
    sessions->insertTopLevelItem(0, row);
    const auto date = QDateTime::currentDateTime().toString("yyyy-MM-dd HH:mm");
    row->setText(0, screen->windowTitle() + "\n" + date);
    row->setSizeHint(0, QSize(150, 56));
    auto* actions = new QWidget;
    auto* buttons = new QHBoxLayout(actions);
    buttons->setContentsMargins(0, 0, 8, 0);
    buttons->setSpacing(8);
    auto* open = new QPushButton("打开终端");
    buttons->addWidget(open, 0, Qt::AlignVCenter);
    connect(open, &QPushButton::clicked, screen, [screen] {
      screen->showNormal();
      screen->raise();
      screen->activateWindow();
    });
    auto* more = new QPushButton("···");
    more->setAccessibleName("会话操作");
    more->setStyleSheet("QPushButton::menu-indicator { image: none; width: 0px; }");
    auto* menu = new QMenu(more);
    more->setMenu(menu);
    buttons->addWidget(more, 0, Qt::AlignVCenter);
    sessions->setItemWidget(row, 1, actions);
    const auto buttonSize = open->sizeHint();
    open->setFixedSize(buttonSize);
    more->setFixedSize(buttonSize);
    menu->addAction("重命名", screen, [this, screen, id, date] {
      auto* dialog = new QInputDialog(this);
      dialog->setAttribute(Qt::WA_DeleteOnClose);
      dialog->setWindowTitle("重命名会话");
      dialog->setLabelText("名称");
      dialog->setTextValue(screen->windowTitle());
      connect(dialog, &QDialog::accepted, screen, [this, screen, id, date, dialog] {
        const auto name = dialog->textValue().trimmed();
        if (!name.isEmpty()) {
          screen->setWindowTitle(name);
          rows.value(id)->setText(0, name + "\n" + date);
        }
      });
      dialog->open();
    });
    menu->addAction("终止会话", this, [this, id] { send({{"action","terminalClose"},{"id",id}}); });
    screen->show();
  }
};

} // namespace

#ifdef Q_OS_WIN
bool activateControlWindow(const QString& controller, const QString& target)
{
  if (!activateSessionMessage || controller.size() != 64 || target.size() != 64)
    return false;
  ControlWindowLookup lookup{controlWindowProperty("m" + controller.left(23) + "_m" + target.left(23))};
  EnumWindows(findControlWindow, reinterpret_cast<LPARAM>(&lookup));
  if (!lookup.window)
    return false;

  // The foreground dashboard can grant the session process permission to take focus.
  DWORD process = 0;
  if (GetWindowThreadProcessId(lookup.window, &process))
    AllowSetForegroundWindow(process);
  return PostMessageW(lookup.window, activateSessionMessage, 0, 0);
}
#endif

int
runSessionWindow(const QString& mode, const QString& device, const QString& controlWindow)
{
#ifdef Q_OS_WIN
  _setmode(_fileno(stdin), _O_BINARY);
  _setmode(_fileno(stdout), _O_BINARY);
#else
  std::signal(SIGPIPE, SIG_IGN);
#endif
  SessionWindow* window;
  if (mode == "files")
    window = new FileWindow(device);
  else if (mode == "terminal")
    window = new TerminalWindow(device);
  else if (mode == "tunnel")
    window = new TunnelWindow(device);
  else if (mode == "control" || mode == "view")
    window = new RemoteWindow(device, mode == "view");
  else
    return 2;
  if (mode == "tunnel" || mode == "terminal") {
#ifdef Q_OS_WIN
    const bool dark = false;
#else
    const bool dark = qApp->palette().color(QPalette::Window).lightness() < 128;
#endif
    window->setStyleSheet(QString(R"(
      QMainWindow { background:%1; }
      QDialog { background:%2; }
      QWidget#card { background:%2; border:1px solid %3; border-radius:5px; }
      QTreeWidget { background:%2; alternate-background-color:%4; border:0; border-radius:0; }
      QTreeWidget::item { min-height:20px; }
      QHeaderView::section { background:%2; padding:4px 7px; border-bottom:1px solid %3; }
      QPushButton, QToolButton { min-height:19px; padding:1px 7px; border-radius:5px; }
      QComboBox, QLineEdit { min-height:20px; padding:1px 5px; }
      QSplitter::handle { background:transparent; }
    )").arg(dark ? "#252525" : "#f9fbfd", dark ? "#303030" : "#ffffff",
            dark ? "#484848" : "#dfdfdf", dark ? "#363636" : "#f5f5f5"));
  }
#ifdef Q_OS_WIN
  if (mode == "control" && !controlWindow.isEmpty()) {
    const auto property = controlWindowProperty(controlWindow);
    SetPropW(reinterpret_cast<HWND>(window->winId()), property.c_str(), reinterpret_cast<HANDLE>(1));
  }
#else
  Q_UNUSED(controlWindow);
#endif
  window->show();
#ifdef Q_OS_MACOS
  activateMeetDeskMacApp();
  window->activateWindow();
#endif
  return qApp->exec();
}
