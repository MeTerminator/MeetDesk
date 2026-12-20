#include "ClientLock.h"

#include <QDialogButtonBox>
#include <QFormLayout>
#include <QLabel>
#include <QLineEdit>
#include <QPainter>
#include <QPainterPath>
#include <QPushButton>
#include <QVBoxLayout>

namespace ClientLock {

static QString masked(const QString &username)
{
    const auto chars = username.trimmed().toStdU32String();
    if (chars.size() < 3) return QStringLiteral("******");
    const auto prefix = chars.size() >= 8 ? 3 : 1;
    const auto suffix = chars.size() >= 8 ? 2 : 1;
    return QString::fromUcs4(chars.data(), prefix) + QStringLiteral("******") +
           QString::fromUcs4(chars.data() + chars.size() - suffix, suffix);
}

Page::Page()
{
    title = new QLabel("客户端已锁定", this);
    description = new QLabel("防止客户端设置被修改，保障数据与使用安全", this);
    identity = new QLabel(this);
    status = new QLabel(this);
    for (auto *label : {title, description, identity, status}) {
        label->setAlignment(Qt::AlignCenter);
        label->setTextFormat(Qt::PlainText);
    }
    title->setStyleSheet("color:#142437; font-size:30px; font-weight:700;");
    description->setStyleSheet("color:#51667e; font-size:16px;");
    identity->setStyleSheet("color:#162941; font-size:22px; font-weight:650;");
    status->setStyleSheet("color:#475e78; font-size:14px;");
    unlock = new QPushButton("立即解锁", this);
    unlock->setCursor(Qt::PointingHandCursor);
    unlock->setStyleSheet(R"(
        QPushButton { color:white; background:#3272ed; font-size:18px; font-weight:500;
                      border:2px solid transparent; border-radius:7px; padding:0; }
        QPushButton:hover { background:#2162dc; }
        QPushButton:pressed { background:#1b54bf; }
        QPushButton:focus { border-color:#1d56bc; }
        QPushButton:disabled { background:#7da6ef; color:white; }
    )");
}

void Page::updateState(const QString &username, bool signedIn, bool available, const QString &message)
{
    identity->setText(masked(username));
    unlock->setText(signedIn ? "立即解锁" : "验证原账号");
    unlock->setEnabled(available);
    status->setText(message);
}

void Page::resizeEvent(QResizeEvent *)
{
    const int h = qMin(height(), 760);
    const int y = (height() - h) / 2;
    const int center = y + h * 44 / 100;
    title->setGeometry(0, center - 24, width(), 48);
    description->setGeometry(0, center + 23, width(), 28);
    identity->setGeometry(0, y + h * 70 / 100 - 18, width(), 36);
    unlock->setGeometry((width() - 276) / 2, y + h * 83 / 100 - 23, 276, 46);
    status->setGeometry(8, unlock->geometry().bottom() + 7, width() - 16, 26);
}

void Page::paintEvent(QPaintEvent *)
{
    QPainter painter(this);
    QLinearGradient sky(0, 0, width(), height() * 0.45);
    sky.setColorAt(0, QColor("#ecfbff"));
    sky.setColorAt(1, QColor("#d8eaff"));
    painter.fillRect(rect(), sky);
    painter.setRenderHint(QPainter::Antialiasing);
    const int h = qMin(height(), 760);
    painter.translate(width() / 2., (height() - h) / 2. + h * 0.195);
    painter.scale(h / 680., h / 680.);
    QRadialGradient shadow(16, 20, 106);
    shadow.setColorAt(0, QColor(64, 128, 228, 84));
    shadow.setColorAt(1, Qt::transparent);
    painter.setPen(Qt::NoPen);
    painter.setBrush(shadow);
    painter.drawEllipse(QPointF(16, 20), 106, 106);

    QPainterPath shield;
    shield.moveTo(0, -66);
    shield.quadTo(29, -50, 58, -51);
    shield.lineTo(58, 4);
    shield.cubicTo(58, 36, 34, 57, 0, 67);
    shield.cubicTo(-34, 57, -58, 36, -58, 4);
    shield.lineTo(-58, -51);
    shield.quadTo(-29, -50, 0, -66);
    QLinearGradient face(0, -60, 0, 64);
    face.setColorAt(0, QColor("#ffffff"));
    face.setColorAt(1, QColor("#e8f3ff"));
    painter.setBrush(face);
    painter.setPen(QPen(QColor(255, 255, 255, 220), 8, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    painter.drawPath(shield);

    QLinearGradient blue(0, -31, 0, 24);
    blue.setColorAt(0, QColor("#87c8ff"));
    blue.setColorAt(1, QColor("#397bf4"));
    painter.setPen(QPen(blue, 6));
    painter.setBrush(Qt::NoBrush);
    painter.drawRoundedRect(QRectF(-13, -30, 26, 36), 13, 13);
    painter.setPen(Qt::NoPen);
    painter.setBrush(blue);
    painter.drawRoundedRect(QRectF(-23, -10, 46, 34), 5, 5);
    painter.setBrush(Qt::white);
    painter.drawEllipse(QPointF(0, 4), 4, 4);
    painter.drawRoundedRect(QRectF(-1.5, 5, 3, 9), 1.5, 1.5);
}

Prompt::Prompt(QWidget *parent, Mode mode) : QDialog(parent)
{
    setModal(true);
    setAttribute(Qt::WA_DeleteOnClose);
    setMinimumWidth(400);
    const bool creating = mode == Mode::Lock || mode == Mode::Set || mode == Mode::Change;
    setWindowTitle(mode == Mode::Login ? "验证原账号" : mode == Mode::Unlock ? "解锁客户端" :
                   mode == Mode::Change ? "修改锁定密码" : "设置锁定密码");
    auto *layout = new QVBoxLayout(this);
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(14);
    auto *hint = new QLabel(creating ? "锁定密码需为 8–128 个字符。锁定会断开本机发起的连接，保留已开启的被控权限。" :
                            mode == Mode::Login ? "请先使用原账号密码登录，再输入锁定密码解锁。" :
                            "请输入客户端锁定密码。");
    hint->setWordWrap(true);
    layout->addWidget(hint);
    auto *form = new QFormLayout;
    form->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);
    form->setVerticalSpacing(10);
    auto addField = [form](const QString &label) {
        auto *edit = new QLineEdit;
        edit->setEchoMode(QLineEdit::Password);
        edit->setInputMethodHints(Qt::ImhHiddenText | Qt::ImhSensitiveData | Qt::ImhNoPredictiveText);
        form->addRow(label, edit);
        return edit;
    };
    if (mode == Mode::Change) current = addField("原锁定密码");
    password = addField(mode == Mode::Login ? "账号密码" : creating ? "新锁定密码" : "锁定密码");
    if (creating) confirmation = addField("确认密码");
    layout->addLayout(form);
    error = new QLabel;
    error->setTextFormat(Qt::PlainText);
    error->setProperty("type", "error");
    error->setWordWrap(true);
    error->hide();
    layout->addWidget(error);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
    buttons->button(QDialogButtonBox::Cancel)->setText("取消");
    confirm = buttons->addButton(mode == Mode::Login ? "登录" : mode == Mode::Unlock ? "立即解锁" :
                                mode == Mode::Lock ? "设置并锁定" : "保存", QDialogButtonBox::AcceptRole);
    confirm->setProperty("kind", "primary");
    confirm->setDefault(true);
    layout->addWidget(buttons);
    connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
    connect(buttons, &QDialogButtonBox::accepted, this, [this] {
        const auto secret = password->text();
        if (secret.isEmpty() || (current && current->text().isEmpty()))
            return showError("请输入密码。");
        if (confirmation) {
            const auto count = secret.toUcs4().size();
            if (count < 8 || count > 128 || secret.trimmed().isEmpty())
                return showError("锁定密码需为 8–128 个字符，不能全为空白。");
            for (const auto ch : secret)
                if (ch.category() == QChar::Other_Control)
                    return showError("锁定密码不能包含控制字符。");
            if (secret != confirmation->text())
                return showError("两次输入的密码不一致。");
        }
        const auto old = current ? current->text() : QString();
        for (auto *field : {current, password, confirmation})
            if (field) field->clear();
        error->hide();
        submit(secret, old);
    });
}

void Prompt::showError(const QString &message)
{
    error->setText(message);
    error->show();
    (current ? current : password)->setFocus();
}

void Prompt::setBusy(bool busy)
{
    confirm->setEnabled(!busy);
}

} // namespace ClientLock
