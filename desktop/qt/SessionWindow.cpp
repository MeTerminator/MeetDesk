#include "SessionWindow.h"

#ifdef Q_OS_MACOS
#include "MacSessionToolbar.h"
#endif

#include <QActionGroup>
#include <QApplication>
#include <QCloseEvent>
#include <QComboBox>
#include <QCursor>
#include <QDateTime>
#include <QElapsedTimer>
#include <QFileInfo>
#include <QFileIconProvider>
#include <QFormLayout>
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
#include <QSpinBox>
#include <QSplitter>
#include <QStyle>
#include <QTimer>
#include <QToolButton>
#include <QTreeWidget>
#include <QVBoxLayout>
#include <QWidgetAction>
#include <QtEndian>
#include <array>
#include <condition_variable>
#include <cstdio>
#include <functional>
#include <memory>
#include <deque>
#include <mutex>
#include <thread>

#ifdef Q_OS_WIN
#include <fcntl.h>
#include <io.h>
#else
#include <csignal>
#endif

namespace {

constexpr quint32 maximumPacket = 128 * 1024 * 1024;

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

struct Inbox
{
  std::mutex mutex;
  std::deque<QJsonObject> events;
  QImage latest;
  bool closed = false;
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
  bool stopped = false;
};

void
writeCommands(const std::shared_ptr<Outbox>& outbox)
{
  while (true) {
    QByteArray line;
    {
      std::unique_lock lock(outbox->mutex);
      outbox->wake.wait(lock, [&] { return outbox->stopped || !outbox->commands.empty(); });
      if (outbox->commands.empty())
        return;
      line = std::move(outbox->commands.front().line);
      outbox->commands.pop_front();
    }
    if (std::fwrite(line.constData(), 1, line.size(), stdout) != static_cast<size_t>(line.size()) ||
        std::fflush(stdout) != 0)
      return;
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
    } else if (type == 'V' && size > 9) {
      uchar dimensions[8];
      if (std::fread(dimensions, 1, sizeof(dimensions), stdin) != sizeof(dimensions))
        break;
      const auto w = qFromLittleEndian<quint32>(dimensions);
      const auto h = qFromLittleEndian<quint32>(dimensions + 4);
      if (!w || !h || w > 16384 || h > 16384 || quint64(w) * h * 4 != size - 9)
        break;
      QImage frame(w, h, QImage::Format_RGB32);
      if (frame.isNull() || std::fread(frame.bits(), 1, size - 9, stdin) != size - 9)
        break;
      std::lock_guard lock(inbox->mutex);
      inbox->latest = std::move(frame);
    } else {
      break;
    }
  }
  std::lock_guard lock(inbox->mutex);
  inbox->closed = true;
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
    std::thread(readPackets, inbox).detach();
    std::thread(writeCommands, outbox).detach();
    auto* timer = new QTimer(this);
    timer->setTimerType(Qt::PreciseTimer);
    connect(timer, &QTimer::timeout, this, [this] {
      std::deque<QJsonObject> events;
      QImage frame;
      bool closed;
      {
        std::lock_guard lock(inbox->mutex);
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
    });
    timer->start(16);
  }

  ~SessionWindow() override
  {
    std::lock_guard lock(outbox->mutex);
    outbox->stopped = true;
    outbox->wake.notify_one();
  }

protected:
  const QString device;
  QLabel* status;
  bool ready = false;

