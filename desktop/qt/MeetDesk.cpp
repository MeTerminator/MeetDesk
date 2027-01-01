#include "SessionDiagnostics.h"
#include "SessionWindow.h"
#include "NetworkPreferences.h"
#include "KeyboardPage.h"
#include <QComboBox>
#include "ControlMenuIcons.h"
#include "ClientLock.h"
#include "ElidedLabel.h"
#include "Wallpaper.h"
#include "WirelessDisplay.h"
#include "QuickAppManager.h"
#include <QEnterEvent>

#include <QBuffer>
#include <QCryptographicHash>
#include <QFutureWatcher>
#include <QImageReader>
#include <QtConcurrentRun>

#ifdef __APPLE__
#include "MacSessionToolbar.h"
#include "MacHostPermissions.h"
#endif
#if defined(__APPLE__) || defined(_WIN32)
#include <QLocalServer>
#include <QLocalSocket>
#include <QLockFile>
#include <QThread>
#endif

#include <QApplication>
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
#include "DesktopStartup.h"
#include <QMenuBar>
#include <QSystemTrayIcon>
#endif
#include <QCheckBox>
#include <QCloseEvent>
#include <QDialog>
#include <QDesktopServices>
#include <QDialogButtonBox>
#include <QFile>
#include <QFormLayout>
#include <QGridLayout>
#include <QGroupBox>
#include <QHeaderView>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QMainWindow>
#include <QPainter>
#include <QGraphicsBlurEffect>
#include <QGraphicsPixmapItem>
#include <QGraphicsScene>
#include <QVariantAnimation>
#include <QPainterPath>
#include <QPixmap>
#include <QPointer>
#include <QStyle>
#include <QStyleHints>
#include <QStyledItemDelegate>
#include <QMap>
#include <QMenu>
#include <QMessageBox>
#include <QProcess>
#include <QProgressBar>
#include <QPushButton>
#include <QScrollArea>
#include <QSignalBlocker>
#include <QSettings>
#include <QSplitter>
#include <QStackedWidget>
#include <QTimer>
#include <QTabBar>
#include <QTabWidget>
#include <QScreen>
#include <QSysInfo>
#include <cstdio>
#include <QTreeWidget>
#include <QToolButton>
#include <QToolTip>
#include <array>
#include <utility>

namespace {

struct Mode {
    const char *id;
    const char *title;
    const char *symbol;
    const char *description;
};

constexpr size_t sessionModeCount = 5;
constexpr std::array<Mode, sessionModeCount + 2> modes{{
    {"control", "进入桌面", "display", "使用键盘和鼠标控制远端桌面"},
    {"files", "文件传输", "folder", "浏览本机和远端目录，发送或接收文件"},
    {"view", "观看模式", "watch_20", "仅观看远端画面"},
    {"terminal", "终端", "terminal", "在远端设备上运行命令"},
    {"tunnel", "端口映射", "point.3.connected.trianglepath.dotted", "通过本机端口访问远端服务"},
    {"restart", "重启", "restart_20", "重新启动远端设备"},
    {"shutdown", "关机", "power_20", "关闭远端设备"},
}};

const QStringList groups{"电脑", "手机和平板", "电视", "其他设备"};

QString value(const QJsonObject &object, const char *key)
{
    return object.value(QLatin1String(key)).toString();
}

bool flag(const QJsonObject &object, const char *key)
{
    return object.value(QLatin1String(key)).toBool();
}

QString platformOS(const QString &platform)
{
    return platform.endsWith("-headless") ? platform.chopped(9) : platform;
}

int platformGroup(const QString &id)
{
    const auto platform = platformOS(id);
    if (platform == "windows" || platform == "macos" || platform == "darwin" || platform == "linux")
        return 0;
    if (platform == "android" || platform == "ios")
        return 1;
    if (platform == "tvos")
        return 2;
    return 3;
}

QString platformName(const QString &platform)
{
    const QMap<QString, QString> names{{"windows", "Windows"}, {"macos", "macOS"}, {"darwin", "macOS"},
                                      {"linux", "Linux"}, {"android", "Android"}, {"ios", "iOS"}, {"tvos", "tvOS"}};
    const auto os = platformOS(platform);
    return names.value(os, os) + (os == platform ? QString() : QStringLiteral(" Headless"));
}

QString status(const QJsonObject &device)
{
    return flag(device, "online") ? QStringLiteral("在线") : QStringLiteral("离线");
}

class DeviceDirectory final : public QTreeWidget {
protected:
    void drawRow(QPainter *painter, const QStyleOptionViewItem &option,
                 const QModelIndex &index) const override
    {
        if (index.parent().isValid()) {
            const auto card = option.rect.adjusted(indentation(), 3, -2, -3);
            painter->save();
            painter->setRenderHint(QPainter::Antialiasing);
            const auto &colors = option.palette;
            painter->setPen(colors.color(QPalette::AlternateBase).lightness() < 128
                            ? colors.color(QPalette::Mid) : colors.color(QPalette::Highlight));
            painter->setBrush(selectionModel()->isRowSelected(index.row(), index.parent())
                              ? colors.highlight() : colors.alternateBase());
            painter->drawRoundedRect(card, 9, 9);
            // Qt also paints a selection in the tree indentation, outside the card.
            QPainterPath outline;
            outline.addRoundedRect(card, 9, 9);
            painter->setClipPath(outline, Qt::IntersectClip);
            QTreeWidget::drawRow(painter, option, index);
            painter->restore();
            return;
        }
        QTreeWidget::drawRow(painter, option, index);
    }
};

class DirectoryNameDelegate final : public QStyledItemDelegate {
public:
    using QStyledItemDelegate::QStyledItemDelegate;

    void paint(QPainter *painter, const QStyleOptionViewItem &option,
               const QModelIndex &index) const override
    {
        painter->save();
        const auto &colors = option.palette;
        auto bounds = option.rect.adjusted(6, 0, -6, 0);
        const auto name = index.data().toString();
        if (!index.parent().isValid()) {
            auto font = option.font;
            font.setBold(true);
            painter->setFont(font);
            painter->setPen(colors.color(QPalette::Text));
            painter->drawText(bounds, Qt::AlignVCenter | Qt::AlignLeft, name);
            bounds.setLeft(bounds.left() + QFontMetrics(font).horizontalAdvance(name) + 6);
            painter->setFont(option.font);
            painter->setPen(colors.color(QPalette::PlaceholderText));
            painter->drawText(bounds, Qt::AlignVCenter | Qt::AlignLeft,
                              QString::number(index.model()->rowCount(index)));
        } else {
            const auto icon = index.data(Qt::DecorationRole).value<QIcon>();
            icon.paint(painter, QRect(bounds.left(), bounds.center().y() - 15, 30, 30));
            bounds.adjust(40, 0, 0, 0);
            painter->setFont(option.font);
            painter->setPen(colors.color(QPalette::Text));
            painter->drawText(bounds.adjusted(0, 0, 0, -16), Qt::AlignVCenter | Qt::AlignLeft,
                              option.fontMetrics.elidedText(name, Qt::ElideRight, bounds.width()));
            auto font = option.font;
            font.setPixelSize(11);
            painter->setFont(font);
            painter->setPen(colors.color(QPalette::PlaceholderText));
            painter->drawText(bounds.adjusted(0, 21, 0, 0), Qt::AlignVCenter | Qt::AlignLeft,
                              index.siblingAtColumn(1).data().toString());
        }
        painter->restore();
    }
};

QLabel *plainLabel(const QString &text = {})
{
    auto *label = new QLabel(text);
    label->setTextFormat(Qt::PlainText);
    return label;
}

QLabel *heading(const QString &text, int points)
{
    auto *label = plainLabel(text);
    QFont font = label->font();
    font.setPointSize(points);
    font.setBold(true);
    label->setFont(font);
    return label;
}

void setMargins(QLayout *layout)
{
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(12);
}

// Both groups use the buttons' native size hints, including translated text and display scaling.
class ToolLayout final : public QLayout {
public:
    explicit ToolLayout(bool fillRow = false) : fillRow(fillRow) {
        setContentsMargins(0, 0, 0, 0);
        setSpacing(8);
    }
    ~ToolLayout() override { while (!items.isEmpty()) delete takeAt(0); }

    void addItem(QLayoutItem *item) override { items.append(item); invalidate(); }
    int count() const override { return items.size(); }
    QLayoutItem *itemAt(int index) const override { return items.value(index); }
    QLayoutItem *takeAt(int index) override {
        return index >= 0 && index < count() ? items.takeAt(index) : nullptr;
    }
    QSize minimumSize() const override {
        QSize cell(0, 0);
        for (auto *item : items)
            if (!item->isEmpty()) cell = cell.expandedTo(item->sizeHint());
        return cell;
    }
    QSize sizeHint() const override { return minimumSize(); }
    bool hasHeightForWidth() const override { return true; }
    int heightForWidth(int width) const override { return arrange(QRect(0, 0, width, 0), false); }
    void setGeometry(const QRect &bounds) override {
        QLayout::setGeometry(bounds);
        arrange(bounds, true);
    }

private:
    int arrange(const QRect &bounds, bool place) const {
        const QSize cell = minimumSize();
        if (cell.isEmpty()) return 0;
        const int fitting = qBound(1, (bounds.width() + spacing()) / (cell.width() + spacing()), count());
        // Distribute a wrapped tool strip evenly across its rows.
        const int rowsNeeded = (count() + fitting - 1) / fitting;
        const int columns = fillRow ? (count() + rowsNeeded - 1) / rowsNeeded : fitting;
        const int cellWidth = fillRow ? (bounds.width() - (columns - 1) * spacing()) / columns : cell.width();
        int visible = 0;
        for (auto *item : items) {
            if (item->isEmpty()) continue;
            if (place) {
                const int x = bounds.x() + (visible % columns) * (cellWidth + spacing());
                const int y = bounds.y() + (visible / columns) * (cell.height() + spacing());
                item->setGeometry(QRect(x, y, cellWidth, cell.height()));
            }
            ++visible;
        }
        const int rows = (visible + columns - 1) / columns;
        return rows * cell.height() + qMax(0, rows - 1) * spacing();
    }
    QList<QLayoutItem *> items;
    const bool fillRow;
};

class AppShortcut final : public QToolButton {
public:
    AppShortcut() {
        setObjectName("quickTile");
        setFixedSize(106, 84);
        setIconSize(QSize(42, 42));
        setToolButtonStyle(Qt::ToolButtonTextUnderIcon);
        setAutoRaise(true);
        setCursor(Qt::PointingHandCursor);
    }
};

class DeviceNavigationDelegate final : public QStyledItemDelegate {
public:
    using QStyledItemDelegate::QStyledItemDelegate;

    void paint(QPainter *painter, const QStyleOptionViewItem &option, const QModelIndex &index) const override
    {
        QStyledItemDelegate::paint(painter, option, index);
        const auto online = index.data(Qt::UserRole + 1);
        if (!online.isValid()) return;
        painter->save();
        painter->setRenderHint(QPainter::Antialiasing);
        painter->setPen(Qt::NoPen);
        painter->setBrush(online.toBool() ? QColor("#36c46a") : option.palette.color(QPalette::PlaceholderText));
        const QRect dot(option.rect.left() + 21, option.rect.center().y() - 3, 6, 6);
        painter->drawEllipse(QStyle::visualRect(option.direction, option.rect, dot));
        painter->restore();
    }
};

class DevicePageScroll final : public QScrollArea {
protected:
    void resizeEvent(QResizeEvent *event) override
    {
        QScrollArea::resizeEvent(event);
        if (auto *page = widget()) {
            const int inset = qBound(16, (viewport()->width() - 440) / 6, 40);
            page->layout()->setContentsMargins(inset, 30, inset, 24);
        }
    }
};

class DeviceCover final : public QPushButton {
public:
    DeviceCover()
    {
        setObjectName("deviceCover");
        setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
        hover.setStartValue(0.0);
        hover.setEndValue(1.0);
        hover.setDuration(200);
        hover.setEasingCurve(QEasingCurve::InOutCubic);
        connect(&hover, &QVariantAnimation::valueChanged, this, [this] { update(); });
    }

    void setHostStatus(bool online, bool headless)
    {
        const QString label = !online ? QStringLiteral("主机已离线")
            : headless ? QStringLiteral("无头模式") : QString::fromUtf8(modes[0].title);
        if (text() == label) return;
        setText(label);
        setAccessibleName(label);
        const QString description = online && !headless ? QString::fromUtf8(modes[0].description) : label;
        setToolTip(description);
        setAccessibleDescription(description);
        setCursor(online && !headless ? Qt::PointingHandCursor : Qt::ArrowCursor);
    }

    bool missingWallpaper() const { return cover.isNull(); }

    void setWallpaper(const QPixmap &image)
    {
        cover = image;
        blurred = {};
        update();
    }

protected:
    void enterEvent(QEnterEvent *event) override
    {
        QPushButton::enterEvent(event);
        animate(true);
    }

