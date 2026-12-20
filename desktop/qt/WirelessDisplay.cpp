#include "WirelessDisplay.h"
#include "ControlMenuIcons.h"
#include "ElidedLabel.h"

#include <QButtonGroup>
#include <QDesktopServices>
#include <QHBoxLayout>
#include <QMessageBox>
#include <QOperatingSystemVersion>
#include <QPainterPath>
#include <QProcess>
#include <QPushButton>
#include <QScreen>
#include <QScrollArea>
#include <QScrollBar>
#include <QStandardPaths>
#include <QToolButton>
#include <QUrl>
#include <iterator>

namespace {

#ifdef Q_OS_LINUX
bool waylandSession()
{
    const auto session = qEnvironmentVariable("XDG_SESSION_TYPE").toLower();
    return session == "wayland" || (session != "x11" && !qEnvironmentVariableIsEmpty("WAYLAND_DISPLAY"));
}
#endif

bool openDisplaySettings()
{
#ifdef Q_OS_WIN
    return QDesktopServices::openUrl(QUrl("ms-settings:display"));
#elif defined(Q_OS_MACOS)
    if (QOperatingSystemVersion::current().majorVersion() >= 13 &&
        QDesktopServices::openUrl(QUrl("x-apple.systempreferences:com.apple.Displays-Settings.extension")))
        return true;
    return QDesktopServices::openUrl(QUrl("x-apple.systempreferences:com.apple.preference.displays"));
#else
    auto desktop = (qEnvironmentVariable("XDG_CURRENT_DESKTOP") + ":" +
                    qEnvironmentVariable("DESKTOP_SESSION")).toLower();
    if (desktop.contains("plasma")) desktop += ":kde";
    static const struct { const char *desktop, *program, *panel; } panels[] = {
        {"kde", "kcmshell6", "kcm_kscreen"}, {"kde", "kcmshell5", "kcm_kscreen"},
        {"xfce", "xfce4-display-settings", ""}, {"cinnamon", "cinnamon-settings", "display"},
        {"mate", "mate-display-properties", ""}, {"lxqt", "lxqt-config-monitor", ""},
        {"gnome", "gnome-control-center", "display"}
    };
    // Prefer the current desktop even if several control centers are installed.
    for (bool preferred : {true, false}) {
        for (const auto &entry : panels) {
            if (desktop.contains(entry.desktop) != preferred) continue;
            const auto executable = QStandardPaths::findExecutable(entry.program);
            if (!executable.isEmpty() && QProcess::startDetached(executable,
                *entry.panel ? QStringList{entry.panel} : QStringList{})) return true;
        }
    }
    return false;
#endif
}

constexpr struct {
    const char *value;
    const char *label;
    QPoint offset;
} positions[] = {
    {"left", "左侧", {-1, 0}}, {"right", "右侧", {1, 0}},
    {"above", "上方", {0, -1}}, {"below", "下方", {0, 1}}
};

// Keep the host outlined and the smaller, movable display filled.
QIcon positionIcon(QPoint offset)
{
    QPixmap image(56, 44);
    image.setDevicePixelRatio(2);
    image.fill(Qt::transparent);
    QPainter painter(&image);
    painter.setRenderHint(QPainter::Antialiasing);
    const auto palette = qApp->palette();
    const bool horizontal = offset.x() != 0;
    const QPointF center(14, 11);
    QRectF host(0, 0, 15, 10);
    host.moveCenter(center - offset * (horizontal ? 5 : 4));
    painter.setPen(QPen(palette.color(QPalette::PlaceholderText), 1.4));
    painter.drawRoundedRect(host, 1.6, 1.6);
    QRectF panel = horizontal ? QRectF(0, 0, 7, 11) : QRectF(0, 0, 12, 6);
    panel.moveCenter(center + offset * (horizontal ? 9 : 7));
    painter.setPen(Qt::NoPen);
    painter.setBrush(palette.color(QPalette::Link));
    painter.drawRoundedRect(panel, 1.5, 1.5);
    return QIcon(image);
}

QFrame *divider()
{
    auto *line = new QFrame;
    line->setObjectName("toolDivider");
    line->setFixedHeight(1);
    return line;
}

bool inProgress(const QString &state)
{
    return state == "pending" || state == "connecting" || state == "connected";
}

QString statusText(const QJsonObject &link, bool online)
{
    const auto state = link["state"].toString();
    if (state == "pending") return "等待移动设备确认";
#ifdef Q_OS_LINUX
    if (state == "connecting" && waylandSession()) return "请在电脑上允许共享虚拟屏和远程交互";
#endif
    if (state == "connecting") return "正在连接…";
    if (state == "connected") return "已连接";
    if (state == "declined") return "对方已拒绝";
    if (state == "failed") return "连接失败";
    if (state == "expired") return "邀请已过期";
    if (link.isEmpty()) return "请升级账号服务";
    if (!online) return "离线";
    if (!link["ready"].toBool()) return "请在移动设备上打开 MeetDesk";
    return {};
}

} // namespace

