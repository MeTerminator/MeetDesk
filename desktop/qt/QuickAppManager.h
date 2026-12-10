#pragma once

#include "QuickAppDialog.h"
#include <QDialog>
#include <QDialogButtonBox>
#include <QLabel>
#include <QListWidget>
#include <QMessageBox>
#include <QPushButton>
#include <QVBoxLayout>

namespace QuickApps {
inline void manage(QWidget *parent, QString key)
{
    const auto original = load(key);
    if (original.isEmpty()) return;

    Dialog dialog(parent, "应用管理", "完成");
    dialog.status->setText("拖动调整启动顺序");
    auto *list = dialog.list;
    list->setDragDropMode(QAbstractItemView::InternalMove);
    list->setDefaultDropAction(Qt::MoveAction);
    for (const auto entry : original) {
        const auto app = entry.toObject();
        const auto name = app["name"].toString();
        auto *item = new QListWidgetItem(list);
        item->setData(Qt::UserRole, app);
        item->setData(Qt::AccessibleTextRole, name);
        item->setFlags(item->flags() & ~Qt::ItemIsDropEnabled);
        item->setSizeHint(QSize(0, 54));

        auto *row = new QWidget;
        row->setObjectName("quickAppRow");
        auto *line = new QHBoxLayout(row);
        line->setContentsMargins(14, 6, 12, 6);
        line->setSpacing(10);
        auto *grip = new QLabel("⠿");
        grip->setCursor(Qt::OpenHandCursor);
        line->addWidget(grip);
        auto *image = new QLabel;
        image->setPixmap(icon(app).pixmap(QSize(32, 32), dialog.devicePixelRatioF()));
        line->addWidget(image);
        auto *caption = new QLabel;
        caption->setTextFormat(Qt::PlainText);
        caption->setText(name);
        caption->setToolTip(name);
        caption->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        line->addWidget(caption, 1);
        auto *remove = new QPushButton(QStringLiteral("−"));
        remove->setObjectName("quickRemove");
        remove->setFixedSize(26, 26);
        remove->setToolTip("移除 " + name);
        remove->setAutoDefault(false);
        remove->setAccessibleName("移除 " + name);
        line->addWidget(remove);
        list->setItemWidget(item, row);
        QObject::connect(remove, &QPushButton::clicked, &dialog, [list, item] {
            delete list->takeItem(list->row(item));
        });
    }
    auto *done = dialog.done;
    auto contents = [list] {
        QJsonArray result;
        for (int i = 0; i < list->count(); ++i)
            result.append(list->item(i)->data(Qt::UserRole).toJsonObject());
        return result;
    };
    auto changed = [&] {
        done->setEnabled(contents() != original);
        dialog.status->setText(list->count() ? "拖动调整启动顺序" : "点击完成以移除全部快捷入口");
    };
    QObject::connect(list->model(), &QAbstractItemModel::rowsMoved, &dialog, changed);
    QObject::connect(list->model(), &QAbstractItemModel::rowsRemoved, &dialog, changed);
    QObject::connect(done, &QPushButton::clicked, &dialog, [&] {
        if (saveEdit(key, original, contents())) dialog.accept();
        else QMessageBox::warning(&dialog, "应用管理", "无法保存快速启动应用，请重试。");
    });
    dialog.exec();
}
}
