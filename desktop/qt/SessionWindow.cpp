#include "SessionWindowBase.h"
#include "QuickAppDialog.h"
#include <QLocalSocket>
#include <QDialogButtonBox>
#include <QLineEdit>
#include <QListWidget>
#include <QStyledItemDelegate>
#include <QMouseEvent>
#include <QVBoxLayout>
#include "SessionWindow.h"
#include "ControlMenuIcons.h"
#include "SessionDiagnostics.h"

#include <QApplication>
#include <QByteArray>
#include <QCloseEvent>
#include <QColor>
#include <QCoreApplication>
#include <QDateTime>
#include <QDialog>
#include <QEvent>
#include <QFile>
#include <QIODevice>
#include <QIcon>
#include <QImage>
#include <QInputDialog>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLabel>
#include <QLatin1String>
#include <QMainWindow>
#include <QMessageBox>
#include <QObject>
#include <QPalette>
#include <QPushButton>
#include <QSize>
#include <QString>
#include <QStringList>
#include <QStringLiteral>
#include <QWidget>
#include <QtEndian>

#include <atomic>
#include <condition_variable>
#include <cstdio>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>
#include <utility>

#ifdef Q_OS_WIN
#include <qt_windows.h>
#include <fcntl.h>
#include <io.h>
#else
#include <csignal>
#endif

#ifdef Q_OS_MACOS
#include "MacSessionToolbar.h"
#endif