WirelessDisplay::WirelessDisplay(QWidget *parent)
    : QDialog(parent, Qt::Popup | Qt::FramelessWindowHint | Qt::NoDropShadowWindowHint)
{
    setAttribute(Qt::WA_TranslucentBackground);
    setWindowTitle("无线副屏");
    setObjectName("displayPopup");
    button = new QToolButton(parent);
    button->setObjectName("wirelessDisplay");
    button->setIcon(bundledControlIcon("wireless_display_20"));
    button->setIconSize({21, 21});
    button->setFixedSize(34, 32);
    button->setAccessibleName("无线副屏");
    button->setCursor(Qt::PointingHandCursor);
    connect(button, &QToolButton::clicked, this, [this] {
        if (isVisible()) return hide();
        showError({});
        rebuild();
        show();
        button->setDown(true);
        if (refresh->isEnabled()) submit({{"action", "refresh"}});
    });

    auto *layout = new QVBoxLayout(this);
    layout->setContentsMargins(10, 29, 10, 16);
    layout->setSpacing(0);
    auto *title = new QLabel("无线副屏");
    title->setObjectName("displayTitle");
    title->setContentsMargins(16, 0, 16, 5);
    layout->addWidget(title);
    QString description = "可将移动设备扩展为本机的可触控副屏。请在手机或平板上打开 MeetDesk，登录同一账号。";
#ifdef Q_OS_LINUX
    description += waylandSession() ? "连接时会自动创建虚拟屏，请在系统弹窗中允许远程交互。"
                                    : "X11 连接时会自动扩展桌面，断开后恢复原布局。";
#endif
    auto *hint = new QLabel(description);
    hint->setProperty("type", "status");
    hint->setWordWrap(true);
    hint->setContentsMargins(16, 0, 16, 12);
    layout->addWidget(hint);
    layout->addWidget(divider());
    auto *header = new QHBoxLayout;
    header->setContentsMargins(16, 5, 10, 5);
    auto *available = new QLabel("可连接设备");
    available->setObjectName("displaySection");
    header->addWidget(available, 1);
    refresh = new QToolButton;
    refresh->setAccessibleName("刷新可连接设备");
    refresh->setToolTip("刷新");
    refresh->setIcon(bundledControlIcon("refresh_20"));
    refresh->setIconSize({16, 16});
    refresh->setFixedSize(28, 28);
    refresh->setCursor(Qt::PointingHandCursor);
    header->addWidget(refresh);
    connect(refresh, &QToolButton::clicked, this, [this] {
        showError({});
        submit({{"action", "refresh"}});
    });
    layout->addLayout(header);
    alert = new QLabel;
    alert->setProperty("type", "error");
    alert->setContentsMargins(16, 0, 16, 8);
    alert->setTextFormat(Qt::PlainText);
    alert->setWordWrap(true);
    alert->hide();
    layout->addWidget(alert);
    list = new QScrollArea;
    list->setFrameShape(QFrame::NoFrame);
    list->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    list->setWidgetResizable(true);
    layout->addWidget(list);
    layout->addWidget(divider());
    auto systemSettings = [this](const QString &label, const QString &name) {
        auto *link = new QPushButton(label);
        link->setObjectName(name);
        link->setToolTip("打开系统显示器设置，调整副屏位置与方向");
        link->setCursor(Qt::PointingHandCursor);
        link->setAutoDefault(false);
        connect(link, &QPushButton::clicked, this, [this] {
            hide();
            if (!openDisplaySettings())
                QMessageBox::warning(parentWidget(), "布局方向", "无法打开显示器设置。请在系统设置中手动调整显示器的排列与方向。");
        });
        return link;
    };
    settings = systemSettings("布局方向", "displayLayout");
    layout->addWidget(settings);

    directionPicker = new QWidget;
    directionPicker->hide();
    directionPicker->setAccessibleName("副屏布局方向");
    auto *picker = new QVBoxLayout(directionPicker);
    picker->setContentsMargins(16, 6, 16, 9);
    picker->setSpacing(5);
    auto *heading = new QHBoxLayout;
    auto *label = new QLabel("布局方向");
    label->setObjectName("displaySection");
    heading->addWidget(label, 1);
    heading->addWidget(systemSettings("系统显示设置", "displaySettings"));
    picker->addLayout(heading);
    auto *choices = new QHBoxLayout;
    choices->setSpacing(6);
    directions = new QButtonGroup(this);
    for (int i = 0; i < int(std::size(positions)); ++i) {
        auto *choice = new QToolButton;
        choice->setObjectName("displayDirection");
        choice->setText(positions[i].label);
        choice->setAccessibleName(QString("副屏在桌面%1").arg(choice->text()));
        choice->setToolTip(QString("将副屏放在桌面%1").arg(choice->text()));
        choice->setToolButtonStyle(Qt::ToolButtonTextUnderIcon);
        choice->setIconSize({28, 22});
        choice->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
        choice->setCheckable(true);
        choice->setFocusPolicy(Qt::StrongFocus);
        choice->setCursor(Qt::PointingHandCursor);
        directions->addButton(choice, i);
        choices->addWidget(choice, 1);
    }
    connect(directions, &QButtonGroup::idClicked, this, [this](int id) {
        if (currentDirection < 0 || id == currentDirection) return;
        // The host may reject a placement. Keep the confirmed choice until it replies.
        directions->button(currentDirection)->setChecked(true);
        directions->button(id)->setFocus(Qt::OtherFocusReason);
        showError({});
        submit({{"action", "setDisplayDirection"}, {"direction", positions[id].value}});
    });
    picker->addLayout(choices);
    layout->addWidget(directionPicker);
}