    void leaveEvent(QEvent *event) override
    {
        QPushButton::leaveEvent(event);
        animate(false);
    }

    void resizeEvent(QResizeEvent *event) override
    {
        QPushButton::resizeEvent(event);
        blurred = {};
    }

    void paintEvent(QPaintEvent *) override
    {
        const qreal t = isEnabled() ? hover.currentValue().toReal() : 0;
        QPainter painter(this);
        painter.setRenderHint(QPainter::Antialiasing);
        painter.setRenderHint(QPainter::SmoothPixmapTransform);
        QPainterPath clip;
        clip.addRoundedRect(rect().adjusted(0, 0, 0, 5), 5, 5);
        painter.setClipPath(clip);
        painter.fillRect(rect(), QColor("#142b3e"));
        const auto &image = cover.isNull() ? fallback : cover;
        if (!image.isNull()) {
            QSize srcSize = size().scaled(image.size(), Qt::KeepAspectRatio);
            QRectF crop{QPointF(), QSizeF(srcSize)};
            crop.moveCenter(QRectF(image.rect()).center());
            const QSizeF enlarged = QSizeF(size()) * (1.0 + 0.10 * t);
            QRectF target(QPointF(), enlarged);
            target.moveCenter(QRectF(rect()).center());
            painter.drawPixmap(target, image, crop);
            if (t > 0) {
                if (blurred.isNull()) blurred = blurPreview(image, crop);
                painter.setOpacity(t);
                painter.drawPixmap(target, blurred, QRectF(blurred.rect()));
                painter.setOpacity(1);
            }
        }
        QLinearGradient shade(0, 0, 0, height());
        shade.setColorAt(0, QColor(9, 21, 34, 12));
        shade.setColorAt(1, QColor(9, 21, 34, 138));
        painter.fillRect(rect(), shade);
        QFont caption = font();
        caption.setPixelSize(17);
        caption.setWeight(QFont::DemiBold);
        painter.setFont(caption);
        painter.setPen(isEnabled() ? Qt::white : Qt::lightGray);
        painter.translate(width() / 2.0, height() - 36 - 9 * t);
        painter.scale(1 + 0.12 * t, 1 + 0.12 * t);
        const QFontMetricsF metrics(caption);
        const qreal gap = 14 + 5 * t;
        const qreal textWidth = metrics.horizontalAdvance(text());
        const qreal arrowWidth = isEnabled() ? gap + metrics.horizontalAdvance("→") : 0;
        const qreal start = -(textWidth + arrowWidth) / 2;
        const qreal baseline = (metrics.ascent() - metrics.descent()) / 2;
        painter.drawText(QPointF(start, baseline), text());
        if (isEnabled())
            painter.drawText(QPointF(start + textWidth + gap, baseline), QStringLiteral("→"));
        if (hasFocus() && testAttribute(Qt::WA_KeyboardFocusChange)) {
            painter.setBrush(Qt::NoBrush);
            painter.drawRoundedRect(QRectF(start - 8, -16, -2 * start + 16, 32), 5, 5);
        }
    }

private:
    void animate(bool entering)
    {
        hover.setDirection(entering ? QAbstractAnimation::Forward : QAbstractAnimation::Backward);
        if (hover.state() != QAbstractAnimation::Running &&
            hover.currentTime() != (entering ? hover.duration() : 0)) hover.start();
    }

    QPixmap blurPreview(const QPixmap &image, const QRectF &crop) const
    {
        const auto extent = size().scaled(400, 200, Qt::KeepAspectRatio);
        QPixmap preview(extent);
        preview.fill(Qt::transparent);
        QPainter sample(&preview);
        sample.setRenderHint(QPainter::SmoothPixmapTransform);
        sample.drawPixmap(QRectF(preview.rect()), image, crop);
        sample.end();
        QGraphicsScene scene;
        auto *layer = scene.addPixmap(preview);
        auto *effect = new QGraphicsBlurEffect;
        effect->setBlurRadius(10);
        layer->setGraphicsEffect(effect);
        QPixmap result(extent);
        result.fill(Qt::transparent);
        QPainter output(&result);
        scene.render(&output, QRectF(result.rect()), QRectF(preview.rect()));
        return result;
    }

    QVariantAnimation hover;
    const QPixmap fallback{":/artwork/desktop-cover.jpg"};
    QPixmap cover;
    QPixmap blurred;
};

class DesktopWindow final : public QMainWindow {
public:
    explicit DesktopWindow(const QStringList &arguments)
    {
        setWindowTitle("MeetDesk");
        resize(920, 680);
        setMinimumSize(600, 360);

        pages = new QStackedWidget;
        setCentralWidget(pages);
        buildLogin();
        buildWorkspace();
        lockPage = new ClientLock::Page;
        pages->addWidget(lockPage);
        auto *loading = plainLabel("正在连接 MeetDesk…");
        loading->setAlignment(Qt::AlignCenter);
        pages->addWidget(loading);
        connect(lockPage->unlock, &QPushButton::clicked, this, [this] {
            if (!locked()) return;
            cancelAutoLogin();
            askLockPassword(this, account().isEmpty() ? ClientLock::Mode::Login : ClientLock::Mode::Unlock);
        });
        connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this, [this] {
            applyMeetDeskStyle();
            if (locked()) return;
            updateShortcutIcon();
            rebuildDevices(value(account(), "deviceId"));
            for (auto *button : directoryDetails) button->setEnabled(!busy);
        }, Qt::QueuedConnection);

        connect(&core, &QProcess::started, this, [this] { request({{"action", "refresh"}}); });
        connect(&core, &QProcess::readyReadStandardOutput, this, [this] { receive(); });
        connect(&core, &QProcess::errorOccurred, this, [this](QProcess::ProcessError error) {
            if (error == QProcess::FailedToStart) {
                if (closing)
                    close();
                else
                    disconnected("无法启动 MeetDesk 核心：" + core.errorString());
            }
        });
        connect(&core, &QProcess::finished, this, [this](int, QProcess::ExitStatus) {
            receive();
            if (closing) {
                close();
                return;
            }
            const auto details = QString::fromUtf8(core.readAllStandardError()).trimmed();
            disconnected(details.isEmpty() ? QStringLiteral("MeetDesk 核心已退出。请重新打开应用。") : details);
        });
        powerToast->hide();
        powerToast->setTextFormat(Qt::PlainText);
        powerToast->setWordWrap(true);
        powerToast->setAttribute(Qt::WA_TransparentForMouseEvents);
        powerToast->setStyleSheet("background: #25394d; color: white; border: 1px solid #496780; border-radius: 9px; padding: 10px 16px;");
        powerToastTimer.setSingleShot(true);
        connect(&powerToastTimer, &QTimer::timeout, powerToast, &QWidget::hide);
        connect(&poll, &QTimer::timeout, this, [this] { refreshPresence(); });
        autoLoginTimer.setSingleShot(true);
        connect(&autoLoginTimer, &QTimer::timeout, this, [this] { startLogin(true); });
        wallpaperTimer.setInterval(60000);
        connect(&wallpaperTimer, &QTimer::timeout, this, [this] { checkLocalWallpaper(); });
        connect(&wallpaperJob, &QFutureWatcher<QByteArray>::finished, this, [this] {
            const auto jpeg = wallpaperJob.result();
            if (closing || locked() || jpeg.isEmpty() || wallpaperAccount != account()) return;
            const auto id = value(account(), "deviceId");
            if (wallpaperHash(jpeg) != value(device(id), "wallpaperVersion"))
                wallpaperRequest(id, jpeg.toBase64());
        });

#ifdef Q_OS_WIN
        const auto program = QStringLiteral("/meetdesk-core.exe");
#else
        const auto program = QStringLiteral("/meetdesk-core");
#endif
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
        auto *menu = new QMenu(this);
        menu->addAction("打开 MeetDesk", this, &DesktopWindow::showDesktop);
        menu->addAction(lockAction);
        auto *quit = menu->addAction("退出 MeetDesk", this, &DesktopWindow::quitDesktop);
        quitActions.append(quit);
#ifdef Q_OS_MACOS
        // Keep a native Quit action available even when the Dock window is hidden.
        auto *appMenu = menuBar()->addMenu("MeetDesk");
        auto *macQuit = appMenu->addAction("退出 MeetDesk", this, &DesktopWindow::quitDesktop);
        macQuit->setMenuRole(QAction::QuitRole);
        quitActions.append(macQuit);
        QTimer::singleShot(0, this, [this] {
            installMeetDeskMacReopenHandler([this] { showDesktop(); });
        });
        observeMeetDeskMacWake(this, [this] {
            if (!account().isEmpty()) {
                wakePending = true;
                fastRefreshes = 10;
                poll.start(1000);
            } else if (autoLoginTimer.isActive()) {
                autoLoginTimer.start(1000);
            }
        });
#endif
        quit->setMenuRole(QAction::NoRole);
        auto *tray = new QSystemTrayIcon(QIcon(":/icons/MeetDesk.png"), this);
        tray->setToolTip("MeetDesk");
#ifdef Q_OS_WIN
        tray->setContextMenu(menu);
#endif
        connect(tray, &QSystemTrayIcon::activated, this, [this, menu](QSystemTrayIcon::ActivationReason reason) {
#ifdef Q_OS_MACOS
            if (reason == QSystemTrayIcon::Context) menu->popup(QCursor::pos());
#endif
            if (reason == QSystemTrayIcon::Trigger || reason == QSystemTrayIcon::DoubleClick)
                showDesktop();
        });
        tray->show();
        qApp->setQuitOnLastWindowClosed(false);
#endif
        qApp->installEventFilter(this);
        core.start(QCoreApplication::applicationDirPath() + program, arguments);
        render();
    }

    void showDesktop()
    {
        if (closing) return;
        setWindowState(windowState() & ~Qt::WindowMinimized);
        show();
#ifdef Q_OS_MACOS
        activateMeetDeskMacApp();
#endif
        auto *target = QApplication::activeModalWidget();
        if (!target) target = this;
        target->raise();
        target->activateWindow();
    }

    void quitDesktop()
    {
        if (quitBlocked()) return;
        quitRequested = true;
        close();
    }

protected:
    bool eventFilter(QObject *object, QEvent *event) override
    {
        if (object == qApp && event->type() == QEvent::Quit) {
            if (quitBlocked()) return true;
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
            quitRequested = true;
            if (core.state() != QProcess::NotRunning) {
                quitDesktop();
                return true;
            }
#endif
        }
        return QMainWindow::eventFilter(object, event);
    }

    void closeEvent(QCloseEvent *event) override
    {
        wirelessDisplay->hide();
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
        if (!quitRequested && !qApp->isSavingSession()
#ifdef Q_OS_WIN
            && QSystemTrayIcon::isSystemTrayAvailable()
#endif
        ) {
            hide();
            event->ignore();
            return;
        }
#endif
        if (quitBlocked()) {
            event->ignore();
            return;
        }
        if (core.state() == QProcess::NotRunning) {
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
            QTimer::singleShot(0, qApp, &QCoreApplication::quit);
#endif
            event->accept();
            return;
        }
        event->ignore();
        if (closing)
            return;
        closing = true;
        quitRequested = true;
        poll.stop();
        autoLoginTimer.stop();
        centralWidget()->setEnabled(false);
        core.write("{\"action\":\"shutdown\"}\n");
        core.closeWriteChannel();
        QTimer::singleShot(20000, &core, [this] {
            if (core.state() != QProcess::NotRunning)
                core.kill();
        });
    }

private:
    QJsonObject account() const { return state.value("account").toObject(); }
    QJsonArray devices() const { return state.value("devices").toArray(); }
    QJsonObject clientLock() const { return state.value("clientLock").toObject(); }
    bool locked() const { return flag(clientLock(), "locked"); }
    bool quitBlocked() const
    {
        // Closing the application preserves the lock. Only wait for an in-flight
        // lock request to persist its marker before allowing a normal quit.
        return pendingAction == "lockClient" && core.state() == QProcess::Running && !qApp->isSavingSession();
    }

    void dismissPanels()
    {
        QToolTip::hideText();
        powerToastTimer.stop();
        powerToast->hide();
        for (auto *menu : findChildren<QMenu *>()) menu->hide();
        // Dialogs can have their own modal children and nested event loops.
        QList<QPointer<QDialog>> dialogs;
        for (auto *dialog : findChildren<QDialog *>()) dialogs.prepend(dialog);
        for (auto &dialog : dialogs)
            if (dialog && dialog->isVisible()) dialog->reject();
    }