  void send(const QJsonObject& command)
  {
    const bool moving = text(command, "action") == "mouse" && number(command, "mask") == 0;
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

  void closeEvent(QCloseEvent* event) override
  {
    send({ { "action", "close" } });
    event->accept();
  }

  virtual void showFrame(QImage) {}

  virtual void receive(const QJsonObject& event)
  {
    const auto type = text(event, "event");
    if (type == "peer" || type == "mappings") {
      ready = true;
      status->setText("已连接");
    } else if (type == "message") {
      const auto kind = text(event, "kind");
      const auto detail = text(event, "text");
      status->setText(detail);
      if (kind == "error" || kind == "meetdesk-virtual-display-error" || flag(event, "retry")) {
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
    setFocusPolicy(view ? Qt::NoFocus : Qt::StrongFocus);
    setMouseTracking(!view);
    setAttribute(Qt::WA_InputMethodEnabled, !view);
    setAttribute(Qt::WA_OpaquePaintEvent);
    setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Expanding);
  }

  QImage frame;
  QRect remote;
  double remoteScale = 1.0;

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
    painter.fillRect(rect(), QColor("#0b1420"));
    if (frame.isNull()) {
      painter.setPen(QColor("#c3d3e3"));
      painter.drawText(rect(), Qt::AlignCenter, "等待远程画面…");
    } else {
      painter.setRenderHint(QPainter::SmoothPixmapTransform);
      painter.drawImage(area(), frame);
    }
    if (!stats.isEmpty()) {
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
      event->accept();
      return true;
    }
    if (!viewOnly && event->type() == QEvent::KeyPress) {
      auto* key = static_cast<QKeyEvent*>(event);
      if (key->key() == Qt::Key_Tab || key->key() == Qt::Key_Backtab) {
        keyPressEvent(key);
        return true;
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

  void focusOutEvent(QFocusEvent* event) override
  {
    for (const auto& key : pressed)
      send({ { "action", "key" }, { "key", key }, { "down", false }, { "mods", QJsonObject() } });
    pressed.clear();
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
  std::function<void(QJsonObject)> send;
  QSet<QString> pressed;
  QSet<int> buttons;
  QPoint last;

  QRect area() const
  {
    if (sizing == Sizing::Stretch || frame.isNull())
      return rect();
    const auto size = sizing == Sizing::Actual
      ? (QSizeF(frame.size()) / devicePixelRatioF()).toSize().expandedTo(QSize(1, 1))
      : frame.size().scaled(this->size(), Qt::KeepAspectRatio);
    return QRect(QPoint((width() - size.width()) / 2, (height() - size.height()) / 2), size);
  }

  void key(QKeyEvent* event, bool down)
  {
    if (viewOnly || frame.isNull())
      return;
    const auto name = keyName(event->key());
    if (name.isEmpty()) {
      if (down && !event->text().isEmpty())
        send({ { "action", "text" }, { "text", event->text() } });
      return;
    }
    if (!down && event->isAutoRepeat())
      return;
    if (down)
      pressed.insert(name);
    else
      pressed.remove(name);
    send(
      { { "action", "key" }, { "key", name }, { "down", down }, { "mods", modifiers(event->modifiers()) } });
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
    const int inputWidth = qMax(1, qRound(remote.width() / remoteScale));
    const int inputHeight = qMax(1, qRound(remote.height() / remoteScale));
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
    send({ { "action", "mouse" },
           { "mask", mask },
           { "x", point.x() },
           { "y", point.y() },
           { "mods", modifiers(mods) } });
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
    displayMenu = controls->addMenu("显示屏");
    displayMenu->menuAction()->setProperty("symbol", "display");
    displayMenu->setEnabled(false);
    displayChoices = new QActionGroup(this);
    if (!viewOnly) {
      displaySeparator = displayMenu->addSeparator();
      resolution = displayMenu->addMenu("远端分辨率");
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
      auto* otherScales = displayMenu->addMenu("其他缩放");
      scaleChoices.append(otherScales->menuAction());
      for (int percent : { 225, 250, 300, 350, 400, 450, 500 })
        addScale(otherScales, percent);
      refreshScale();
    }
    nextDisplay = controls->addAction("切换下一个屏幕", this, [this] {
      selectDisplay((currentDisplay + 1) % displayChoices->actions().size());
    });
    nextDisplay->setProperty("symbol", "rectangle.on.rectangle");
    nextDisplay->setEnabled(false);
    controls->addSeparator();
    buildQualityMenu(controls);
    buildWindowMenu(controls);
    buildSoundMenu(controls);

    if (!viewOnly) {
      buildControlMenus(controls);
      virtualDisplay = new QAction("添加虚拟显示屏", this);
      virtualDisplay->setEnabled(false);
      connect(virtualDisplay, &QAction::triggered, this, [this] {
        virtualDisplay->setEnabled(false);
        send({ { "action", "virtualDisplay" }, { "index", nextVirtual }, { "enabled", true } });
        QTimer::singleShot(30000, this, [this] { updateVirtualDisplay(); });
      });
    }
    auto* stats = section(controls, "更多", "command")->addAction("显示网络状态");
    stats->setCheckable(true);
    connect(stats, &QAction::toggled, this, [this](bool enabled) {
      showStats = enabled;
      refreshStats();
    });
    controls->addSeparator();
    fullscreen = controls->addAction("进入全屏幕", this, [this] {
      isFullScreen() ? showNormal() : showFullScreen();
    });
    fullscreen->setProperty("symbol", "arrow.up.left.and.arrow.down.right");
    controls->addSeparator();
    auto* disconnect = controls->addAction("退出远控", this, &QWidget::close);
    disconnect->setProperty("symbol", "rectangle.portrait.and.arrow.right");
    disconnect->setProperty("destructive", true);

#ifndef Q_OS_MACOS
    layout->addWidget(buildQtHeader(controls));
#endif
    layout->addWidget(status);
    screen = new Screen(viewOnly, [this](QJsonObject action) { send(action); });
    layout->addWidget(screen, 1);
    setCentralWidget(content);
#ifdef Q_OS_MACOS
    toolbar = std::make_unique<MacSessionToolbar>(*this, device, *displayMenu, *controls, virtualDisplay, voice);
#endif

    auto* timer = new QTimer(this);
    connect(timer, &QTimer::timeout, this, [this] { refreshStats(); });
    timer->start(1000);
  }

protected:
  void showFrame(QImage image) override
  {
    if (!clock.isValid())
      clock.start();
    status->hide();
    screen->frame = std::move(image);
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
      if (embeddedCursor && !viewOnly)
        screen->setCursor(Qt::BlankCursor);
    } else if (type == "displays") {
      for (auto* choice : displayChoices->actions())
        delete choice;
      const auto items = event["items"].toArray();
      displayDpi.clear();
      for (const auto value : items)
        displayDpi.append(number(value.toObject(), "dpiScale"));
      if (currentDisplay >= 0 && currentDisplay < items.size()) {
        const auto geometry = items.at(currentDisplay).toObject();
        if (geometry.contains("scale") && number(geometry, "width") > 0 && number(geometry, "height") > 0) {
          screen->setRemoteGeometry(geometry);
          refreshResolution();
        }
      }
      for (int i = 0; i < items.size(); ++i) {
        const auto name = text(items.at(i).toObject(), "name").trimmed();
        auto caption = QString("显示屏 %1").arg(i + 1);
        if (!name.isEmpty() && name != caption)
          caption += " (" + name + ')';
        auto* choice = new QAction(caption, displayChoices);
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
      path = flag(event, "direct") ? "直连" : "中继";
      path += secured ? " · 加密" : "";
#ifdef Q_OS_MACOS
      toolbar->setConnection(path, secured);
#else
      connection->setText(path);
#endif
    } else if (type == "quality") {
      quality = event;
      refreshVideoMode();
      refreshStats();
    } else if (type == "peer") {
      isWindows = text(event, "platform") == "Windows";
      refreshScale();
      updateVirtualDisplay();
    } else if (type == "virtualDisplay") {
      nextVirtual = event["index"].toInt(-1);
      updateVirtualDisplay();
    } else if (type == "options") {
      volume = number(event, "volume");
#ifdef Q_OS_MACOS
      const QSignalBlocker guard(volumeSlider);
      volumeSlider->setValue(volume);
#endif
      setBitrateLabel(number(event, "targetMbps"));
      setFrameRateLabel(number(event, "targetFps"));
      setEncoding(text(event, "quality"));
      hdrRequested = flag(event, "hdrRequested");
      trueColorRequested = flag(event, "trueColorRequested");
      refreshVideoMode();
      if (clipboard)
        clipboard->setChecked(flag(event, "clipboard"));
    } else if (type == "clipboard" && clipboard) {
      clipboard->setChecked(flag(event, "enabled"));
    } else if (type == "permission" && clipboard && text(event, "name") == "clipboard") {
      clipboard->setEnabled(flag(event, "enabled"));
    } else if (type == "cursor" && !viewOnly) {
      QPixmap pixmap;
      if (pixmap.loadFromData(QByteArray::fromBase64(text(event, "png").toLatin1()), "PNG")) {
        if (cursors.size() >= 32)
          cursors.clear();
        const QCursor cursor(pixmap, number(event, "x"), number(event, "y"));
        cursors.insert(text(event, "id"), cursor);
        if (!embeddedCursor)
          screen->setCursor(cursor);
      }
    } else if (type == "cursorId" && !viewOnly && !embeddedCursor) {
      screen->setCursor(cursors.value(text(event, "id"), QCursor(Qt::ArrowCursor)));
    } else if (type == "voice" && voice) {
      voice->setChecked(flag(event, "active"));
    } else if (type == "message" && text(event, "kind") != "success") {
      status->show();
    }
  }

  void changeEvent(QEvent* event) override
  {
    SessionWindow::changeEvent(event);
    if (event->type() == QEvent::WindowStateChange && fullscreen)
      fullscreen->setText(isFullScreen() ? "退出全屏幕" : "进入全屏幕");
  }

private:
  const bool viewOnly;
  Screen* screen;
  QMenu* displayMenu;
  QActionGroup* displayChoices;
  QAction* displaySeparator = nullptr;
  QAction* nextDisplay;
  QAction* virtualDisplay = nullptr;
  QAction* voice = nullptr;
  QAction* clipboard = nullptr;
  QAction* fullscreen = nullptr;
  QAction* scaleSeparator = nullptr;
  QAction* customBitrate = nullptr;
  QMenu* resolution = nullptr;
  QMenu* bitrateMenu;
  QMenu* frameRateMenu;
  QMenu* encodingMenu;
  QAction* moonlightKernel = nullptr;
  QAction* rustdeskKernel = nullptr;
  QAction* hdr = nullptr;
  QAction* trueColor;
  QAction* regularColor;
  QList<QAction*> scaleChoices;
  QList<int> displayDpi;
#ifdef Q_OS_MACOS
  std::unique_ptr<MacSessionToolbar> toolbar;
  QSlider* bitrateSlider;
  QSlider* volumeSlider;
#else
  QToolButton* displayButton;
  QLabel* connection;
  QLabel* elapsed;
#endif
  QElapsedTimer clock;
  QHash<QString, QCursor> cursors;
  QJsonObject quality;
  QString path;
  bool embeddedCursor = false;
  bool isWindows = false;
  int nextVirtual = -1;
  bool showStats = false;
  bool hdrRequested = false;
  bool trueColorRequested = false;
  int volume = 100;
  int currentDisplay = 0;
  int targetBitrate = 0;

  static QMenu* section(QMenu* parent, const QString& name, const char* symbol)
  {
    auto* menu = parent->addMenu(name);
    menu->menuAction()->setProperty("symbol", symbol);
    return menu;
  }

  void buildQualityMenu(QMenu* controls)
  {
    auto* quality = section(controls, "画质", "photo");
    bitrateMenu = quality->addMenu("码率");
    bitrateMenu->addAction("自动", this, [this] { setBitrate(0); })->setData(0);
    for (int mbps : { 30, 14, 8 }) {
      auto* preset = bitrateMenu->addAction(QString("%1 Mbps").arg(mbps), this, [this, mbps] {
        setBitrate(mbps);
      });
      preset->setData(mbps);
    }
    for (auto* preset : bitrateMenu->actions())
      preset->setCheckable(true);
    bitrateMenu->addSeparator();
#ifdef Q_OS_MACOS
    auto* custom = bitrateMenu->addMenu("自定义");
    customBitrate = custom->menuAction();
    bitrateSlider = addSlider(custom, "码率", " Mbps", 1, 100, 20);
    custom->addAction("应用自定义码率", this, [this] { setBitrate(bitrateSlider->value()); });
    connect(bitrateSlider, &QSlider::valueChanged, this, [this](int mbps) { setBitrate(mbps); });
#else
    customBitrate = bitrateMenu->addAction("自定义…", this, [this] {
      bool accepted = false;
      const int mbps = QInputDialog::getInt(this, "串流码率", "目标码率 (Mbps)",
                                           targetBitrate > 0 ? targetBitrate : 20, 1, 100, 1, &accepted);
      if (accepted)
        setBitrate(mbps);
    });
#endif
    customBitrate->setCheckable(true);
    encodingMenu = quality->addMenu("编码预设");
    const std::array<std::pair<const char*, const char*>, 3> levels{
      { { "均衡", "balanced" }, { "清晰优先", "best" }, { "流畅优先", "low" } }
    };
    for (const auto& level : levels) {
      auto* item = encodingMenu->addAction(QString::fromUtf8(level.first), this, [this, mode = level.second] {
        send({ { "action", "quality" }, { "quality", QLatin1String(mode) } });
        setBitrateLabel(0);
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
    frameRateMenu = quality->addMenu("帧率");
    for (int fps : { 144, 120, 90, 60, 30 }) {
      auto* rate = frameRateMenu->addAction(QString("%1 帧").arg(fps), this, [this, fps] {
        send({ { "action", "frameRate" }, { "fps", fps } });
        setFrameRateLabel(fps);
      });
      rate->setCheckable(true);
      rate->setData(fps);
    }
    quality->addSeparator();
    auto* colors = quality->addMenu("色彩");
    const auto selectColor = [this](bool enabled) {
      trueColorRequested = enabled;
      send({ { "action", "color" }, { "trueColor", enabled } });
      refreshVideoMode();
    };
    trueColor = colors->addAction("真彩（4:4:4）", this, [selectColor] { selectColor(true); });
    regularColor = colors->addAction("常规色彩（4:2:0）", this, [selectColor] { selectColor(false); });
    trueColor->setCheckable(true);
    regularColor->setCheckable(true);
    if (!viewOnly) {
      hdr = quality->addAction("HDR", this, [this] {
        hdrRequested = !hdrRequested;
        send({ { "action", "hdr" }, { "enabled", hdrRequested } });
        refreshVideoMode();
      });
      hdr->setCheckable(true);
      auto* kernel = quality->addMenu("远控内核");
      moonlightKernel = kernel->addAction("Moonlight", this, [this] { selectKernel(true); });
      rustdeskKernel = kernel->addAction("RustDesk", this, [this] { selectKernel(false); });
      moonlightKernel->setCheckable(true);
      rustdeskKernel->setCheckable(true);
    }
    refreshVideoMode();
  }

  void buildWindowMenu(QMenu* controls)
  {
    auto* menu = section(controls, "窗口", "macwindow");
    auto* sizing = new QActionGroup(menu);
    const auto addMode = [this, menu, sizing](const QString& name, Screen::Sizing mode) {
      auto* action = menu->addAction(name, this, [this, mode] {
        screen->sizing = mode;
        screen->update();
      });
      action->setCheckable(true);
      action->setChecked(mode == Screen::Sizing::Fit);
      sizing->addAction(action);
    };
    addMode("自适应", Screen::Sizing::Fit);
    addMode("实际大小 1:1", Screen::Sizing::Actual);
    addMode("铺满画面", Screen::Sizing::Stretch);
#ifdef Q_OS_MACOS
    menu->addSeparator();
    auto* opacity = addSlider(menu->addMenu("不透明度"), "不透明度", "%", 30, 100, 100);
    connect(opacity, &QSlider::valueChanged, this, [this](int percent) {
      setWindowOpacity(percent / 100.0);
    });
#endif
  }

  void buildSoundMenu(QMenu* controls)
  {
    auto* sound = section(controls, "声音", "speaker.wave.2");
#ifdef Q_OS_MACOS
    volumeSlider = addSlider(sound, "音量", "%", 0, 100, volume);
    connect(volumeSlider, &QSlider::valueChanged, this, [this](int percent) { setVolume(percent); });
#else
    sound->addAction("调节音量…", this, [this] {
      auto* dialog = new QInputDialog(this);
      dialog->setAttribute(Qt::WA_DeleteOnClose);
      dialog->setWindowTitle("远程音量");
      dialog->setLabelText("音量 (%)");
      dialog->setInputMode(QInputDialog::IntInput);
      dialog->setIntRange(0, 100);
      dialog->setIntValue(volume);
      connect(dialog, &QDialog::accepted, this, [this, dialog] { setVolume(dialog->intValue()); });
      dialog->open();
    });
#endif
    sound->addAction("切换远程静音", this, [this] { toggle("disable-audio"); });
  }

  void buildControlMenus(QMenu* controls)
  {
    auto* security = section(controls, "安全", "lock.shield");
    security->addAction("锁定远程桌面", this, [this] { send({ { "action", "lock" } }); });
    security->addAction("发送 Ctrl+Alt+Del", this, [this] { send({ { "action", "ctrlAltDel" } }); });
    security->addAction("切换远端输入阻止", this, [this] { toggle("block-input"); });

    auto* devices = section(controls, "外设", "cable.connector");
    clipboard = devices->addAction("共享剪贴板", this, [this] { toggle("disable-clipboard"); });
    clipboard->setCheckable(true);
    voice = devices->addAction("语音通话");
    voice->setCheckable(true);
    connect(voice, &QAction::triggered, this, [this](bool enabled) {
      send({ { "action", "voice" }, { "enabled", enabled } });
    });

    auto* tools = section(controls, "工具", "shippingbox");
    tools->addAction("文件传输", this, [this] { send({ { "action", "openTool" }, { "tool", "files" } }); });
    tools->addAction(
      "端口映射", this, [this] { send({ { "action", "openTool" }, { "tool", "tunnel" } }); });
  }

#ifdef Q_OS_MACOS
  static QSlider* addSlider(QMenu* menu, const QString& caption, const QString& unit,
                            int minimum, int maximum, int value)
  {
    auto* action = new QWidgetAction(menu);
    action->setText(caption);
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
    bar->setContentsMargins(14, 8, 14, 8);
    bar->addWidget(title(device));
    displayButton = new QToolButton;
    displayButton->setText(displayMenu->title());
    displayButton->setMenu(displayMenu);
    displayButton->setPopupMode(QToolButton::InstantPopup);
    displayButton->setEnabled(false);
    bar->addWidget(displayButton);
    if (virtualDisplay) {
      auto* add = new QPushButton("＋");
      add->setToolTip(virtualDisplay->text());
      add->setEnabled(virtualDisplay->isEnabled());
      connect(add, &QPushButton::clicked, virtualDisplay, &QAction::trigger);
      connect(virtualDisplay, &QAction::changed, add, [this, add] {
        add->setEnabled(virtualDisplay->isEnabled());
      });
      bar->addWidget(add);
    }
    connection = label("连接中");
    bar->addWidget(connection);
    elapsed = label("00:00:00");
    bar->addWidget(elapsed);
    bar->addStretch();
    auto* control = new QToolButton;
    control->setText(controls->title());
    control->setMenu(controls);
    control->setPopupMode(QToolButton::InstantPopup);
    bar->addWidget(control);
    return header;
  }
#endif

  void selectDisplay(int index)
  {
    refreshDisplay();
    send({ { "action", "display" }, { "index", index } });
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
    displayMenu->setEnabled(!choices.isEmpty());
    refreshResolution();
    refreshScale();
#ifdef Q_OS_MACOS
    toolbar->setDisplay(name, !choices.isEmpty());
#else
    displayButton->setText(name);
    displayButton->setEnabled(!choices.isEmpty());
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

  void selectKernel(bool moonlight)
  {
    send({ { "action", "kernel" }, { "moonlight", moonlight } });
    refreshVideoMode();
  }

  void refreshVideoMode()
  {
    const bool usingMoonlight = text(quality, "kernel") == "moonlight";
    const bool usingTrueColor = flag(quality, "trueColor");
    trueColor->setChecked(usingTrueColor);
    regularColor->setChecked(!usingTrueColor);
    trueColor->setText(trueColorRequested && !usingTrueColor ? "真彩（已请求）" : "真彩（4:4:4）");
    if (hdr) {
      const bool usingHdr = flag(quality, "hdr");
      hdr->setChecked(usingHdr);
      hdr->setText(hdrRequested && !usingHdr ? "HDR（已请求）" : "HDR");
      moonlightKernel->setChecked(usingMoonlight);
      rustdeskKernel->setChecked(!usingMoonlight);
    }
  }

  void updateVirtualDisplay()
  {
    if (virtualDisplay)
      virtualDisplay->setEnabled(isWindows && nextVirtual >= 0);
  }

  void toggle(const QString& option) { send({ { "action", "toggle" }, { "option", option } }); }

  void setVolume(int percent)
  {
    volume = percent;
    send({ { "action", "volume" }, { "percent", percent } });
  }

  void setBitrateLabel(int mbps)
  {
    targetBitrate = mbps;
    bitrateMenu->setTitle(mbps == 0 ? QStringLiteral("码率 · 自动") : QString("码率 · %1 Mbps").arg(mbps));
    for (auto* preset : bitrateMenu->actions()) {
      if (preset->isCheckable() && preset != customBitrate)
        preset->setChecked(preset->data().toInt() == mbps);
    }
    customBitrate->setChecked(mbps > 0 && mbps != 8 && mbps != 14 && mbps != 30);
#ifdef Q_OS_MACOS
    if (mbps > 0) {
      const QSignalBlocker guard(bitrateSlider);
      bitrateSlider->setValue(mbps);
    }
#endif
  }

  void setFrameRateLabel(int fps)
  {
    frameRateMenu->setTitle(QString("帧率 · %1 fps").arg(fps));
    for (auto* rate : frameRateMenu->actions())
      rate->setChecked(rate->data().toInt() == fps);
  }

  void setBitrate(int mbps)
  {
    send({ { "action", "bitrate" }, { "mbps", mbps } });
    setBitrateLabel(mbps);
    setEncoding(mbps == 0 ? QStringLiteral("balanced") : QStringLiteral("custom"));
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
    screen->stats.clear();
    if (showStats) {
      const auto kernel = text(quality, "kernel") == "moonlight" ? "Moonlight" : "RustDesk";
      screen->stats = QString("%1  %2\n%3 fps · %4 ms\n%5")
                        .arg(kernel, path)
                        .arg(number(quality, "fps"))
                        .arg(number(quality, "delay"))
                        .arg(text(quality, "speed"));
      const auto stream = text(quality, "stream").split(' ', Qt::SkipEmptyParts);
      if (stream.size() == 5 && text(quality, "kernel") == "moonlight")
        screen->stats += QString("\n串流 %1 fps · %2 Mbps · %3 ms").arg(stream[0], stream[1], stream[2]);
    }
    screen->update();
  }
};

class FolderPane : public QWidget
{
public:
  using List = std::function<void(const QString&)>;
  using Create = std::function<void(const QString&)>;

  FolderPane(const QString& caption, List list, Create create)
    : request(std::move(list))
  {
    setObjectName("card");
    auto* outer = new QVBoxLayout(this);
    outer->setContentsMargins(12, 10, 12, 10);
    outer->addWidget(title(caption));
    auto* bar = new QHBoxLayout;
    back = new QPushButton("后退");
    up = new QPushButton("上级");
    auto* refresh = new QPushButton("刷新");
    auto* newFolder = new QPushButton("新建文件夹");
    for (auto* button : { back, up, refresh, newFolder })
      bar->addWidget(button);
    bar->addStretch();
    outer->addLayout(bar);

    locations = new QComboBox;
    locations->setEditable(true);
    locations->setInsertPolicy(QComboBox::NoInsert);
    locations->setAccessibleName(caption + "路径");
    locations->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
    outer->addWidget(locations);
    tree = new QTreeWidget;
    tree->setHeaderLabels({ "名称", "修改日期", "类型", "大小" });
    tree->setRootIsDecorated(false);
    tree->setAlternatingRowColors(true);
    tree->setUniformRowHeights(true);
    tree->setSelectionMode(QAbstractItemView::ExtendedSelection);
    tree->header()->setSectionResizeMode(0, QHeaderView::Stretch);
    for (int i = 1; i < 4; ++i)
      tree->header()->setSectionResizeMode(i, QHeaderView::ResizeToContents);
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
    locations->setEditText(folder);
    back->setEnabled(!history.isEmpty());
    up->setEnabled(!folder.isEmpty() && folder != "/");
    tree->clear();
    QFileIconProvider icons;
    for (const auto item : entries) {
      const auto entry = item.toObject();
      const auto name = text(entry, "name");
      const bool directory = flag(entry, "directory");
      const auto modified = entry["modified"].toInteger();
      const auto date = modified > 0
                          ? QDateTime::fromSecsSinceEpoch(modified).toLocalTime().toString("yyyy-MM-dd HH:mm")
                          : QString();
      const auto size = directory ? QString() : QLocale().formattedDataSize(entry["size"].toInteger());
      const auto suffix = QFileInfo(name).suffix();
      auto* row = new QTreeWidgetItem(tree, { name, date, directory ? "文件夹" : suffix, size });
      row->setIcon(0, icons.icon(directory ? QFileIconProvider::Folder : QFileIconProvider::File));
      row->setData(0, Qt::UserRole, name);
      row->setData(0, Qt::UserRole + 1, directory);
      row->setData(0, Qt::UserRole + 2, flag(entry, "drive"));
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
      QPixmap pixmap;
      pixmap.loadFromData(QByteArray::fromBase64(text(value, "icon").toLatin1()), "PNG");
      locations->addItem(QIcon(pixmap), name, location);
    }
    locations->setEditText(path);
  }

private:
  List request;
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

class FileWindow : public SessionWindow
{
public:
  explicit FileWindow(const QString& device)
    : SessionWindow(device)
  {
    setWindowTitle("文件传输 · " + device);
    resize(1130, 760);
    setMinimumSize(790, 540);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(18, 14, 18, 18);

    auto* actions = new QHBoxLayout;
    actions->addStretch();
    upload = new QPushButton("发送到远端  →");
    download = new QPushButton("←  接收到本机");
    upload->setProperty("kind", "primary");
    actions->addWidget(upload);
    actions->addWidget(download);
    actions->addStretch();
    layout->addLayout(actions);
    layout->addWidget(status);

    auto* vertical = new QSplitter(Qt::Vertical);
    auto* panes = new QSplitter(Qt::Horizontal);
    local = buildPane("本机", false);
#ifdef Q_OS_WIN
    local->windows = true;
#endif
    remote = buildPane("远端 · " + device, true);
    panes->addWidget(local);
    panes->addWidget(remote);
    panes->setSizes({ 450, 450 });
    panes->setChildrenCollapsible(false);
    vertical->addWidget(panes);

    auto* transfers = new QWidget;
    transfers->setObjectName("card");
    auto* transferLayout = new QVBoxLayout(transfers);
    auto* transferBar = new QHBoxLayout;
    transferBar->addWidget(title("传输列表"));
    transferBar->addStretch();
    auto* resume = new QPushButton("继续所选");
    auto* cancel = new QPushButton("取消所选");
    auto* clear = new QPushButton("清除已结束");
    for (auto* button : { resume, cancel, clear })
      transferBar->addWidget(button);
    transferLayout->addLayout(transferBar);
    queue = new QTreeWidget;
    queue->setHeaderLabels({ "名称", "状态", "已传输", "发送路径", "接收路径" });
    queue->setRootIsDecorated(false);
    queue->setAlternatingRowColors(true);
    queue->setSelectionMode(QAbstractItemView::ExtendedSelection);
    queue->header()->setSectionResizeMode(QHeaderView::Stretch);
    transferLayout->addWidget(queue, 1);
    vertical->addWidget(transfers);
    vertical->setSizes({ 420, 240 });
    vertical->setChildrenCollapsible(false);
    layout->addWidget(vertical, 1);
    setCentralWidget(content);

    connect(local->tree, &QTreeWidget::itemSelectionChanged, this, [this] { updateActions(); });
    connect(remote->tree, &QTreeWidget::itemSelectionChanged, this, [this] { updateActions(); });
    setupDeletion(local, false);
    setupDeletion(remote, true);
    connect(upload, &QPushButton::clicked, this, [this] { transfer(false); });
    connect(download, &QPushButton::clicked, this, [this] { transfer(true); });
    connect(cancel, &QPushButton::clicked, this, [this] {
      for (auto* row : queue->selectedItems()) {
        if (row->text(1) == "已完成" || row->text(1) == "已取消" || row->text(1) == "失败")
          continue;
        send({ { "action", "cancel" }, { "id", row->data(0, Qt::UserRole).toInt() } });
        row->setText(1, "已取消");
      }
    });
    connect(resume, &QPushButton::clicked, this, [this] {
      for (auto* row : queue->selectedItems()) {
        if (row->text(1) == "等待继续") {
          send({ { "action", "resume" },
                 { "id", row->data(0, Qt::UserRole).toInt() },
                 { "remote", row->data(0, Qt::UserRole + 1).toBool() } });
          row->setText(1, "正在传输");
        }
      }
    });
    connect(clear, &QPushButton::clicked, this, [this] {
      for (auto it = jobs.begin(); it != jobs.end();) {
        auto* row = it.value();
        if (row->text(1) == "已完成" || row->text(1) == "失败" || row->text(1) == "已取消") {
          delete row;
          it = jobs.erase(it);
        } else {
          ++it;
        }
      }
    });
    updateActions();
  }

protected:
  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    const auto type = text(event, "event");
    auto* pane = flag(event, "remote") ? remote : local;
    if (type == "peer") {
      remote->windows = text(event, "platform") == "Windows";
      requestFolder(true, remote->path);
    } else if (type == "folder") {
      pane->showFolder(text(event, "path"), event["entries"].toArray());
      updateActions();
    } else if (type == "fileError") {
      pane->fail();
      status->setText("无法打开文件夹 · " + text(event, "text"));
    } else if (type == "locations") {
      pane->setLocations(event["items"].toArray());
    } else if (type == "options") {
      setWindowTitle("文件传输 · " + text(event, "local") + " ↔ " + device);
    } else if (type == "job") {
      updateJob(event);
    } else if (type == "jobSize") {
      if (auto* row = jobs.value(number(event, "id"))) {
        row->setData(2, Qt::UserRole, event["size"].toInteger());
        row->setData(2, Qt::UserRole + 1, number(event, "files"));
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
      addRow(id, incoming, source, target)->setText(1, "等待继续");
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
  FolderPane* local;
  FolderPane* remote;
  QPushButton* upload;
  QPushButton* download;
  QTreeWidget* queue;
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
      name,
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
      addRow(id, incoming, source, target);
      send({ { "action", "transfer" },
             { "id", id },
             { "remote", incoming },
             { "path", source },
             { "to", target } });
    }
  }

  QTreeWidgetItem* addRow(int id, bool incoming, const QString& source, const QString& target)
  {
    auto name = source;
    if ((incoming ? remote : local)->windows)
      name.replace('\\', '/');
    auto* row = new QTreeWidgetItem(queue, { QFileInfo(name).fileName(), "正在传输", {}, source, target });
    row->setData(0, Qt::UserRole, id);
    row->setData(0, Qt::UserRole + 1, incoming);
    row->setToolTip(3, source);
    row->setToolTip(4, target);
    jobs.insert(id, row);
    return row;
  }

  void updateJob(const QJsonObject& event)
  {
    const int id = number(event, "id");
    const auto state = text(event, "state");
    if (auto removal = removals.find(id); removal != removals.end()) {
      if (state == "error") {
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
      else
        status->setText(text(event, "text"));
      return;
    }
    if (auto* row = jobs.value(id); row && row->text(1) != "已取消") {
      if (state == "done") {
        const int count = row->data(2, Qt::UserRole + 1).toInt();
        const int file = number(event, "file");
        if (file >= 0 && file < count - 1)
          return;
        row->setText(1, "已完成");
        const bool incoming = row->data(0, Qt::UserRole + 1).toBool();
        requestFolder(!incoming, (incoming ? local : remote)->path);
      } else if (state == "error") {
        row->setText(1, "失败");
        row->setToolTip(1, text(event, "text"));
      } else {
        row->setText(1, "正在传输");
        const auto sent = QLocale().formattedDataSize(event["bytes"].toVariant().toLongLong());
        const auto size = row->data(2, Qt::UserRole).toLongLong();
        row->setText(2, size > 0 ? sent + " / " + QLocale().formattedDataSize(size) : sent);
      }
    }
  }
};

class TunnelWindow : public SessionWindow
{
public:
  explicit TunnelWindow(const QString& device)
    : SessionWindow(device)
  {
    setWindowTitle("端口映射 · " + device);
    resize(690, 430);
    setMinimumSize(520, 350);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(20, 18, 20, 18);
    layout->addWidget(title("端口映射"));
    layout->addWidget(label(device));
    layout->addWidget(status);
    auto* form = new QFormLayout;
    auto* local = new QSpinBox;
    local->setRange(1, 65535);
    local->setValue(8080);
    auto* host = new QLineEdit("127.0.0.1");
    auto* port = new QSpinBox;
    port->setRange(1, 65535);
    port->setValue(8080);
    form->addRow("本地端口", local);
    form->addRow("远端主机", host);
    form->addRow("远端端口", port);
    layout->addLayout(form);
    auto* buttons = new QHBoxLayout;
    buttons->addStretch();
    add = new QPushButton("添加映射");
    add->setProperty("kind", "primary");
    add->setEnabled(false);
    remove = new QPushButton("移除所选");
    remove->setEnabled(false);
    buttons->addWidget(add);
    buttons->addWidget(remove);
    layout->addLayout(buttons);
    mappings = new QTreeWidget;
    mappings->setRootIsDecorated(false);
    mappings->setHeaderLabels({ "本地端口", "远端主机", "远端端口" });
    mappings->header()->setSectionResizeMode(QHeaderView::Stretch);
    layout->addWidget(mappings, 1);
    setCentralWidget(content);

    connect(add, &QPushButton::clicked, this, [=] {
      const auto name = host->text().trimmed();
      if (name.isEmpty()) {
        status->setText("请输入远端主机。");
      } else if (!mappings->findItems(QString::number(local->value()), Qt::MatchExactly).isEmpty()) {
        status->setText("该本地端口已有映射。");
      } else {
        send({ { "action", "addMapping" },
               { "local", local->value() },
               { "host", name },
               { "port", port->value() } });
      }
    });
    connect(remove, &QPushButton::clicked, this, [this] {
      if (const auto* row = mappings->currentItem())
        send({ { "action", "removeMapping" }, { "local", row->text(0).toInt() } });
    });
    connect(mappings, &QTreeWidget::currentItemChanged, this, [this] {
      remove->setEnabled(mappings->currentItem() != nullptr);
    });
  }

protected:
  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    if (text(event, "event") != "mappings")
      return;
    status->setText("本地监听地址 127.0.0.1");
    mappings->clear();
    for (const auto value : event["items"].toArray()) {
      const auto row = value.toArray();
      if (row.size() == 3)
        new QTreeWidgetItem(
          mappings, { QString::number(row[0].toInt()), row[1].toString(), QString::number(row[2].toInt()) });
    }
    add->setEnabled(true);
  }

private:
  QPushButton* add;
  QPushButton* remove;
  QTreeWidget* mappings;
};

} // namespace

int
runSessionWindow(const QString& mode, const QString& device)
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
  else if (mode == "tunnel")
    window = new TunnelWindow(device);
  else if (mode == "control" || mode == "view")
    window = new RemoteWindow(device, mode == "view");
  else
    return 2;
  window->show();
  return qApp->exec();
}
