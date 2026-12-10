#include "SessionWindowBase.h"
#include "QuickApps.h"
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
  if (!app.isEmpty() && app != "list") pendingApps.append(app);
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

class AppChoiceDelegate final : public QStyledItemDelegate {
public:
  using QStyledItemDelegate::QStyledItemDelegate;
  void paint(QPainter *painter, const QStyleOptionViewItem &option, const QModelIndex &index) const override {
    QStyleOptionViewItem row(option);
    initStyleOption(&row, index);
    painter->save();
    painter->setClipRect(row.rect);
    if (row.state & (QStyle::State_MouseOver | QStyle::State_HasFocus))
      painter->fillRect(row.rect, row.palette.highlight());

    const int left = row.rect.left() + 12;
    const int centerY = row.rect.top() + row.rect.height() / 2;
    const QRectF check(left, centerY - 8, 16, 16);
    const bool checked = row.checkState == Qt::Checked;
    painter->setRenderHint(QPainter::Antialiasing);
    painter->setPen(QPen(checked ? row.palette.link().color() : row.palette.placeholderText().color(), 1.25));
    painter->setBrush(checked ? row.palette.link() : row.palette.base());
    painter->drawRoundedRect(check, 3, 3);
    if (checked) {
      painter->setPen(QPen(row.palette.base().color(), 2, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
      painter->drawPolyline(QPolygonF{QPointF(left + 3.5, centerY), QPointF(left + 7, centerY + 3.5),
                                      QPointF(left + 13, centerY - 4)});
    }
    const QRect iconRect(left + 28, centerY - 16, 32, 32);
    row.icon.paint(painter, iconRect);
    const QRect label = row.rect.adjusted(iconRect.right() - row.rect.left() + 10, 0, -10, 0);
    painter->setPen(row.palette.text().color());
    painter->setFont(row.font);
    painter->drawText(label, Qt::AlignLeft | Qt::AlignVCenter,
                      row.fontMetrics.elidedText(row.text, Qt::ElideRight, label.width()));
    painter->restore();
  }
  bool editorEvent(QEvent *event, QAbstractItemModel *model, const QStyleOptionViewItem &option,
                   const QModelIndex &index) override {
    if (event->type() == QEvent::MouseButtonRelease
        && static_cast<QMouseEvent *>(event)->button() == Qt::LeftButton) {
      const bool checked = index.data(Qt::CheckStateRole).toInt() == Qt::Checked;
      return model->setData(index, checked ? Qt::Unchecked : Qt::Checked, Qt::CheckStateRole);
    }
    return QStyledItemDelegate::editorEvent(event, model, option, index);
  }
};

class AppPicker final : public SessionWindow {
public:
  AppPicker(const QString &name, const QString &key) : SessionWindow(name), key(key) {
    setWindowTitle("选择要添加的快速启动应用 · " + name);
    resize(500, 600);
    auto *page = new QWidget;
    setCentralWidget(page);
    auto *layout = new QVBoxLayout(page);
    layout->setContentsMargins(20, 18, 20, 18);
    searchField = new QLineEdit;
    searchField->setPlaceholderText("搜索应用");
    layout->addWidget(searchField);
    layout->addWidget(status);
    list = new QListWidget;
    list->setItemDelegate(new AppChoiceDelegate(list));
    list->setSelectionMode(QAbstractItemView::NoSelection);
    list->setIconSize(QSize(32, 32));
    layout->addWidget(list);
    auto *buttons = new QDialogButtonBox;
    save = buttons->addButton("添加", QDialogButtonBox::AcceptRole);
    save->setEnabled(false);
    buttons->addButton("取消", QDialogButtonBox::RejectRole);
    layout->addWidget(buttons);
    connect(searchField, &QLineEdit::textChanged, this, [this](const QString &query) {
      for (int i = 0; i < list->count(); ++i)
        list->item(i)->setHidden(!list->item(i)->text().contains(query.trimmed(), Qt::CaseInsensitive));
    });
    connect(list, &QListWidget::itemChanged, this, [this] {
      for (int i = 0; i < list->count(); ++i) {
        if (list->item(i)->checkState() == Qt::Checked) {
          save->setEnabled(true);
          return;
        }
      }
      save->setEnabled(false);
    });
    connect(buttons, &QDialogButtonBox::rejected, this, &QWidget::close);
    connect(save, &QPushButton::clicked, this, [this] {
      QJsonArray apps;
      for (int i = 0; i < list->count(); ++i) {
        auto *item = list->item(i);
        if (item->checkState() == Qt::Checked)
          apps.append(item->data(Qt::UserRole).toJsonObject());
      }
      if (QuickApps::saveEdit(this->key, {}, apps)) close();
      else status->setText("无法保存快速启动应用。");
    });
    searchField->setEnabled(false);
    timeout.setSingleShot(true);
    connect(&timeout, &QTimer::timeout, this, [this] { status->setText("主机未返回应用列表，请关闭后重试。"); });
  }
protected:
  void receive(const QJsonObject &event) override {
    const auto type = text(event, "event");
    if (type == "peer") {
      list->clear();
      save->setEnabled(false);
      searchField->setEnabled(false);
      if (!flag(event, "startMenu")) {
        status->setText("此主机当前无法提供应用目录。");
        return;
      }
      status->setText("正在读取主机应用…");
      timeout.start(20000);
      send({{"action", "startMenu"}, {"app", "list"}});
    } else if (type == "startMenu") {
      timeout.stop();
      const auto result = event["result"].toObject();
      if (!result["apps"].isArray()) {
        status->setText(result["error"].toString("无法读取主机应用列表。"));
        return;
      }
      QSet<QString> pinned;
      for (const auto entry : QuickApps::load(key))
        pinned.insert(text(entry.toObject(), "id"));
      list->clear();
      for (const auto entry : result["apps"].toArray()) {
        const auto app = entry.toObject();
        const auto id = text(app, "id");
        if (id.size() != 64 || text(app, "name").isEmpty() || pinned.contains(id)) continue;
        auto *item = new QListWidgetItem(QuickApps::icon(app), text(app, "name"), list);
        item->setData(Qt::UserRole, app);
        item->setSizeHint(QSize(0, 48));
        item->setCheckState(Qt::Unchecked);
        item->setHidden(!item->text().contains(searchField->text().trimmed(), Qt::CaseInsensitive));
      }
      status->setText(QString("共有 %1 个应用可选").arg(list->count()));
      save->setEnabled(false);
      searchField->setEnabled(true);
      searchField->setFocus();
    } else SessionWindow::receive(event);
  }
private:
  QString key;
  QLineEdit *searchField;
  QListWidget *list;
  QPushButton *save;
  QTimer timeout;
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
  const bool picking = mode == "control" && qEnvironmentVariable("MEETDESK_START_MENU") == "list";
  if (picking) window = new AppPicker(device, controlWindow);
  else if (mode == "files")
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
  if (!picking && mode == "control" && !controlWindow.isEmpty()) {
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