    void askLockPassword(QWidget *parent, ClientLock::Mode mode)
    {
        if (lockPrompt || clientLock().isEmpty() || closing) return;
        lockPrompt = new ClientLock::Prompt(parent, mode);
        lockPrompt->submit = [this, mode](const QString &secret, const QString &old) {
            if (mode == ClientLock::Mode::Login) {
                startLockedLogin(secret);
                return;
            }
            QJsonObject command{{"action", mode == ClientLock::Mode::Unlock ? "unlockClient" :
                                           mode == ClientLock::Mode::Lock ? "lockClient" : "setLockPassword"},
                                {"password", secret}};
            if (mode == ClientLock::Mode::Change) command.insert("currentPassword", old);
            request(command);
        };
        connect(lockPrompt, &QDialog::finished, this, [this] { lockPrompt.clear(); });
        lockPrompt->setBusy(busy || resolvingNetwork);
        lockPrompt->show();
    }

    void startLockedLogin(const QString &secret)
    {
        if (!locked() || !account().isEmpty()) return;
        const auto saved = state.value("savedLogin").toObject();
        const auto address = value(saved, "server");
        requestWithRoute(address, {{"action", "login"}, {"server", address},
            {"username", value(saved, "username")}, {"password", secret}}, secret.isEmpty());
    }

    QJsonObject device(const QString &id) const
    {
        for (const auto entry : devices()) {
            const auto object = entry.toObject();
            if (value(object, "id") == id)
                return object;
        }
        return {};
    }

    void showPowerToast(const QString &message)
    {
        if (locked()) return;
        powerToast->setText(message);
        powerToast->setMaximumWidth(qMax(180, width() - 48));
        powerToast->adjustSize();
        powerToast->move((width() - powerToast->width()) / 2, height() - powerToast->height() - 32);
        powerToast->raise();
        powerToast->show();
        powerToastTimer.start(3500);
    }

    void request(const QJsonObject &command)
    {
        if (busy || closing || core.state() != QProcess::Running)
            return;
        const auto action = value(command, "action");
        if (locked() && action != "refresh" && action != "reconnect" && action != "unlockClient"
            && !(action == "login" && account().isEmpty()))
            return;
        busy = true;
        if (qrDialog && action == "qrStatus") qrAccept->setEnabled(false);
        pendingAction = action;
        waking = flag(command, "wake");
        errorText.clear();
        auto message = QJsonDocument(command).toJson(QJsonDocument::Compact) + '\n';
        if (core.write(message) != message.size()) {
            busy = false;
            pendingAction.clear();
            waking = false;
            errorText = "无法向 MeetDesk 核心发送请求。";
        }
        if (command.contains("password")) message.fill(0);
        render();
    }

    void receive()
    {
        while (core.canReadLine()) {
            const auto response = QJsonDocument::fromJson(core.readLine());
            if (!response.isObject()) {
                busy = false;
                pendingAction.clear();
                errorText = "无法读取 MeetDesk 核心响应。";
                render();
                continue;
            }
            const auto reply = response.object();
            if (reply.contains("powerError") && pendingAction == "power") {
                busy = false;
                pendingAction.clear();
                render();
                const auto error = value(reply, "powerError");
                showPowerToast(error.isEmpty()
                    ? QString("已向「%1」发送%2请求").arg(powerTarget, powerTitle)
                    : QString("「%1」%2 · %3").arg(powerTarget, powerTitle, error));
                continue;
            }
            if (reply.contains("wallpaperDevice")) {
                // Wallpaper transfers have their own replies and do not complete a UI action.
                if (locked()) continue;
                const auto data = QByteArray::fromBase64(value(reply, "data").toLatin1());
                if (!selected.isEmpty() && value(reply, "wallpaperDevice") == selected && !data.isEmpty()
                    && wallpaperHash(data) == value(device(selected), "wallpaperVersion")) {
                    QBuffer buffer;
                    buffer.setData(data);
                    buffer.open(QIODevice::ReadOnly);
                    QImageReader reader(&buffer, "JPEG");
                    const auto size = reader.size();
                    if (size.isValid() && size.width() <= 640 && size.height() <= 640)
                        banner->setWallpaper(QPixmap::fromImage(reader.read()));
                }
                continue;
            }
            busy = false;
            const auto completed = std::exchange(pendingAction, {});
            if (banner->missingWallpaper()) coverVersion.clear();
            const bool showSavedLogin = !loginIdentityLoaded || !account().isEmpty();
            const auto previousAccount = account();
            const bool wasLocked = locked();
            if (wasLocked && !reply.value("clientLock").toObject().value("locked").isBool()) {
                errorText = "未能确认锁定状态，请稍后重试。";
                render();
                continue;
            }
            state = reply;
            if (completed == "qrStart" || completed == "qrStatus") {
                const auto qr = state.value("qr").toObject();
                if (qr.isEmpty()) {
                    if (qrDialog) qrDialog->done(QDialog::Accepted);
                } else if (completed == "qrStart") {
                    showLoginQr(qr);
                } else if (!qrDialog) {
                    request({{"action", "qrCancel"}});
                } else {
                    const auto user = value(qr, "username");
                    if (!user.isEmpty()) {
                        qrStatus->setText("手机已确认，请核对登录账号\n" + user);
                        qrAccept->show();
                        qrAccept->setEnabled(true);
                    }
                }
            }
            const auto notice = value(state, "notice");
            if (completed == "inviteDisplay" || completed == "stopDisplay" || completed == "setDisplayDirection")
                wirelessDisplay->showError(notice);
            const bool manualLogin = wasLocked && completed == "login" && !autoLogin && lockPrompt;
            if (lockPrompt && (manualLogin || completed == "unlockClient" || completed == "lockClient"
                               || completed == "setLockPassword")) {
                if (notice.isEmpty()) lockPrompt->accept();
                else lockPrompt->showError(notice);
            }
            if (locked() != wasLocked || previousAccount != account()) {
                wallpaperTimer.stop();
                if (locked()) {
                    dismissPanels();
                    password->clear();
                    banner->setWallpaper({});
                    coverVersion.clear();
                    renderedLocal.clear();
                    fastRefreshes = 0;
                } else if (!account().isEmpty()) {
                    if (wasLocked) updateShortcutIcon();
                    fastRefreshes = 10;
                    checkLocalWallpaper();
                    wallpaperTimer.start();
                }
            }
            if (account().isEmpty()) {
                poll.stop();
                wakePending = false;
            } else {
                // Catch the host's first confirmed signaling heartbeat without
                // waiting for the regular device-list refresh.
                if (!flag(device(value(account(), "deviceId")), "online") && fastRefreshes > 0) {
                    --fastRefreshes;
                    if (poll.interval() != 1000 || !poll.isActive()) poll.start(1000);
                } else if (poll.interval() != 8000 || !poll.isActive()) {
                    poll.start(8000);
                }
                if (waking && flag(state, "devicesStale")) wakePending = true;
            }
            waking = false;
            if (!locked() && showSavedLogin && account().isEmpty()) {
                loginIdentityLoaded = true;
                const auto saved = state.value("savedLogin").toObject();
                if (!saved.isEmpty()) {
                    server->setText(value(saved, "server"));
                    username->setText(value(saved, "username"));
                }
            }
            if (!locked() && flag(state, "closeWindow")) {
                quitDesktop();
                return;
            }
            if (account().isEmpty() && ((!previousAccount.isEmpty() && completed != "logout")
                || (completed == "login" && autoLogin && !flag(state, "loginRetryable"))))
                showDesktop();
            const bool first = std::exchange(startupLogin, false);
            if (account().isEmpty() &&
                (locked() ? (first || !previousAccount.isEmpty()) && flag(clientLock(), "canAutoLogin")
                          : first && !state.value("savedLogin").toObject().isEmpty())) {
                autoLogin = true;
                updateLogin();
                startLogin(true);
            } else if (completed == "login" && autoLogin) {
                if (account().isEmpty() && flag(state, "loginRetryable")
                    && (!locked() || flag(clientLock(), "canAutoLogin"))) {
                    autoLoginTimer.start(autoLoginDelay);
                    autoLoginDelay = qMin(autoLoginDelay * 2, 30000);
                } else {
                    autoLogin = false;
                }
            }
            render();
            if (wirelessDisplay->awaitingConnection() && poll.interval() != 1500)
                poll.start(1500);
            if (manualLogin && locked() && !account().isEmpty())
                askLockPassword(this, ClientLock::Mode::Unlock);
        }
    }

    static QString wallpaperHash(const QByteArray &jpeg)
    {
        return QString::fromLatin1(QCryptographicHash::hash(jpeg, QCryptographicHash::Sha256).toHex());
    }

    void wallpaperRequest(const QString &id, const QByteArray &upload = {})
    {
        if (locked()) return;
        QJsonObject message{{"action", "wallpaper"}, {"device", id}};
        if (!upload.isEmpty()) message.insert("data", QString::fromLatin1(upload));
        core.write(QJsonDocument(message).toJson(QJsonDocument::Compact) + '\n');
    }

    void checkLocalWallpaper()
    {
        if (closing || locked() || account().isEmpty() || wallpaperJob.isRunning()) return;
        wallpaperAccount = account();
        wallpaperJob.setFuture(QtConcurrent::run(desktopWallpaperPreview));
    }

    void disconnected(const QString &details)
    {
        if (qrDialog) qrDialog->accept();
        if (!locked()) state = {};
        startupLogin = false;
        pendingAction.clear();
        dismissPanels();
        busy = false;
        poll.stop();
        cancelAutoLogin();
        errorText = details;
        render();
    }

    void showLoginQr(const QJsonObject &qr)
    {
        auto *dialog = new QDialog(this);
        qrDialog = dialog;
        dialog->setWindowTitle("手机扫码登录");
        dialog->setWindowModality(Qt::WindowModal);
        dialog->setAttribute(Qt::WA_DeleteOnClose);
        auto *layout = new QVBoxLayout(dialog);
        layout->setContentsMargins(24, 20, 24, 20);
        layout->setSpacing(12);
        auto *help = plainLabel("在手机上打开「我的 → 扫码登录电脑」");
        layout->addWidget(help, 0, Qt::AlignCenter);
        const auto rows = qr.value("rows").toArray();
        const int n = rows.size(), scale = qMax(3, 280 / (n + 8));
        QPixmap image((n + 8) * scale, (n + 8) * scale);
        image.fill(Qt::white);
        QPainter painter(&image);
        for (int y = 0; y < n; ++y) {
            const auto row = rows[y].toString();
            for (int x = 0; x < n; ++x)
                if (row.at(x) == '1')
                    painter.fillRect((x + 4) * scale, (y + 4) * scale, scale, scale, Qt::black);
        }
        painter.end();
        auto *code = new QLabel;
        code->setPixmap(image);
        layout->addWidget(code, 0, Qt::AlignCenter);
        layout->addWidget(heading("核对码  " + value(qr, "check"), 20), 0, Qt::AlignCenter);
        qrStatus = plainLabel("二维码两分钟内有效，请勿转发");
        qrStatus->setTextFormat(Qt::PlainText);
        qrStatus->setAlignment(Qt::AlignCenter);
        qrStatus->setWordWrap(true);
        layout->addWidget(qrStatus);
        qrAccept = new QPushButton("确认登录");
        qrAccept->setProperty("kind", "primary");
        qrAccept->hide();
        layout->addWidget(qrAccept);
        auto *cancel = new QPushButton("取消");
        layout->addWidget(cancel);
        connect(cancel, &QPushButton::clicked, dialog, &QDialog::reject);
        connect(qrAccept, &QPushButton::clicked, dialog, [this, dialog] {
            if (busy) return;
            dialog->accept();
            request({{"action", "qrRedeem"}});
        });
        connect(dialog, &QDialog::finished, this, [this](int result) {
            qrTimer.stop();
            qrDialog = nullptr;
            if (!busy && result == QDialog::Rejected) request({{"action", "qrCancel"}});
        });
        dialog->open();
        qrTimer.start();
    }