void WirelessDisplay::updateDevices(const QJsonArray &devices, const QString &local, bool busy, bool stale,
                                    const QString &direction)
{
    button->setVisible(!local.isEmpty());
    if (local.isEmpty()) hide();
    const bool hadPicker = currentDirection >= 0;
    currentDirection = -1;
    for (int i = 0; i < int(std::size(positions)); ++i) {
        if (direction == positions[i].value) currentDirection = i;
    }
    const bool hasPicker = currentDirection >= 0;
    settings->setVisible(!hasPicker);
    directionPicker->setVisible(hasPicker);
    if (hasPicker) {
        directions->button(currentDirection)->setChecked(true);
        // A bridge round trip temporarily disables the choices, which would
        // otherwise send keyboard focus back to the first control on every poll.
        auto *focused = qobject_cast<QAbstractButton *>(focusWidget());
        if (busy && focused && focused->group() == directions)
            focusedDirection = directions->id(focused);
        for (auto *choice : directions->buttons()) choice->setEnabled(!busy);
        if (!busy && focusedDirection >= 0 && isVisible())
            directions->button(focusedDirection)->setFocus(Qt::OtherFocusReason);
    }
    if (!busy || !hasPicker) focusedDirection = -1;
    QJsonArray nextReady, nextOther;
    bool online = false, sharing = false;
    active = waiting = false;
    for (const auto &entry : devices) {
        const auto device = entry.toObject();
        if (device["id"].toString() == local) {
            online = device["online"].toBool();
            sharing = device["sharing"].toBool();
            continue;
        }
        const auto platform = device["platform"].toString();
        if (platform != "ios" && platform != "android") continue;
        const auto link = device["wirelessDisplay"].toObject();
        const auto state = link["state"].toString();
        const bool current = inProgress(state);
        active |= current;
        waiting |= current && state != "connected";
        // Only fields rendered in the popup should invalidate a focused row.
        const QJsonObject row{{"id", device["id"]}, {"platform", platform}, {"name", device["name"]},
                              {"online", device["online"]}, {"link", link}};
        if (current) nextReady.prepend(row);
        else if (device["online"].toBool() && link["ready"].toBool()) nextReady.append(row);
        else nextOther.append(row);
    }
    const QString reason = active ? QString() : stale || !online ? "本机离线，请检查网络后刷新。" :
                           !sharing ? "请先在「设置 > 安全」中允许同账号设备访问本机。" : "";
    const bool changed = ready != nextReady || other != nextOther || blocker != reason;
    ready = nextReady;
    other = nextOther;
    blocker = reason;
    button->setToolTip(waiting ? "无线副屏 · 正在连接" : active ? "无线副屏 · 已连接" : "无线副屏");
    if (changed)
        button->setIcon(bundledControlIcon("wireless_display_20", true,
                        active ? palette().color(QPalette::Link) : QColor()));
    if ((changed || hadPicker != hasPicker) && isVisible()) rebuild();
    refresh->setEnabled(!busy);
    for (auto *action : list->findChildren<QPushButton *>("displayAction"))
        action->setEnabled(!busy && blocker.isEmpty());
}