namespace meetdesk::session {
constexpr quint32 maximumPacket = 128 * 1024 * 1024;

#ifdef Q_OS_WIN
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
label(const QString& content)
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
  int display = -1;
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
      // The GUI dispatches all control events before the coalesced frame.
      // Never present an earlier session or monitor's queued frame after
      // dispatching the new peer or display selection.
      const auto kind = text(event, "event");
      const bool switched = kind == "display" && display != number(event, "index");
      if (switched) display = number(event, "index");
      if ((kind == "peer" || switched) && !inbox->latest.isNull())
        inbox->spare = std::exchange(inbox->latest, QImage{});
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

SessionWindow::SessionWindow(const QString& name)
  : device(name)
  , inbox(std::make_shared<Inbox>())
  , outbox(std::make_shared<Outbox>())
{
  setAttribute(Qt::WA_DeleteOnClose);
  status = label("正在连接…");
  status->setProperty("type", "status");
  status->setWordWrap(true);
  status->setContentsMargins(12, 5, 12, 5);
  const auto app = qEnvironmentVariable("MEETDESK_START_MENU");
  if (app.size() == 64) pendingApps.append(app);
  appTimeout.setSingleShot(true);
  connect(&appTimeout, &QTimer::timeout, this, [this] {
    pendingApps.clear();
    QMessageBox::warning(this, "快速启动", "主机未确认启动，请检查远程桌面。");
  });
  inbox->receiver = this;
  std::thread(readPackets, inbox).detach();
  std::thread(writeCommands, outbox).detach();
}

void SessionWindow::customEvent(QEvent* event)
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

SessionWindow::~SessionWindow()
{
  {
    std::lock_guard lock(inbox->mutex);
    inbox->receiver = nullptr;
  }
  std::lock_guard lock(outbox->mutex);
  outbox->stopped = true;
  outbox->wake.notify_one();
}

void SessionWindow::activateSession()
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
bool SessionWindow::nativeEvent(const QByteArray& type, void* message, qintptr* result)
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

void SessionWindow::send(const QJsonObject& command)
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

void SessionWindow::recordInputSample(qint64 elapsedMs)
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

void SessionWindow::closeEvent(QCloseEvent* event)
{
  send({ { "action", "close" } });
  event->accept();
}

void SessionWindow::recycleFrame(QImage image)
{
  if (image.isNull()) return;
  std::lock_guard lock(inbox->mutex);
  if (inbox->spare.isNull()) inbox->spare = std::move(image);
}

void SessionWindow::launchNextApp()
{
  if (!ready || pendingApps.isEmpty() || appTimeout.isActive()) return;
  if (!appCatalogSupported) {
    pendingApps.clear();
    QMessageBox::information(this, "快速启动", "此主机当前无法启动应用。");
    return;
  }
  const auto app = pendingApps.takeFirst();
  appTimeout.start(20000);
  send({{"action", "startMenu"}, {"app", app}});
}

void SessionWindow::receive(const QJsonObject& event)
{
  const auto type = text(event, "event");
  if (type == "activate") {
    activateSession();
    const auto app = text(event, "app");
    if (!app.isEmpty()) pendingApps.append(app);
    launchNextApp();
  } else if (type == "startMenu" && appTimeout.isActive()) {
    appTimeout.stop();
    const auto result = event["result"].toObject();
    if (!flag(result, "launched"))
      QMessageBox::warning(this, "快速启动", result["error"].toString("主机未能启动此应用。"));
    launchNextApp();
  } else if (type == "peer" || type == "mappings") {
    ready = true;
    status->setText("已连接");
    if (type == "peer") {
      appCatalogSupported = flag(event, "startMenu");
      launchNextApp();
    }
  } else if (type == "message") {
    const auto kind = text(event, "kind");
    auto detail = text(event, "text");
    if (kind == "error" && detail == "RustDesk could not load a GStreamer component needed for screen capture ({pipewiresrc})") {
      detail = "被控端无法加载 Wayland 屏幕采集插件 pipewiresrc。请检查 GStreamer 插件，重启被控端后重新连接。"
               "\nUbuntu / Debian：gstreamer1.0-pipewire\nFedora：pipewire-gstreamer\nArch Linux：gst-plugin-pipewire";
    }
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

// The device page owns the picker. This session only forwards the catalog
// over the private socket and closes as soon as the reply is delivered.
class CatalogSession final : public SessionWindow {
public:
  CatalogSession(const QString &name, const QString &token) : SessionWindow(name) {
    connect(&socket, &QLocalSocket::disconnected, qApp, &QApplication::quit);
    connect(&socket, &QLocalSocket::errorOccurred, qApp, &QApplication::quit);
    connect(this, &QObject::destroyed, qApp, &QApplication::quit);
    socket.connectToServer(QuickApps::catalogSocket(token));
    QTimer::singleShot(30000, this, [] { qApp->quit(); });
  }
protected:
  void receive(const QJsonObject &event) override {
    const auto type = text(event, "event");
    if (type == "peer") {
      if (flag(event, "startMenu")) send({{"action", "startMenu"}, {"app", "list"}});
      else finish({{"error", "此主机当前无法提供应用目录。"}});
    } else if (type == "startMenu") {
      finish(event["result"].toObject());
    } else if (type == "message" && (text(event, "kind") == "error" || flag(event, "retry"))) {
      finish({{"error", text(event, "text")}});
    } else if (type == "windowsSessions") {
      SessionWindow::receive(event);
    }
  }
private:
  void finish(const QJsonObject &reply) {
    socket.write(QJsonDocument(reply).toJson(QJsonDocument::Compact) + '\n');
    socket.disconnectFromServer();
  }
  QLocalSocket socket;
};

} // namespace meetdesk::session

using namespace meetdesk::session;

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
  const auto menu = qEnvironmentVariable("MEETDESK_START_MENU");
  if (mode == "control" && menu.startsWith("list:")) {
    new CatalogSession(device, menu.mid(5));
    return qApp->exec();
  }
  if (mode == "files")
    window = createFileWindow(device);
  else if (mode == "terminal")
    window = createTerminalWindow(device);
  else if (mode == "tunnel")
    window = createTunnelWindow(device);
  else if (mode == "control" || mode == "view")
    window = createRemoteWindow(device, mode == "view");
  else
    return 2;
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