    void buildLogin()
    {
        auto *page = new QWidget;
        auto *outer = new QVBoxLayout(page);
        auto *form = new QWidget;
        form->setObjectName("loginCard");
        form->setMinimumWidth(370);
        form->setMaximumWidth(430);
        auto *layout = new QVBoxLayout(form);
        layout->setContentsMargins(26, 24, 26, 24);
        layout->setSpacing(14);
        layout->addWidget(heading("MeetDesk", 29));
        layout->addWidget(plainLabel("登录你的自托管账号"));

        auto *fields = new QFormLayout;
        fields->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);
        fields->setHorizontalSpacing(12);
        fields->setVerticalSpacing(8);
        server = new QLineEdit;
        server->setPlaceholderText("desk.example.com:8443");
#ifdef Q_OS_MACOS
        QFile serverUrl(QCoreApplication::applicationDirPath() + "/../Resources/server-url");
        if (serverUrl.open(QIODevice::ReadOnly))
            server->setText(QString::fromUtf8(serverUrl.readLine()).trimmed());
#endif
        username = new QLineEdit;
        password = new QLineEdit;
        password->setEchoMode(QLineEdit::Password);
        fields->addRow("服务器地址", server);
        fields->addRow("账号", username);
        fields->addRow("密码", password);
        layout->addLayout(fields);
        login = new QPushButton("登录");
        login->setProperty("kind", "primary");
        layout->addWidget(login);
        qrLogin = new QPushButton("手机扫码登录");
        qrLogin->setToolTip("先填写服务器地址，再用已登录的 MeetDesk 手机客户端扫码");
        layout->addWidget(qrLogin);
        connect(qrLogin, &QPushButton::clicked, this, [this] {
            cancelAutoLogin();
            password->clear();
            const auto address = server->text().trimmed();
            requestWithRoute(address, {{"action", "qrStart"}, {"server", address}});
        });
        qrTimer.setInterval(1500);
        connect(&qrTimer, &QTimer::timeout, this, [this] {
            if (qrDialog && !busy) request({{"action", "qrStatus"}});
        });
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
        auto *loginSettings = new QPushButton("设置");
#else
        auto *loginSettings = new QPushButton("网络设置");
#endif
        connect(loginSettings, &QPushButton::clicked, this, [this] { settingsDialog(true); });
        layout->addWidget(loginSettings);
        elevate = new QAction("以管理员身份重启", this);
        elevate->setToolTip("将结束当前会话，重启后需重新登录");
        connect(elevate, &QAction::triggered, this, [this] { request({{"action", "elevate"}}); });
        loginElevate = new QPushButton(elevate->text());
        loginElevate->setToolTip(elevate->toolTip());
        connect(loginElevate, &QPushButton::clicked, elevate, &QAction::trigger);
        layout->addWidget(loginElevate);
        loginNotice = plainLabel();
        loginNotice->setObjectName("notice");
        loginNotice->setWordWrap(true);
        layout->addWidget(loginNotice);
        outer->addStretch();
        outer->addWidget(form, 0, Qt::AlignHCenter);
        outer->addStretch();
        auto *scroll = new QScrollArea;
        scroll->setWidgetResizable(true);
        scroll->setFrameShape(QFrame::NoFrame);
        scroll->setWidget(page);
        pages->addWidget(scroll);

