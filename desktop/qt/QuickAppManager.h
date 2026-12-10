#pragma once

#include "QuickApps.h"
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

    QDialog dialog(parent);
    dialog.setWindowTitle("应用管理");
    dialog.resize(460, 490);
    auto *layout = new QVBoxLayout(&dialog);
    layout->setContentsMargins(20, 18, 20, 18);
    layout->addWidget(new QLabel("拖动应用调整顺序，点击「移除」可删除快捷入口。"));
    auto *list = new QListWidget;
    list->setAccessibleName("快速启动应用");
    list->setDragDropMode(QAbstractItemView::InternalMove);
    list->setDefaultDropAction(Qt::MoveAction);
    list->setSpacing(2);
    layout->addWidget(list);
    for (const auto entry : original) {
        const auto app = entry.toObject();
        const auto name = app["name"].toString();
        auto *item = new QListWidgetItem(list);
        item->setData(Qt::UserRole, app);
        item->setData(Qt::AccessibleTextRole, name);
        item->setFlags(item->flags() & ~Qt::ItemIsDropEnabled);
        item->setSizeHint(QSize(0, 48));

        auto *row = new QWidget;
        auto *line = new QHBoxLayout(row);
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
        auto *remove = new QPushButton("移除");
        remove->setAutoDefault(false);
        remove->setAccessibleName("移除 " + name);
        line->addWidget(remove);
        list->setItemWidget(item, row);
        QObject::connect(remove, &QPushButton::clicked, &dialog, [list, item] {
            delete list->takeItem(list->row(item));
        });
    }
    auto *buttons = new QDialogButtonBox;
    auto *done = buttons->addButton("完成", QDialogButtonBox::AcceptRole);
    done->setEnabled(false);
    buttons->addButton("取消", QDialogButtonBox::RejectRole);
    layout->addWidget(buttons);
    auto contents = [list] {
        QJsonArray result;
        for (int i = 0; i < list->count(); ++i)
            result.append(list->item(i)->data(Qt::UserRole).toJsonObject());
        return result;
    };
    auto changed = [&] { done->setEnabled(contents() != original); };
    QObject::connect(list->model(), &QAbstractItemModel::rowsMoved, &dialog, changed);
    QObject::connect(list->model(), &QAbstractItemModel::rowsRemoved, &dialog, changed);
    QObject::connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    QObject::connect(done, &QPushButton::clicked, &dialog, [&] {
        if (saveEdit(key, original, contents())) dialog.accept();
        else QMessageBox::warning(&dialog, "应用管理", "无法保存快速启动应用，请重试。");
    });
    dialog.exec();
}
}