void WirelessDisplay::showError(const QString &message)
{
    alert->setText(message);
    alert->setVisible(!message.isEmpty());
    if (isVisible()) place();
}

void WirelessDisplay::rebuild()
{
    if (currentDirection >= 0) {
        for (auto *choice : directions->buttons())
            choice->setIcon(positionIcon(positions[directions->id(choice)].offset));
    }
    const int scroll = list->verticalScrollBar()->value();
    if (auto *old = list->takeWidget()) {
        old->hide();
        old->deleteLater();
    }
    auto *body = new QWidget;
    body->setObjectName("displayDevices");
    auto *rows = new QVBoxLayout(body);
    rows->setContentsMargins(0, 0, 0, 6);
    rows->setSpacing(0);
    auto addHint = [rows](const QString &text) {
        auto *label = new QLabel(text);
        label->setProperty("type", "status");
        label->setWordWrap(true);
        label->setContentsMargins(16, 2, 16, 9);
        rows->addWidget(label);
    };
    auto addRow = [this, rows](const QJsonObject &device, bool available) {
        const auto name = device["name"].toString();
        const auto link = device["link"].toObject();
        const auto state = link["state"].toString();
        const bool current = inProgress(state);
        auto *row = new QHBoxLayout;
        row->setContentsMargins(16, 5, 14, 5);
        row->setSpacing(9);
        const auto icon = QString(":/session/%1_%2_20.svg").arg(device["platform"].toString() == "ios" ? "ios_phone" : "an_phone",
                                                                available ? "online" : "offline");
        auto *symbol = new QLabel;
        symbol->setPixmap(QIcon(icon).pixmap(QSize(24, 24), devicePixelRatioF()));
        row->addWidget(symbol);
        auto *info = new QVBoxLayout;
        info->setSpacing(2);
        auto *title = new ElidedLabel(name);
        title->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        info->addWidget(title);
        const auto status = statusText(link, device["online"].toBool());
        if (!status.isEmpty()) {
            auto *detail = new QLabel(status);
            detail->setProperty("type", "status");
            info->addWidget(detail);
        }
        row->addLayout(info, 1);
        if (available && (current ? !link["id"].toString().isEmpty() : !active)) {
            auto *action = new QPushButton(state == "connected" ? "断开" : current ? "取消" :
                                           status.isEmpty() ? "连接" : "重试");
            action->setAutoDefault(false);
            action->setAccessibleName(action->text() + " " + name);
            action->setObjectName("displayAction");
            action->setCursor(Qt::PointingHandCursor);
            action->setEnabled(refresh->isEnabled() && blocker.isEmpty());
            connect(action, &QPushButton::clicked, this, [this, current, link, device] {
                showError({});
                if (current) submit({{"action", "stopDisplay"}, {"id", link["id"]}});
                else submit({{"action", "inviteDisplay"}, {"device", device["id"]}});
            });
            row->addWidget(action);
        }
        rows->addLayout(row);
    };
    if (!blocker.isEmpty()) addHint(blocker);
    if (ready.isEmpty() && blocker.isEmpty()) addHint("暂无可连接的移动设备");
    for (const auto &entry : ready) addRow(entry.toObject(), true);
    if (!other.isEmpty()) {
        rows->addSpacing(5);
        rows->addWidget(divider());
        auto *toggle = new QToolButton;
        toggle->setObjectName("displayOther");
        toggle->setText("其他设备");
        toggle->setFixedHeight(32);
        toggle->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
        toggle->setArrowType(expanded ? Qt::DownArrow : Qt::RightArrow);
        toggle->setCursor(Qt::PointingHandCursor);
        toggle->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
        connect(toggle, &QToolButton::clicked, this, [this] {
            expanded = !expanded;
            rebuild();
        });
        rows->addWidget(toggle);
        if (expanded)
            for (const auto &entry : other) addRow(entry.toObject(), false);
    }
    list->setWidget(body);
    place();
    list->verticalScrollBar()->setValue(scroll);
}