        for (auto *field : {server, username, password}) {
            connect(field, &QLineEdit::textChanged, this, [this] { updateLogin(); });
            connect(field, &QLineEdit::textEdited, this, [this] { cancelAutoLogin(); });
            connect(field, &QLineEdit::returnPressed, login, &QPushButton::click);
        }
        connect(login, &QPushButton::clicked, this, [this] {
            cancelAutoLogin();
            startLogin(false);
        });
    }

    void cancelAutoLogin()
    {
        autoLogin = false;
        autoLoginTimer.stop();
    }

    void startLogin(bool automatic)
    {
        if (automatic && (busy || resolvingNetwork || QApplication::activeModalWidget())) {
            autoLoginTimer.start(1000);
            return;
        }
        if (locked()) {
            if (automatic && autoLogin && flag(clientLock(), "canAutoLogin")) startLockedLogin({});
            return;
        }
        if (closing || busy || resolvingNetwork || !login->isEnabled()) return;
        const auto address = server->text().trimmed();
        requestWithRoute(address, {{"action", "login"}, {"server", address},
            {"username", username->text()}, {"password", password->text()}}, automatic);
        password->clear();
    }

    void refreshPresence()
    {
        const auto user = account();
        if (user.isEmpty() || busy || closing || resolvingNetwork
            || (!locked() && QApplication::activeModalWidget())) return;
        if (wakePending || flag(state, "devicesStale")
            || (!locked() && fastRefreshes == 0 && !flag(device(value(user, "deviceId")), "online"))) {
            requestWithRoute(value(user, "server"), {{"action", "reconnect"}, {"wake", wakePending}});
        } else {
            request({{"action", "refresh"}});
        }
    }

    void requestWithRoute(const QString &address, QJsonObject command, bool automatic = false)
    {
        const QUrl url(address.contains("://") ? address : "https://" + address);
        const auto previousAccount = account();
        resolvingNetwork = true;
        updateLogin();
        if (locked() || wirelessDisplay->isVisible()) render();
        auto *lookup = new QFutureWatcher<QJsonObject>(this);
        connect(lookup, &QFutureWatcher<QJsonObject>::finished, this,
            [this, lookup, command, previousAccount, automatic]() mutable {
                const auto route = lookup->result();
                lookup->deleteLater();
                resolvingNetwork = false;
                updateLogin();
                if (closing || busy || account() != previousAccount || (automatic && !autoLogin)) return;
                if (route.contains("error")) {
                    if (automatic) {
                        autoLoginTimer.start(autoLoginDelay);
                        autoLoginDelay = qMin(autoLoginDelay * 2, 30000);
                    }
                    errorText = value(route, "error");
                    if (locked() && lockPrompt && value(command, "action") == "login")
                        lockPrompt->showError("无法连接服务器，请检查网络后重试。");
                    render();
                    return;
                }
                if (flag(command, "wake")) wakePending = false;
                command.insert("route", route);
                request(command);
            });
        lookup->setFuture(QtConcurrent::run([prefs = NetworkPreferences::load(), url] { return prefs.route(url); }));
    }

    void buildWorkspace()
    {
        auto *page = new QWidget;
        auto *outer = new QVBoxLayout(page);
        outer->setContentsMargins(0, 0, 0, 0);
        outer->setSpacing(0);
        auto *bar = new QHBoxLayout;
        bar->setContentsMargins(36, 9, 12, 9);
        bar->setSpacing(8);
        deviceTitle = new ElidedLabel;
        QFont titleFont = deviceTitle->font();
        titleFont.setPointSize(13);
        titleFont.setBold(true);
        deviceTitle->setFont(titleFont);
        deviceTitle->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        deviceStatus = new QLabel;
        deviceStatus->setTextFormat(Qt::RichText);
        deviceStatus->setObjectName("devicePresence");
        bar->addWidget(deviceStatus, 0, Qt::AlignVCenter);
        bar->addWidget(deviceTitle, 1);
        detail = new QPushButton("详情");
        bar->addWidget(detail);

        progress = new QProgressBar;
        progress->setRange(0, 0);
        progress->setTextVisible(false);
        progress->setFixedWidth(70);
        progress->setAccessibleName("正在处理请求");
        bar->addWidget(progress);
        refresh = new QPushButton("刷新");
        settings = new QPushButton("设置");
        wirelessDisplay = new WirelessDisplay(this);
        wirelessDisplay->submit = [this](const QJsonObject &command) {
            if (!locked() && !account().isEmpty()) request(command);
        };
        bar->addWidget(wirelessDisplay->button);
        bar->addWidget(refresh);
        bar->addWidget(settings);
        auto *menuButton = new QToolButton;
        menuButton->setObjectName("appMenu");
        menuButton->setIcon(bundledControlIcon("app_menu_20"));
        menuButton->setIconSize(QSize(18, 18));
        menuButton->setAccessibleName("应用菜单");
        menuButton->setToolTip("应用菜单");
        menuButton->setPopupMode(QToolButton::InstantPopup);
        auto *menu = new QMenu(menuButton);
        menuButton->setMenu(menu);
        menu->addAction(elevate);
        connect(elevate, &QAction::visibleChanged, menuButton, [this, menuButton] {
            menuButton->setVisible(elevate->isVisible());
        });
        menuButton->setVisible(elevate->isVisible());
        bar->addWidget(menuButton);

        workspaceNotice = plainLabel();
        workspaceNotice->setObjectName("notice");
        workspaceNotice->setWordWrap(true);

        auto *split = new QSplitter;
        auto *rail = new QWidget;
        rail->setObjectName("workspaceRail");
        rail->setMinimumWidth(170);
        auto *railLayout = new QVBoxLayout(rail);
        railLayout->setContentsMargins(8, 14, 8, 9);
        railLayout->setSpacing(6);
        auto *railTitle = heading("我的设备", 13);
        railTitle->setContentsMargins(9, 0, 0, 0);
        auto *brand = heading("MeetDesk", 17);
        brand->setContentsMargins(8, 0, 0, 0);
        railLayout->addWidget(brand);
        railLayout->addSpacing(22);
        railLayout->addWidget(railTitle);
        navigation = new QListWidget;
        navigation->setObjectName("navigation");
        navigation->setItemDelegate(new DeviceNavigationDelegate(navigation));
        navigation->setIconSize(QSize(20, 20));
        navigation->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        navigation->setTextElideMode(Qt::ElideRight);
        navigation->setAccessibleName("设备导航");
        railLayout->addWidget(navigation, 1);
        lockAction = new QAction(bundledControlIcon("lock.shield"), "锁定客户端", this);
        lockAction->setShortcut(QKeySequence("Ctrl+Shift+L"));
        addAction(lockAction);
        auto *lockButton = new QToolButton;
        lockButton->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
        lockButton->setDefaultAction(lockAction);
        lockButton->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
        railLayout->addWidget(lockButton);
        connect(lockAction, &QAction::triggered, this, [this] {
            if (locked() || busy || account().isEmpty() || clientLock().isEmpty()) return;
            showDesktop();
            dismissPanels();
            if (flag(clientLock(), "configured")) request({{"action", "lockClient"}});
            else askLockPassword(this, ClientLock::Mode::Lock);
        });

        split->addWidget(rail);

        content = new QStackedWidget;
        auto *workspace = new QWidget;
        workspace->setObjectName("workspaceBody");
        auto *body = new QVBoxLayout(workspace);
        body->setContentsMargins(0, 0, 0, 0);
        body->setSpacing(0);
        body->addLayout(bar);
        body->addWidget(workspaceNotice);
        body->addWidget(content, 1);
        split->addWidget(workspace);
        split->setCollapsible(0, false);
        split->setCollapsible(1, false);
        split->setStretchFactor(1, 1);
        split->setSizes({232, 688});
        outer->addWidget(split, 1);
        pages->addWidget(page);

        auto *overview = new QWidget;
        auto *overviewLayout = new QVBoxLayout(overview);
        overviewLayout->setContentsMargins(20, 14, 20, 16);
        noDevices = plainLabel("在另一台设备登录同一账号后，设备会显示在这里。");
        noDevices->setWordWrap(true);
        overviewLayout->addWidget(noDevices);
        tree = new DeviceDirectory;
        tree->setItemDelegateForColumn(0, new DirectoryNameDelegate(tree));
        tree->setObjectName("deviceDirectory");
        tree->setIconSize(QSize(24, 24));
        tree->setAccessibleName("全部设备");
        tree->setHeaderLabels({"设备名称", "平台", "状态", "设备操作"});
        tree->setHeaderHidden(true);
        tree->setColumnHidden(1, true);
        tree->header()->setStretchLastSection(false);
        tree->header()->setSectionResizeMode(0, QHeaderView::Stretch);
        for (int column : {1, 2, 3}) tree->header()->setSectionResizeMode(column, QHeaderView::ResizeToContents);
        overviewLayout->addWidget(tree, 1);
        content->addWidget(overview);

        buildDevicePage();

        connect(settings, &QPushButton::clicked, this, [this] { settingsDialog(); });
        connect(refresh, &QPushButton::clicked, this, [this] { request({{"action", "refresh"}}); });
        logout = new QAction("退出登录", this);
        connect(logout, &QAction::triggered, this, [this] { request({{"action", "logout"}}); });
        connect(navigation, &QListWidget::currentItemChanged, this, [this](QListWidgetItem *item) {
            selected = item ? item->data(Qt::UserRole).toString() : QString();
            render();
        });
        connect(tree, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem *item) {
            openDevice(item->data(0, Qt::UserRole).toString());
        });

    }

    void updateShortcutIcon()
    {
        QPixmap plus(88, 88);
        plus.fill(Qt::transparent);
        QPainter painter(&plus);
        painter.setRenderHint(QPainter::Antialiasing);
        painter.setPen(Qt::NoPen);
        painter.setBrush(palette().color(QPalette::Highlight));
        painter.drawEllipse(0, 0, 88, 88);
        painter.setPen(QPen(palette().color(QPalette::Link), 3));
        painter.drawLine(31, 44, 57, 44);
        painter.drawLine(44, 31, 44, 57);
        painter.end();
        plusImage->setPixmap(QIcon(plus).pixmap(QSize(46, 46), devicePixelRatioF()));
        addShortcut->setIcon(plus);
    }

    void buildDevicePage()
    {
        auto *scroll = new DevicePageScroll;
        scroll->setWidgetResizable(true);
        scroll->setFrameShape(QFrame::NoFrame);
        auto *container = new QWidget;
        auto *layout = new QVBoxLayout(container);
        container->setObjectName("devicePage");
        layout->setContentsMargins(40, 30, 40, 24);
        layout->setSpacing(16);

        sharingNotice = plainLabel("该设备尚未开启同账号访问");
        sharingNotice->setObjectName("notice");
        sharingNotice->setWordWrap(true);
        layout->addWidget(sharingNotice);
        auto *sessionCard = new QWidget;
        sessionCard->setObjectName("deviceActions");
        auto *sessionLayout = new QVBoxLayout(sessionCard);
        sessionLayout->setContentsMargins(1, 1, 1, 1);
        sessionLayout->setSpacing(0);
        banner = new DeviceCover;
        toolButtons[0] = sessionButton(modes[0], banner);
        sessionLayout->addWidget(banner);
        auto *toolRow = new QHBoxLayout;
        toolRow->setSpacing(1);
        toolGrid = new ToolLayout(true);
        toolGrid->setSpacing(1);
        toolRow->addLayout(toolGrid, 1);
        sessionLayout->addLayout(toolRow);
        for (size_t index = 1; index < modes.size(); ++index) {
            const auto mode = modes[index];
            auto *button = sessionButton(mode);
            button->setObjectName("sessionTool");
            button->setIconSize(QSize(20, 20));
            auto *edge = new QHBoxLayout(button);
            edge->setContentsMargins(0, 0, 0, 0);
            auto *divider = new QFrame;
            divider->setObjectName("toolDivider");
            divider->setFixedSize(1, 18);
            divider->setAttribute(Qt::WA_TransparentForMouseEvents);
            edge->addWidget(divider, 0, Qt::AlignRight | Qt::AlignVCenter);
            button->setParent(sessionCard);
            button->hide();
            toolButtons[index] = button;
        }
        auto *more = new QToolButton;
        more->setObjectName("moreTools");
        more->setIcon(bundledControlIcon("tools_20"));
        more->setIconSize(QSize(20, 20));
        more->setToolTip("更多工具");
        more->setAccessibleName("更多工具");
        more->setFixedSize(48, 48);
        toolRow->addWidget(more, 0, Qt::AlignVCenter);
        const auto stored = toolSettings.value("order").toStringList();
        for (const auto &id : stored) {
            for (size_t i = 1; i < modes.size(); ++i)
                if (id == QLatin1String(modes[i].id) && !toolOrder.contains(i))
                    toolOrder.append(i);
        }
        for (size_t i = 1; i < modes.size(); ++i)
            if (!toolOrder.contains(i)) toolOrder.append(i);
        updateToolStrip();
        connect(more, &QToolButton::clicked, this, [this] { moreToolsDialog(); });
        layout->addWidget(sessionCard);

        layout->addSpacing(10);
        auto *shortcutHeader = new QHBoxLayout;
        shortcutHeader->addWidget(heading("快速启动", 14));
        shortcutHeader->addStretch();
        editShortcuts = new QPushButton("应用管理");
        editShortcuts->setObjectName("quickManage");
        editShortcuts->setFlat(true);
        shortcutHeader->addWidget(editShortcuts);
        layout->addLayout(shortcutHeader);
        emptyShortcut = new QToolButton;
        emptyShortcut->setObjectName("quickEmpty");
        emptyShortcut->setAccessibleName("添加快速启动应用");
        emptyShortcut->setFixedHeight(146);
        emptyShortcut->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
        emptyShortcut->setCursor(Qt::PointingHandCursor);
        layout->addWidget(emptyShortcut);
        appGrid = new ToolLayout;
        layout->addLayout(appGrid);
        addShortcut = new AppShortcut;
        addShortcut->setText("添加");
        auto *emptyContent = new QVBoxLayout(emptyShortcut);
        emptyContent->setAlignment(Qt::AlignCenter);
        emptyContent->setSpacing(8);
        plusImage = new QLabel;
        auto *emptyLabel = new QLabel("添加应用");
        for (auto *label : {plusImage, emptyLabel}) {
            label->setAttribute(Qt::WA_TransparentForMouseEvents);
            emptyContent->addWidget(label, 0, Qt::AlignCenter);
        }
        updateShortcutIcon();
        addShortcut->setAccessibleName("添加快速启动应用");
        appGrid->addWidget(addShortcut);
        layout->addStretch();
        scroll->setWidget(container);
        content->addWidget(scroll);

        connect(qApp, &QGuiApplication::applicationStateChanged, this, [this](Qt::ApplicationState state) {
            if (state == Qt::ApplicationActive) render();
        });
        connect(detail, &QPushButton::clicked, this, [this] { detailsDialog(selected); });
        auto openPicker = [this] {
            if (locked()) return;
            const auto target = selected;
            QuickApps::pick(this, displayedAppKey, [this, target](const QString &query) {
                request({{"action", "startMenu"}, {"device", target}, {"app", query}});
            });
            render();
        };
        connect(addShortcut, &QToolButton::clicked, this, openPicker);
        connect(emptyShortcut, &QToolButton::clicked, this, openPicker);
        connect(editShortcuts, &QPushButton::clicked, this, [this] {
            if (locked()) return;
            QuickApps::manage(this, displayedAppKey);
            render();
        });
    }

    void updateToolStrip()
    {
        while (auto *item = toolGrid->takeAt(0)) {
            item->widget()->hide();
            delete item;
        }
        for (auto i : toolOrder.first(4)) {
            toolGrid->addWidget(toolButtons[i]);
            toolButtons[i]->show();
        }
    }

    void moreToolsDialog()
    {
        if (locked()) return;
        const QString target = selected;
        QDialog dialog(this);
        dialog.setObjectName("toolPicker");
        dialog.setWindowTitle("更多工具");
        dialog.resize(500, 480);
        auto *layout = new QVBoxLayout(&dialog);
        setMargins(layout);
        layout->addWidget(heading("更多工具", 16));
        auto *hint = plainLabel("拖动工具调整顺序，前四项会显示在设备主页。");
        hint->setProperty("type", "status");
        layout->addWidget(hint);
        auto *list = new QListWidget;
        list->setObjectName("toolList");
        list->setIconSize(QSize(22, 22));
        list->setSpacing(3);
        layout->addWidget(list);
        auto *footer = new QDialogButtonBox;
        auto *edit = footer->addButton("调整顺序", QDialogButtonBox::ActionRole);
        auto *cancel = footer->addButton("取消", QDialogButtonBox::ActionRole);
        auto *save = footer->addButton("保存", QDialogButtonBox::ActionRole);
        auto *close = footer->addButton("关闭", QDialogButtonBox::RejectRole);
        layout->addWidget(footer);

        bool editing = false;
        int chosen = -1;
        auto display = [&](bool reorder) {
            editing = reorder;
            hint->setVisible(reorder);
            list->clear();
            list->setDragDropMode(reorder ? QAbstractItemView::InternalMove : QAbstractItemView::NoDragDrop);
            list->setDefaultDropAction(Qt::MoveAction);
            for (auto i : toolOrder) {
                auto *source = toolButtons[i];
                auto *row = new QListWidgetItem(source->icon(), source->text(), list);
                row->setData(Qt::UserRole, int(i));
                row->setToolTip(source->toolTip());
                if (reorder) row->setText(QStringLiteral("⠿    ") + source->text());
                auto flags = row->flags() & ~Qt::ItemIsDropEnabled;
                flags.setFlag(Qt::ItemIsEnabled, reorder || source->isEnabled());
                row->setFlags(flags);
            }
            edit->setVisible(!reorder);
            close->setVisible(!reorder);
            save->setVisible(reorder);
            cancel->setVisible(reorder);
            save->setEnabled(false);
        };
        auto currentOrder = [&] {
            QList<size_t> result;
            for (int i = 0; i < list->count(); ++i)
                result.append(list->item(i)->data(Qt::UserRole).toUInt());
            return result;
        };
        connect(edit, &QPushButton::clicked, &dialog, [&] { display(true); });
        connect(cancel, &QPushButton::clicked, &dialog, [&] { display(false); });
        connect(list->model(), &QAbstractItemModel::rowsMoved, &dialog, [&] {
            save->setEnabled(currentOrder() != toolOrder);
        });
        connect(save, &QPushButton::clicked, &dialog, [&] {
            toolOrder = currentOrder();
            QStringList ids;
            for (auto i : toolOrder) ids.append(QLatin1String(modes[i].id));
            toolSettings.setValue("order", ids);
            updateToolStrip();
            display(false);
        });
        auto choose = [&](QListWidgetItem *row) {
            if (editing || !row || !(row->flags() & Qt::ItemIsEnabled)) return;
            chosen = row->data(Qt::UserRole).toInt();
            dialog.accept();
        };
        connect(list, &QListWidget::itemClicked, &dialog, choose);
        connect(list, &QListWidget::itemActivated, &dialog, choose);
        connect(close, &QPushButton::clicked, &dialog, &QDialog::reject);
        display(false);
        if (dialog.exec() == QDialog::Accepted && target == selected && chosen > 0)
            toolButtons[chosen]->click();
    }

    QPushButton *sessionButton(Mode mode, QPushButton *button = nullptr)
    {
        if (!button) button = new QPushButton(QString::fromUtf8(mode.title));
        button->setIcon(bundledControlIcon(mode.symbol));
        button->setToolTip(QString::fromUtf8(mode.description));
        button->setAccessibleDescription(button->toolTip());
        connect(button, &QPushButton::clicked, this, [this, mode] {
            if (locked()) return;
            const QLatin1String id(mode.id);
            if (id == "restart" || id == "shutdown") {
                const auto target = selected;
                const auto title = QString::fromUtf8(mode.title);
                QMessageBox confirm(QMessageBox::Question, title,
                    QString("要%1「%2」吗？远程连接将断开，请先保存工作。")
                        .arg(title, value(device(target), "name")), QMessageBox::NoButton, this);
                confirm.setTextFormat(Qt::PlainText);
                auto *yes = confirm.addButton(title, QMessageBox::DestructiveRole);
                confirm.setDefaultButton(confirm.addButton("取消", QMessageBox::RejectRole));
                confirm.exec();
                if (confirm.clickedButton() == yes && selected == target) {
                    powerTarget = value(device(target), "name");
                    powerTitle = title;
                    request({{"action", "power"}, {"device", target}, {"operation", id}});
                    if (pendingAction == "power")
                        showPowerToast(QString("正在向「%1」发送%2请求…").arg(powerTarget, title));
                    else
                        showPowerToast("请求未发送，请稍后重试");
                }
                return;
            }
#ifdef Q_OS_WIN
            if (QLatin1String(mode.id) == "control"
                && activateControlWindow(value(account(), "deviceId"), selected))
                return;
#endif
            request({{"action", "launch"}, {"device", selected}, {"mode", QLatin1String(mode.id)}});
        });
        return button;
    }

    void updateLogin()
    {
        const auto saved = state.value("savedLogin").toObject();
        const bool canUseSaved = !saved.isEmpty()
                                 && value(saved, "server") == server->text().trimmed()
                                 && value(saved, "username") == username->text().trimmed();
        password->setPlaceholderText(canUseSaved ? QStringLiteral("恢复登录") : QString());
        const bool loadingQr = resolvingNetwork || pendingAction == "qrStart";
        server->setReadOnly(loadingQr);
        qrLogin->setEnabled(core.state() == QProcess::Running && !busy && !loadingQr
                            && !server->text().trimmed().isEmpty());
        qrLogin->setText(pendingAction == "qrStart" ? "正在获取二维码…" : "手机扫码登录");
        login->setEnabled(core.state() == QProcess::Running && !busy && !resolvingNetwork
                          && !server->text().trimmed().isEmpty()
                          && !username->text().trimmed().isEmpty()
                          && (canUseSaved || !password->text().isEmpty()));
    }

    void render()
    {
        const auto signedIn = account();
        const bool authenticated = !signedIn.isEmpty();
        const bool idle = !busy && !resolvingNetwork && core.state() == QProcess::Running;
        const bool locking = pendingAction == "lockClient";
        const bool restricted = locked() || locking || startupLogin;
        const bool displayAllowed = authenticated && !restricted;
        wirelessDisplay->updateDevices(displayAllowed ? devices() : QJsonArray(),
            displayAllowed ? value(signedIn, "deviceId") : QString(), !idle, flag(state, "devicesStale"),
            displayAllowed ? value(state, "displayDirection") : QString());
        if (lockPrompt) lockPrompt->setBusy(!idle);
        for (auto *action : quitActions) action->setEnabled(!quitBlocked());
        lockAction->setVisible(authenticated && !restricted);
        lockAction->setEnabled(idle && authenticated && !restricted && !clientLock().isEmpty());
        lockAction->setToolTip(clientLock().isEmpty() ? QStringLiteral("请升级服务器以使用客户端锁定")
            : "锁定客户端 (" + lockAction->shortcut().toString(QKeySequence::NativeText) + ")");
        pages->widget(0)->setEnabled(!locked());
        pages->widget(1)->setEnabled(!restricted);
        if (restricted) {
            logout->setEnabled(false);
            elevate->setEnabled(false);
            pages->setCurrentIndex(locked() || locking ? 2 : 3);
            if (locked() || locking) {
                const auto identity = authenticated ? signedIn : state.value("savedLogin").toObject();
                QString message;
                if (core.state() == QProcess::NotRunning)
                    message = "核心已退出，请重新打开 MeetDesk。";
                else if (locking)
                    message = "正在向账号服务确认锁定…";
                else if (autoLogin && (busy || resolvingNetwork))
                    message = "正在登录原账号…";
                else if (!errorText.isEmpty() || flag(state, "devicesStale") || flag(state, "loginRetryable"))
                    message = "连接异常，请检查网络后重试。";
                else if (!authenticated)
                    message = "请使用原账号密码登录后解锁。";
                lockPage->updateState(value(identity, "username"), authenticated, idle, message);
            }
            return;
        }
        if (autoLogin && !authenticated && (resolvingNetwork || pendingAction == "login")
            && pages->currentIndex() == 3) {
            return;
        }
        pages->setCurrentIndex(authenticated ? 1 : 0);
        const auto connectionNotice = value(state, "connectionNotice");
        const auto notice = !errorText.isEmpty() ? errorText
            : !connectionNotice.isEmpty() ? connectionNotice : value(state, "notice");
        for (auto *label : {loginNotice, workspaceNotice}) {
            label->setText(notice);
            label->setVisible(!notice.isEmpty());
        }
        elevate->setVisible(flag(state, "canElevate")
#ifdef Q_OS_WIN
                            && !DesktopStartup::installedClient()
#endif
        );
        elevate->setEnabled(!busy);
        loginElevate->setVisible(elevate->isVisible());
        loginElevate->setEnabled(elevate->isEnabled());
        login->setText(pendingAction == "login" ? "正在处理…" : "登录");
        updateLogin();
        progress->setVisible(busy);
        settings->setEnabled(!busy);
        refresh->setEnabled(!busy);
        logout->setEnabled(authenticated && !busy);
        detail->setEnabled(!busy);
        addShortcut->setEnabled(!busy);

        const auto local = value(signedIn, "deviceId");
        if (!selected.isEmpty() && (device(selected).isEmpty() || selected == local))
            selected.clear();
        if (devices() != renderedDevices || local != renderedLocal) {
            rebuildDevices(local);
            renderedDevices = devices();
            renderedLocal = local;
        }
        for (auto *button : directoryDetails) button->setEnabled(!busy);

        const auto current = device(selected);
        const auto version = value(current, "wallpaperVersion");
        if (coverDevice != selected || coverVersion != version) {
            coverDevice = selected;
            coverVersion = version;
            banner->setWallpaper({});
            if (!selected.isEmpty() && !version.isEmpty()) wallpaperRequest(selected);
        }
        content->setCurrentIndex(current.isEmpty() ? 0 : 1);
        deviceStatus->setVisible(!current.isEmpty());
        detail->setVisible(!current.isEmpty());
        if (current.isEmpty()) {
            deviceTitle->setName("全部设备");
            return;
        }
        deviceTitle->setName(value(current, "name"));
        const bool online = flag(current, "online");
        const bool ready = online && flag(current, "sharing");
        const auto presence = status(current);
        deviceStatus->setText(QStringLiteral("<span style='color:%1'>●</span> %2")
            .arg(online ? "#53d77a" : "#a1a6ae", presence));
        deviceStatus->setAccessibleName(presence);
        deviceStatus->setToolTip(platformName(value(current, "platform")) + " · " + presence);
        sharingNotice->setVisible(online && !ready);
        const auto platform = value(current, "platform");
        const bool headless = platform.endsWith("-headless");
        banner->setHostStatus(online, headless);
        const bool windows = platform == "windows";
        const QString appKey = "m" + value(account(), "deviceId").left(23) + "_m" + selected.left(23);
        const auto pinned = QuickApps::load(appKey);
        if (appKey != displayedAppKey || pinned != displayedApps) {
            displayedAppKey = appKey;
            displayedApps = pinned;
            while (auto *item = appGrid->takeAt(0)) {
                if (item->widget() != addShortcut) item->widget()->deleteLater();
                delete item;
            }
            for (const auto entry : pinned) {
                const auto app = entry.toObject();
                auto *button = new AppShortcut;
                const auto name = value(app, "name");
                button->setText(button->fontMetrics().elidedText(name, Qt::ElideRight, 96));
                button->setToolTip(name);
                button->setAccessibleName(name);
                button->setIcon(QuickApps::icon(app));
                appGrid->addWidget(button);
                connect(button, &QToolButton::clicked, this, [this, target = selected, app] {
                    request({{"action", "startMenu"}, {"device", target}, {"app", value(app, "id")}});
                });
            }
            appGrid->addWidget(addShortcut);
        }
        const bool available = ready && !busy && windows;
        for (int i = 0; i < appGrid->count(); ++i)
            appGrid->itemAt(i)->widget()->setEnabled(available);
        addShortcut->setToolTip(windows ? "从远程设备添加应用" : "当前支持 Windows 主机应用");
        emptyShortcut->setVisible(pinned.isEmpty());
        emptyShortcut->setEnabled(available);
        emptyShortcut->setToolTip(addShortcut->toolTip());
        addShortcut->setVisible(!pinned.isEmpty());
        editShortcuts->setVisible(!pinned.isEmpty());
        for (size_t index = 0; index < modes.size(); ++index) {
            const auto mode = QLatin1String(modes[index].id);
            const bool supported = headless
                ? (mode == "files" || mode == "terminal" || mode == "tunnel")
                : index < sessionModeCount || platformGroup(platform) == 0;
            toolButtons[index]->setEnabled(ready && !busy && supported);

        }
    }

    void rebuildDevices(const QString &local)
    {
        const QSignalBlocker blockNavigation(navigation);
        const QSignalBlocker blockTree(tree);
        const auto previous = treeSelection();
        navigation->clear();
        QStringList collapsed;
        for (int i = 0; i < tree->topLevelItemCount(); ++i) {
            const auto *section = tree->topLevelItem(i);
            if (!section->isExpanded()) collapsed.append(section->data(0, Qt::UserRole + 1).toString());
        }
        directoryDetails.clear();
        tree->clear();

        QTreeWidgetItem *previousRow = nullptr;
        std::array<QTreeWidgetItem *, 4> sections{};
        for (int index = 0; index < groups.size(); ++index) {
            sections[index] = new QTreeWidgetItem(QStringList{groups.at(index)});
            sections[index]->setFlags(Qt::ItemIsEnabled);
        }
        for (const auto entry : devices()) {
            const auto object = entry.toObject();
            const auto id = value(object, "id");
            const auto name = value(object, "name");
            const auto platform = value(object, "platform");
            auto *row = new QTreeWidgetItem(sections[platformGroup(platform)],
                {id == local ? name + "（本机）" : name, platformName(platform), status(object)});
            row->setData(0, Qt::UserRole, id);
            static const QMap<QString, QString> deviceIcons{{"windows","win"},{"macos","ios_mac"},{"darwin","ios_mac"},
                                                           {"linux","linux"},{"android","an_phone"},{"ios","ios_phone"}};
            const auto family = deviceIcons.value(platformOS(platform));
            const auto icon = family.isEmpty() ? QIcon() : QIcon(QString(":/session/%1_%2_20.svg")
                .arg(family, flag(object, "online") ? "online" : "offline"));
            row->setIcon(0, icon);
            row->setSizeHint(0, QSize(0, 62));
            row->setToolTip(0, row->text(0));
            const bool dark = palette().color(QPalette::Base).lightness() < 128;
            if (flag(object, "online"))
                row->setForeground(2, QColor(dark ? "#79d6bc" : "#176957"));
            if (id == previous)
                previousRow = row;
            if (id != local) {
                auto *item = new QListWidgetItem(icon, name, navigation);
                item->setData(Qt::UserRole, id);
                item->setData(Qt::UserRole + 1, flag(object, "online"));
                item->setToolTip(name + " · " + status(object));
                if (id == selected)
                    navigation->setCurrentItem(item);
            }
        }
        auto *overview = new QListWidgetItem(QIcon(":/session/all_device_20.svg"), "全部设备", navigation);
        if (selected.isEmpty()) navigation->setCurrentItem(overview);
        for (auto *section : sections) {
            if (section->childCount()) {
                const auto group = section->text(0);
                section->setData(0, Qt::UserRole + 1, group);
                section->setSizeHint(0, QSize(0, 40));
                section->setData(0, Qt::AccessibleTextRole, QString("%1 %2").arg(group).arg(section->childCount()));
                tree->addTopLevelItem(section);
                section->setFirstColumnSpanned(true);
                for (int i = 0; i < section->childCount(); ++i) {
                    auto *row = section->child(i);
                    const auto id = row->data(0, Qt::UserRole).toString();
                    auto *actions = new QWidget;
                    auto *buttons = new QHBoxLayout(actions);
                    buttons->setContentsMargins(4, 5, 12, 5);
                    buttons->setSpacing(3);
                    auto *info = new QToolButton;
                    info->setText("ⓘ");
                    info->setAccessibleName(row->text(0) + " · 设备详情");
                    info->setToolTip("设备详情");
                    buttons->addWidget(info);
                    directoryDetails.append(info);
                    connect(info, &QToolButton::clicked, this, [this, id] { detailsDialog(id); });
                    if (id != local) {
                        auto *open = new QToolButton;
                        open->setText("›");
                        open->setAccessibleName("打开 " + row->text(0));
                        open->setToolTip("打开设备");
                        buttons->addWidget(open);
                        connect(open, &QToolButton::clicked, this, [this, id] { openDevice(id); });
                    } else {
                        buttons->addSpacing(info->sizeHint().width() + buttons->spacing());
                    }
                    tree->setItemWidget(row, 3, actions);
                }
                section->setExpanded(!collapsed.contains(group));
            } else
                delete section;
        }
        if (previousRow)
            tree->setCurrentItem(previousRow);
        noDevices->setVisible(devices().isEmpty());
    }

    QString treeSelection() const
    {
        const auto *row = tree->currentItem();
        return row ? row->data(0, Qt::UserRole).toString() : QString();
    }

    void openDevice(const QString &id)
    {
        if (id.isEmpty() || id == value(account(), "deviceId"))
            return;
        for (int index = 0; index < navigation->count(); ++index) {
            if (navigation->item(index)->data(Qt::UserRole).toString() == id) {
                navigation->setCurrentRow(index);
                break;
            }
        }
    }

    void settingsDialog(bool beforeLogin = false)
    {
        if (locked()) return;
        const auto user = account();
        const auto local = device(value(user, "deviceId"));
        QDialog dialog(this);
        dialog.setWindowTitle("设置");
        dialog.setMinimumWidth(420);
        dialog.resize(640, 460);
        auto *layout = new QVBoxLayout(&dialog);
        setMargins(layout);
        auto *tabs = new QTabWidget;
        tabs->setObjectName("preferences");
        tabs->setIconSize(QSize(18, 18));
        layout->addWidget(tabs);
        auto *infoPage = new QWidget;
        auto *securityPage = new QWidget;
        auto *miscPage = new QWidget;
        tabs->addTab(infoPage, bundledControlIcon("display"), "信息");
        tabs->addTab(securityPage, bundledControlIcon("lock.shield"), "安全");
        tabs->addTab(miscPage, bundledControlIcon("command"), "杂项");
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
        auto *general = new QWidget;
        auto *generalLayout = new QVBoxLayout(general);
        auto *startup = new QCheckBox("开机自启动");
        const bool startupEnabled = DesktopStartup::enabled();
        startup->setChecked(startupEnabled);
#ifdef Q_OS_MACOS
        if (!startupEnabled && QFileInfo::exists(DesktopStartup::agentPath())) {
            startup->setCheckState(Qt::PartiallyChecked);
            generalLayout->addWidget(plainLabel("已有启动配置，系统尚未登记。请重新选择后保存。"));
            connect(startup, &QCheckBox::clicked, startup, [startup] { startup->setTristate(false); });
        }
#endif
        const auto initialStartup = startup->checkState();
        generalLayout->addWidget(startup);
#ifdef Q_OS_WIN
        generalLayout->addWidget(plainLabel(DesktopStartup::installedClient()
            ? "设备服务随 Windows 启动。启用此选项后，桌面客户端会在登录 Windows 时以当前用户身份启动。"
            : "登录 Windows 后，确认 UAC 提示即可让便携版在后台启动。"));
#else
        generalLayout->addWidget(plainLabel("登录系统后在后台启动。登录有效时会自动连接。"));
#endif
        generalLayout->addStretch();
        tabs->insertTab(0, general, bundledControlIcon("macwindow"), "常规");
        tabs->setCurrentWidget(general);
#endif
        auto *security = new QVBoxLayout(securityPage);
        auto *misc = new QVBoxLayout(miscPage);
        auto *information = new QFormLayout(infoPage);
        information->addRow("账号", plainLabel(value(user, "username")));
        information->addRow("账号服务器", plainLabel(value(user, "server")));
        information->addRow("信令", plainLabel(value(user, "rendezvous")));
        information->addRow("中继", plainLabel(value(user, "relay")));
        if (!beforeLogin && !user.isEmpty()) {
            auto *signOut = new QToolButton;
            signOut->setToolButtonStyle(Qt::ToolButtonTextOnly);
            signOut->setDefaultAction(logout);
            information->addRow(QString(), signOut);
            connect(signOut, &QToolButton::clicked, &dialog, &QDialog::reject);
        }
        auto *debug = new QPushButton("会话调试…");
        misc->addWidget(debug);
#ifdef Q_OS_WIN
        const auto audioDir = SessionDiagnostics::directory();
        const auto audioFlag = audioDir.filePath("meetdesk-vb-cable");
        QFile audioPrefs(audioFlag);
        const auto savedAudio = audioPrefs.open(QIODevice::ReadOnly) ? audioPrefs.readAll().trimmed() : QByteArray();
        audioPrefs.close();
        auto *audio = new QComboBox;
        audio->addItem("关闭虚拟麦克风", "");
        audio->addItem("VB-CABLE · 桌面声音和远程麦克风", "standard");
        audio->addItem("VB-CABLE A+B · 独立应用声音和远程麦克风", "ab");
        audio->setCurrentIndex(qMax(0, audio->findData(QString::fromLatin1(savedAudio))));
        auto *audioPage = new QWidget;
        tabs->insertTab(tabs->indexOf(miscPage), audioPage, bundledControlIcon("speaker.wave.2"), "音频");
        auto *audioLayout = new QVBoxLayout(audioPage);
        audioLayout->addWidget(audio);
        auto *audioHelp = new QLabel;
        audioHelp->setWordWrap(true);
        audioLayout->addWidget(audioHelp);
        auto *audioStatus = plainLabel();
        audioStatus->setWordWrap(true);
        audioLayout->addWidget(audioStatus);
        auto *audioActions = new QHBoxLayout;
        auto *download = new QPushButton("打开 VB-CABLE 官网");
        auto *detect = new QPushButton("检测设备");
        audioActions->addWidget(download);
        audioActions->addWidget(detect);
        audioLayout->addLayout(audioActions);
        connect(download, &QPushButton::clicked, &dialog, [&dialog] {
            if (!QDesktopServices::openUrl(QUrl("https://vb-audio.com/Cable/")))
                QMessageBox::warning(&dialog, "VB-CABLE", "请用浏览器打开 https://vb-audio.com/Cable/");
        });
        const auto describeAudio = [=] {
            audioStatus->clear();
            audioHelp->setText(audio->currentData() == "ab"
                ? "被控端应用的输出选 CABLE-A Input，麦克风选 CABLE-B Output。保存并重新连接后，在控制端打开麦克风。"
                : "在被控机安装 VB-CABLE 并重启。应用的麦克风选 CABLE Output，扬声器保持原设备。保存并重新连接后，在控制端打开麦克风。");
        };
        describeAudio();
        connect(audio, &QComboBox::currentIndexChanged, &dialog, describeAudio);
        const auto checkAudio = [=] {
            QProcess probe;
            auto engine = QCoreApplication::applicationDirPath() + "/meetdesk-rustdesk.exe";
            if (!QFile::exists(engine)) engine = QCoreApplication::applicationDirPath() + "/meetdesk-native.exe";
            probe.start(engine, {"--virtual-audio-status"});
            if (!probe.waitForFinished(4000) || probe.exitStatus() != QProcess::NormalExit || probe.exitCode()) {
                audioStatus->setText("无法检测音频设备，请稍后重试。");
                return false;
            }
            const auto devices = QJsonDocument::fromJson(probe.readAllStandardOutput()).object();
            const bool dual = audio->currentData() == "ab";
            const auto endpoints = devices[dual ? "ab" : "standard"].toObject();
            QStringList missing;
            if (dual && value(endpoints, "speaker").isEmpty()) missing << "CABLE-A Input";
            if (value(endpoints, "input").isEmpty()) missing << (dual ? "CABLE-B Input" : "CABLE Input");
            if (value(endpoints, "output").isEmpty()) missing << (dual ? "CABLE-B Output" : "CABLE Output");
            audioStatus->setText(missing.isEmpty() ? QString("已检测到 %1").arg(value(endpoints, "output"))
                                                  : QString("请安装或启用 %1").arg(missing.join("、")));
            return missing.isEmpty();
        };
        connect(detect, &QPushButton::clicked, &dialog, checkAudio);
        audioLayout->addStretch();
#endif
        auto *keyboard = new KeyboardPage;
        auto *keyboardScroll = new QScrollArea;
        keyboardScroll->setFrameShape(QFrame::NoFrame);
        keyboardScroll->setWidgetResizable(true);
        keyboardScroll->setWidget(keyboard);
        tabs->insertTab(tabs->indexOf(miscPage), keyboardScroll, bundledControlIcon("command"), "键盘");
        const auto initialKeyboard = keyboard->prefs;
        auto *networkPage = new QWidget;
        tabs->insertTab(tabs->indexOf(miscPage), networkPage, bundledControlIcon("point.3.connected.trianglepath.dotted"), "网络");
        if (beforeLogin) {
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
            for (int i = 0; i < tabs->count(); ++i)
                tabs->setTabVisible(i, tabs->widget(i) == networkPage || tabs->widget(i) == general);
#else
            for (int i = 0; i < tabs->count(); ++i)
                tabs->setTabVisible(i, tabs->widget(i) == networkPage);
            tabs->setCurrentWidget(networkPage);
#endif
        }
        auto *network = new QFormLayout(networkPage);
        auto *mode = new QComboBox;
        mode->addItem("不启用代理", "direct");
        mode->addItem("使用系统代理", "system");
        mode->addItem("自定义代理", "custom");
        const auto prefs = NetworkPreferences::load();
        mode->setCurrentIndex(qMax(0, mode->findData(prefs.mode)));
        auto *proxyAddress = new QLineEdit(prefs.address);
        proxyAddress->setPlaceholderText("http://127.0.0.1:7890");
        network->addRow("代理模式", mode);
        network->addRow("代理地址", proxyAddress);
        auto *hint = plainLabel("支持 HTTP、HTTPS 和 SOCKS5，请填写主机和端口。");
        hint->setWordWrap(true);
        network->addRow(hint);
        if (!user.isEmpty()) network->addRow(plainLabel("网络设置将在下次登录或重连时生效。"));
        const auto selectMode = [=] {
            const bool custom = mode->currentData() == "custom";
            network->setRowVisible(proxyAddress, custom);
            network->setRowVisible(hint, custom);
        };
        connect(mode, &QComboBox::currentIndexChanged, &dialog, selectMode);
        selectMode();
        misc->addStretch();
        connect(debug, &QPushButton::clicked, &dialog, [&] { SessionDiagnostics::show(&dialog); });
        const bool stale = flag(state, "devicesStale");
        const bool shared = stale ? flag(state, "cachedSharing")
                                  : local.value("sharingPreference").toBool(flag(local, "sharing"));
        auto *share = new QCheckBox("允许同账号设备访问本机");
        share->setChecked(shared);
        share->setEnabled(!stale && (shared || flag(local, "online")));
        security->addWidget(share);
        if (!share->isEnabled()) {
            auto *reason = new QLabel(stale
                ? "账号服务暂不可用，连接恢复后可更改本机访问设置。"
                : local.isEmpty()
                ? "尚未获取本机设备信息，请刷新设备列表后重试。"
                : "本机当前离线，恢复在线后即可开启访问。");
            reason->setProperty("type", "error");
            reason->setWordWrap(true);
            security->addWidget(reason);
        }
#ifdef __APPLE__
        auto *permissions = new QPushButton("检查系统权限…");
        permissions->setVisible(shared && !macHostPermissionsReady());
        security->addWidget(permissions);
        connect(permissions, &QPushButton::clicked, &dialog, [&] {
            if (configureMacHostPermissions(&dialog)) permissions->hide();
        });
#endif

        if (!beforeLogin && !user.isEmpty()) {
            const bool configured = flag(clientLock(), "configured");
            auto *edit = new QPushButton(configured ? "修改锁定密码…" : "设置锁定密码…");
            edit->setEnabled(!clientLock().isEmpty());
            security->addSpacing(12);
            security->addWidget(edit, 0, Qt::AlignLeft);
            security->addWidget(plainLabel(clientLock().isEmpty()
                ? "请升级服务器以使用客户端锁定。"
                : "锁定后无法查看设备或更改设置，已开启的同账号访问不受影响。"));
            connect(edit, &QPushButton::clicked, &dialog, [this, &dialog, edit] {
                askLockPassword(&dialog, flag(clientLock(), "configured") ? ClientLock::Mode::Change : ClientLock::Mode::Set);
                if (lockPrompt) connect(lockPrompt, &QDialog::accepted, edit, [edit] { edit->setText("修改锁定密码…"); });
            });
        }
        security->addStretch();
        auto *buttons = new QDialogButtonBox(QDialogButtonBox::Save | QDialogButtonBox::Cancel);
        auto *save = buttons->button(QDialogButtonBox::Save);
        save->setProperty("kind", "primary");
        save->setText("保存");
        save->setEnabled(false);
        buttons->button(QDialogButtonBox::Cancel)->setText("关闭");
        const auto updateSave = [=] {
            bool changed = share->isChecked() != shared || prefs.mode != mode->currentData().toString()
                || (mode->currentData() == "custom" && prefs.address != proxyAddress->text().trimmed());
#ifdef Q_OS_WIN
            changed |= audio->currentData().toByteArray() != savedAudio;
#endif
            changed |= initialKeyboard.mapping != keyboard->prefs.mapping
                || initialKeyboard.localShortcuts != keyboard->prefs.localShortcuts;
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
            changed |= startup->checkState() != initialStartup;
#endif
            save->setEnabled(changed);
        };
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
        connect(startup, &QCheckBox::clicked, &dialog, updateSave);
#endif
        keyboard->changed = updateSave;
        connect(mode, &QComboBox::currentIndexChanged, &dialog, updateSave);
        connect(proxyAddress, &QLineEdit::textChanged, &dialog, updateSave);
        connect(share, &QCheckBox::toggled, &dialog, updateSave);
#ifdef Q_OS_WIN
        connect(audio, &QComboBox::currentIndexChanged, &dialog, updateSave);
#endif
        connect(buttons, &QDialogButtonBox::accepted, &dialog, [&] {
            if (locked()) return;
#ifdef Q_OS_WIN
            const auto audioMode = audio->currentData().toByteArray();
            if (!audioMode.isEmpty() && audioMode != savedAudio && !checkAudio()) {
                tabs->setCurrentWidget(audioPage);
                return;
            }
#endif
            const NetworkPreferences next{mode->currentData().toString(),
                mode->currentData() == "custom" ? proxyAddress->text().trimmed() : prefs.address};
            if (!next.valid()) {
                tabs->setCurrentWidget(networkPage);
                proxyAddress->setFocus();
                QMessageBox::warning(&dialog, "代理地址", "请输入带协议和端口的代理地址，例如 socks5://127.0.0.1:1080。");
                return;
            }
#ifdef __APPLE__
            // Check once when enabling sharing, before persisting any settings.
            if (!shared && share->isChecked() && !configureMacHostPermissions(&dialog))
                return;
#endif
            if ((prefs.mode != next.mode || prefs.address != next.address) && !next.save()) {
                QMessageBox::warning(&dialog, "网络设置", "无法保存代理设置，请检查目录权限。");
                return;
            }
#ifdef Q_OS_WIN
            if (audioMode != savedAudio) {
                QSaveFile file(audioFlag);
                const bool saved = audioMode.isEmpty() ? QFile::remove(audioFlag)
                    : audioDir.mkpath(".") && file.open(QIODevice::WriteOnly)
                        && file.write(audioMode) == audioMode.size() && file.commit();
                if (!saved) {
                    QMessageBox::warning(&dialog, "虚拟音频", "无法保存虚拟音频设置，请检查目录权限。");
                    return;
                }
            }
#endif
            if ((initialKeyboard.mapping != keyboard->prefs.mapping
                 || initialKeyboard.localShortcuts != keyboard->prefs.localShortcuts) && !keyboard->prefs.save()) {
                QMessageBox::warning(&dialog, "键盘设置", "无法保存键盘设置，请检查目录权限。");
                return;
            }
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
            QString startupError;
            if (startup->checkState() != initialStartup && !DesktopStartup::setEnabled(startup->isChecked(), &startupError)) {
                QMessageBox::warning(&dialog, "开机自启动", startupError.isEmpty()
                    ? QStringLiteral("无法更新当前用户的登录启动项。") : startupError);
                return;
            }
#endif
            dialog.accept();
        });
        connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
        layout->addWidget(buttons);
        const auto fitPage = [tabs, keyboardScroll, keyboard, layout, buttons, &dialog] {
            auto *page = tabs->currentWidget();
            const int contentHeight = page == keyboardScroll ? keyboard->sizeHint().height() : page->sizeHint().height();
            const auto margins = layout->contentsMargins();
            const int chrome = margins.top() + margins.bottom() + layout->spacing()
                + buttons->sizeHint().height() + tabs->tabBar()->sizeHint().height() + 8;
            dialog.resize(dialog.width(), qBound(190, chrome + contentHeight, 620));
        };
        connect(tabs, &QTabWidget::currentChanged, &dialog, fitPage);
        connect(mode, &QComboBox::currentIndexChanged, &dialog, fitPage);
        fitPage();

        if (dialog.exec() == QDialog::Accepted && share->isChecked() != shared)
            request({{"action", "setSharing"}, {"enabled", share->isChecked()}});
    }

    void detailsDialog(QString id)
    {
        const auto current = device(id);
        if (busy || locked() || current.isEmpty())
            return;
        QDialog dialog(this);
        dialog.setWindowTitle("设备详情");
        dialog.setMinimumWidth(420);
        auto *layout = new QVBoxLayout(&dialog);
        setMargins(layout);
        layout->addWidget(plainLabel(platformName(value(current, "platform")) + " · " +
                                     value(current, "arch") + " · " + status(current)));
        auto *form = new QFormLayout;
        const auto original = value(current, "name");
        auto *name = new QLineEdit(original);
        form->addRow("设备名称", name);
        layout->addLayout(form);
        auto *buttons = new QDialogButtonBox(QDialogButtonBox::Save | QDialogButtonBox::Cancel);
        auto *save = buttons->button(QDialogButtonBox::Save);
        save->setProperty("kind", "primary");
        save->setText("保存名称");
        save->setEnabled(false);
        buttons->button(QDialogButtonBox::Cancel)->setText("关闭");
        if (id != value(account(), "deviceId")) {
            auto *remove = buttons->addButton("移除设备", QDialogButtonBox::DestructiveRole);
            remove->setProperty("kind", "danger");
            connect(remove, &QPushButton::clicked, &dialog, [&dialog] {
                QMessageBox confirm(QMessageBox::Question, "移除设备？",
                                    "移除后，该设备的登录和远控会话将失效。", QMessageBox::NoButton, &dialog);
                auto *yes = confirm.addButton("移除", QMessageBox::DestructiveRole);
                auto *cancel = confirm.addButton("取消", QMessageBox::RejectRole);
                confirm.setDefaultButton(cancel);
                confirm.exec();
                if (confirm.clickedButton() == yes)
                    dialog.done(2);
            });
        }
        connect(name, &QLineEdit::textChanged, &dialog, [=](const QString &input) {
            const auto trimmed = input.trimmed();
            save->setEnabled(!trimmed.isEmpty() && trimmed.toUcs4().size() <= 64 && trimmed != original);
        });
        connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
        connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
        layout->addWidget(buttons);
        name->selectAll();

        const int choice = dialog.exec();
        if (choice == 2)
            request({{"action", "remove"}, {"device", id}});
        else if (choice == QDialog::Accepted)
            request({{"action", "rename"}, {"device", id}, {"name", name->text().trimmed()}});
    }

    bool startupLogin = true;
    bool autoLogin = false;
    bool wakePending = false;
    bool waking = false;
    int fastRefreshes = 0;
    int autoLoginDelay = 2000;
    QString pendingAction;
    QString powerTarget, powerTitle;
    QLabel *powerToast = new QLabel(this);
    QTimer powerToastTimer;
    bool quitRequested = false;
    QProcess core;
    QTimer poll;
    QTimer autoLoginTimer;
    QTimer wallpaperTimer;
    QFutureWatcher<QByteArray> wallpaperJob;
    QJsonObject wallpaperAccount;
    QString coverDevice;
    QString coverVersion;
    DeviceCover *banner;
    QJsonObject state;
    QJsonArray renderedDevices;
    QString renderedLocal;
    QString selected;
    QString errorText;
    bool busy = false;
    bool closing = false;
    bool resolvingNetwork = false;
    bool loginIdentityLoaded = false;

    QStackedWidget *pages;
    ClientLock::Page *lockPage;
    QPointer<ClientLock::Prompt> lockPrompt;
    QAction *lockAction;
    QList<QAction *> quitActions;
    QLineEdit *server;
    QLineEdit *username;
    QLineEdit *password;
    QPushButton *login;
    QPushButton *qrLogin;
    QPointer<QDialog> qrDialog;
    QLabel *qrStatus = nullptr;
    QPushButton *qrAccept = nullptr;
    QTimer qrTimer;
    QPushButton *loginElevate;
    QLabel *loginNotice;
    QProgressBar *progress;
    QAction *elevate;
    QPushButton *refresh;
    WirelessDisplay *wirelessDisplay;
    QPushButton *settings;
    QAction *logout;
    QLabel *workspaceNotice;
    QListWidget *navigation;
    QStackedWidget *content;
    QLabel *noDevices;
    QTreeWidget *tree;
    QList<QToolButton *> directoryDetails;
    ElidedLabel *deviceTitle;
    QLabel *deviceStatus;
    QLabel *sharingNotice;
    QPushButton *detail;
    QToolButton *addShortcut;
    QToolButton *emptyShortcut;
    QLabel *plusImage;
    QPushButton *editShortcuts;
    std::array<QPushButton *, modes.size()> toolButtons;
    ToolLayout *appGrid;
    QString displayedAppKey;
    QJsonArray displayedApps;
    ToolLayout *toolGrid;
    QList<size_t> toolOrder;
    QSettings toolSettings{QSettings::IniFormat, QSettings::UserScope, "MeetDesk", "desktop-tools"};
};

} // namespace

