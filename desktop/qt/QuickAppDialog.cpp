#include "QuickAppDialog.h"
#include <QLocalServer>
#include <QLocalSocket>
#include <QMouseEvent>
#include <QStyledItemDelegate>
#include <QTimer>
#include <QUuid>
#include <QSignalBlocker>

namespace QuickApps {
class AppChoiceDelegate final : public QStyledItemDelegate {
public:
  using QStyledItemDelegate::QStyledItemDelegate;
  void paint(QPainter *painter, const QStyleOptionViewItem &option, const QModelIndex &index) const override {
    QStyleOptionViewItem row(option);
    initStyleOption(&row, index);
    painter->save();
    painter->setClipRect(row.rect);
    painter->setRenderHint(QPainter::Antialiasing);
    const bool active = row.checkState == Qt::Checked || (row.state & QStyle::State_HasFocus);
    painter->setPen(active ? row.palette.link().color() : row.palette.mid().color());
    painter->setBrush(active || (row.state & QStyle::State_MouseOver)
                      ? row.palette.highlight() : row.palette.alternateBase());
    painter->drawRoundedRect(row.rect.adjusted(1, 1, -1, -1), 8, 8);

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

Picker::Picker(QWidget *parent, const QString &deviceKey)
    : Dialog(parent, "添加快速启动应用", "添加"), key(deviceKey)
{
    search = new QLineEdit;
    search->setPlaceholderText("搜索应用");
    search->setClearButtonEnabled(true);
    search->setMaximumWidth(170);
    header->addWidget(search);
    status->setText("正在读取远程设备的应用…");
    list->setItemDelegate(new AppChoiceDelegate(list));
    list->setSelectionMode(QAbstractItemView::NoSelection);
    list->setMouseTracking(true);
    list->setIconSize(QSize(32, 32));
    connect(search, &QLineEdit::textChanged, this, [this](const QString &query) {
        for (int i = 0; i < list->count(); ++i)
            list->item(i)->setHidden(!list->item(i)->text().contains(query.trimmed(), Qt::CaseInsensitive));
        if (list->count()) updateCount();
    });
    connect(list, &QListWidget::itemChanged, this, [this] { updateCount(); });
    connect(done, &QPushButton::clicked, this, [this] {
        QJsonArray apps;
        for (int i = 0; i < list->count(); ++i) {
            auto *item = list->item(i);
            if (item->checkState() == Qt::Checked) apps.append(item->data(Qt::UserRole).toJsonObject());
        }
        if (saveEdit(key, {}, apps)) accept();
        else status->setText("无法保存快速启动应用，请重试。");
    });
    search->setFocus();
}

void Picker::updateCount()
{
    int visible = 0, selected = 0;
    for (int i = 0; i < list->count(); ++i) {
        visible += !list->item(i)->isHidden();
        selected += list->item(i)->checkState() == Qt::Checked;
    }
    QString count = visible ? QString("%1 个应用可添加").arg(visible)
                            : list->count() ? "没有匹配的应用" : "没有可添加的应用";
    if (selected) count += QString(" · 已选 %1 个").arg(selected);
    status->setText(count);
    done->setEnabled(selected > 0);
}

void Picker::receiveCatalog(const QJsonObject &result)
{
    if (!result["apps"].isArray()) {
        status->setText(result["error"].toString("无法读取主机应用列表。"));
        return;
    }
    QSet<QString> known;
    for (const auto entry : load(key)) known.insert(entry.toObject()["id"].toString());
    const QSignalBlocker block(list);
    list->clear();
    for (const auto entry : result["apps"].toArray()) {
        const auto app = entry.toObject();
        const auto id = app["id"].toString(), name = app["name"].toString();
        if (id.size() != 64 || name.isEmpty() || known.contains(id)) continue;
        known.insert(id);
        auto *item = new QListWidgetItem(icon(app), name, list);
        item->setData(Qt::UserRole, app);
        item->setCheckState(Qt::Unchecked);
        item->setSizeHint(QSize(0, 54));
        item->setHidden(!name.contains(search->text().trimmed(), Qt::CaseInsensitive));
    }
    updateCount();
}

QString catalogSocket(const QString &token)
{
    return "meetdesk-apps-" + token;
}

void pick(QWidget *parent, const QString &key, const std::function<void(QString)> &request)
{
    Picker dialog(parent, key);
    QLocalServer server;
    server.setSocketOptions(QLocalServer::UserAccessOption);
    const QString token = QUuid::createUuid().toString(QUuid::Id128);
    if (server.listen(catalogSocket(token))) {
        QTimer timeout;
        timeout.setSingleShot(true);
        QObject::connect(&timeout, &QTimer::timeout, &dialog, [&] {
            dialog.status->setText("主机未返回应用列表，请取消后重试。");
            server.close();
        });
        QObject::connect(&server, &QLocalServer::newConnection, &dialog, [&] {
            auto *socket = server.nextPendingConnection();
            socket->setParent(&dialog);
            socket->setReadBufferSize(3 * 1024 * 1024);
            server.close();
            auto read = [&, socket] {
                if (!socket->canReadLine()) return;
                timeout.stop();
                dialog.receiveCatalog(QJsonDocument::fromJson(socket->readLine()).object());
            };
            QObject::connect(socket, &QLocalSocket::readyRead, &timeout, read);
            QObject::connect(socket, &QLocalSocket::disconnected, &timeout, [&] {
                if (!timeout.isActive()) return;
                timeout.stop();
                dialog.status->setText("连接已结束，请取消后重试。");
            });
            read();
        });
        timeout.start(30000);
        request("list:" + token);
        dialog.exec();
        return;
    }
    dialog.status->setText("无法打开本地应用目录连接。");
    dialog.exec();
}
}