void WirelessDisplay::place()
{
    const auto anchor = button->mapToGlobal(QPoint(button->width() / 2, button->height()));
    const auto bounds = button->screen()->availableGeometry();
    const auto window = parentWidget()->geometry();
    const int width = qMin(324, bounds.width());
    const auto *rows = list->widget()->layout();
    const int rowHeight = rows->hasHeightForWidth() ? rows->totalHeightForWidth(width - 20) : rows->sizeHint().height();
    list->widget()->setMinimumHeight(rowHeight);
    list->setFixedHeight(qMin(rowHeight, 290));
    const int below = qMin(window.bottom(), bounds.bottom()) - anchor.y() + 4;
    const int excess = layout()->totalHeightForWidth(width) - qMin(qMax(below, 272), bounds.height());
    if (excess > 0) list->setFixedHeight(qMax(48, list->height() - excess));
    setFixedSize(width, layout()->totalHeightForWidth(width));
    const int right = qMin(window.right(), bounds.right());
    const int x = qMax(bounds.left(), qMin(anchor.x() - width / 2, right - width + 1));
    const int y = qMin(anchor.y() - 4, bounds.bottom() - height() + 1);
    arrow = y >= anchor.y() - 4 ? qBound(32, anchor.x() - x, width - 32) : 0;
    move(x, qMax(bounds.top(), y));
    update();
}

void WirelessDisplay::paintEvent(QPaintEvent *)
{
    QPainter painter(this);
    painter.setRenderHint(QPainter::Antialiasing);
    QPainterPath card;
    card.addRoundedRect(QRectF(rect()).adjusted(9, 16, -9, -10), 16, 16);
    if (arrow) {
        QPainterPath tip;
        tip.moveTo(arrow - 10, 17);
        tip.lineTo(arrow, 7);
        tip.lineTo(arrow + 10, 17);
        tip.closeSubpath();
        card = card.united(tip);
    }
    for (int i = 8; i > 0; --i) {
        painter.setPen(QPen(QColor(7, 21, 44, 10 - i), i * 2, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
        painter.drawPath(card.translated(0, 2));
    }
    painter.setPen(palette().color(QPalette::Highlight));
    painter.setBrush(palette().base());
    painter.drawPath(card);
}

void WirelessDisplay::hideEvent(QHideEvent *event)
{
    focusedDirection = -1;
    setAttribute(Qt::WA_NoMouseReplay, button->underMouse());
    button->setDown(false);
    QDialog::hideEvent(event);
}