int main(int argc, char **argv)
{
#ifdef Q_OS_WIN
    SetPriorityClass(GetCurrentProcess(), ABOVE_NORMAL_PRIORITY_CLASS);
    SetProcessShutdownParameters(0x100, 0);
#endif
#ifdef Q_OS_MACOS
    qputenv("QT_MAC_DISABLE_FOREGROUND_APPLICATION_TRANSFORM", "1");
#endif
    QApplication app(argc, argv);
#ifdef Q_OS_MACOS
    setMeetDeskMacSessionActivationPolicy();
#endif
    app.setApplicationName("MeetDesk");
#ifdef Q_OS_WIN
    app.setWindowIcon(QIcon(":/icons/MeetDesk.png"));
#endif
    auto arguments = QCoreApplication::arguments().mid(1);
    const bool sessionMode = arguments.value(0) == "--meetdesk-session";
#ifdef Q_OS_WIN
    // Both the logon task and legacy Run entries pass --background.
    if (arguments == QStringList{"--installed-logon"}) {
        if (!DesktopStartup::installedClient() || !DesktopStartup::enabled()) return 0;
        arguments = QStringList{"--background"};
    }
    if (!DesktopStartup::installedClient() && !sessionMode && arguments.contains("--background")) {
        bool known = false;
        if (!DesktopStartup::elevatedAdministrator(&known)) {
            if (!known) return 1;
            return DesktopStartup::relaunchAsAdministrator() ? 0 : 1;
        }
    }
#endif
    if (arguments == QStringList{"--diagnostics-json"}) {
        QJsonArray screens;
        for (auto *screen : app.screens())
            screens.append(QJsonObject{{"name", screen->name()}, {"width", screen->size().width()},
                {"height", screen->size().height()}, {"scale", screen->devicePixelRatio()},
                {"refreshHz", screen->refreshRate()}});
        const auto logs = SessionDiagnostics::directory();
        QJsonObject report{{"system", QSysInfo::prettyProductName()}, {"qt", qVersion()},
            {"screens", screens}, {"logDirectory", logs.absolutePath()},
            {"sessionLogging", logs.exists("enabled")}};
#ifdef Q_OS_WIN
        const QDir drivers(app.applicationDirPath() + "/display-driver");
        QProcess audioStatus;
        auto engine = app.applicationDirPath() + "/meetdesk-rustdesk.exe";
        if (!QFile::exists(engine)) engine = app.applicationDirPath() + "/meetdesk-native.exe";
        audioStatus.start(engine, {"--virtual-audio-status"});
        if (audioStatus.waitForFinished(4000) && audioStatus.exitCode() == 0) {
            const auto status = QJsonDocument::fromJson(audioStatus.readAllStandardOutput());
            if (status.isObject()) report.insert("virtualAudioEndpoints", status.object());
        }
        report.insert("virtualAudioEnabled", logs.exists("meetdesk-vb-cable"));
        report.insert("driverFiles", QJsonArray::fromStringList(drivers.entryList(
            {"*.inf", "*.dll", "*.cat"}, QDir::Files)));
#endif
        QFile output;
        if (!output.open(stdout, QIODevice::WriteOnly)) return 1;
        const auto json = QJsonDocument(report).toJson();
        return output.write(json) == json.size() && output.flush() ? 0 : 1;
    }
    applyMeetDeskStyle();
    if (sessionMode) {
        if (arguments.size() < 3 || arguments.size() > 4 || !arguments[2].startsWith("device:"))
            return 2;
        QString controlWindow;
        if (arguments.size() == 4) {
            const QString prefix = "control-window:";
            if (arguments[1] != "control" || !arguments[3].startsWith(prefix))
                return 2;
            controlWindow = arguments[3].mid(prefix.size());
        }
        return runSessionWindow(arguments[1], arguments[2].mid(7), controlWindow);
    }
    // Session windows are child processes and do not receive the desktop arguments.
    const auto directory = QFileInfo(NetworkPreferences::fileName()).absoluteDir();
    qputenv("MEETDESK_KEYBOARD_SETTINGS", directory.filePath("keyboard.ini").toUtf8());
    bool background = false;
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
    background = arguments.removeAll("--background") > 0;
#endif
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
    // Serialize dashboard startup before creating its core.
    const int dataArg = arguments.indexOf("--data-dir");
    const auto profile = dataArg >= 0 ? QFileInfo(arguments.value(dataArg + 1)).absoluteFilePath() : QString();
    const auto key = QCryptographicHash::hash(profile.toUtf8(), QCryptographicHash::Sha256).toHex().left(16);
    auto endpoint = QDir::temp().filePath("com.meetdesk.dashboard-" + QString::fromLatin1(key));
#ifdef Q_OS_WIN
    DWORD sessionId = 0;
    ProcessIdToSessionId(GetCurrentProcessId(), &sessionId);
    endpoint += "-" + QString::number(sessionId);
    const auto socketName = QStringLiteral("meetdesk-dashboard-") + QString::fromLatin1(
        QCryptographicHash::hash(endpoint.toUtf8(), QCryptographicHash::Sha256).toHex());
    const bool singleDashboard = DesktopStartup::installedClient();
#else
    const auto &socketName = endpoint;
    const bool singleDashboard = true;
#endif
    QLockFile owner(endpoint + ".lock");
    owner.setStaleLockTime(0);
    if (singleDashboard && !owner.tryLock()) {
        if (owner.error() != QLockFile::LockFailedError) return 1;
        if (background) return 0;
        // A simultaneous login launch may still be creating its listener.
        for (int attempt = 0; attempt < 40; ++attempt) {
            QLocalSocket peer;
            peer.connectToServer(socketName);
            if (peer.waitForConnected(100)) return 0;
            if (owner.tryLock()) break;
            QThread::msleep(50);
        }
        if (!owner.isLocked()) return 1;
    }
#ifdef Q_OS_WIN
    // A Start menu launch may be the first launch when logon startup is disabled.
    if (singleDashboard && !background && DesktopStartup::hasLinkedAdministratorToken()) {
        owner.unlock();
        return DesktopStartup::relaunchAsAdministrator() ? 0 : 1;
    }
#endif
    QLocalServer dashboard;
    dashboard.setSocketOptions(QLocalServer::UserAccessOption);
    if (singleDashboard) {
        QLocalServer::removeServer(socketName);
        if (!dashboard.listen(socketName)) return 1;
    }
#ifdef Q_OS_MACOS
    setMeetDeskMacDashboardActivationPolicy();
#endif
#endif
    DesktopWindow window(arguments);
#ifdef Q_OS_WIN
    // Upgrade an existing login entry only when this installation was launched in the background.
    if (background) {
        const auto legacy = QSettings(DesktopStartup::runKey, QSettings::NativeFormat).value("MeetDesk").toString();
        if (DesktopStartup::matchesBackgroundEntry(legacy))
            QTimer::singleShot(0, &window, [] { DesktopStartup::setEnabled(true); });
    }
#endif
#if defined(Q_OS_WIN) || defined(Q_OS_MACOS)
    QObject::connect(&dashboard, &QLocalServer::newConnection, &window, [&] {
        while (auto *peer = dashboard.nextPendingConnection()) peer->deleteLater();
        window.showDesktop();
    });
#endif
    if (!background) window.show();
#ifdef Q_OS_WIN
    // The logon trigger can precede Explorer. Qt adds the icon when the tray appears.
    else if (!QSystemTrayIcon::isSystemTrayAvailable()) {
        QTimer::singleShot(30000, &window, [&window] {
            if (!QSystemTrayIcon::isSystemTrayAvailable()) window.show();
        });
    }
#endif
    return app.exec();
}
