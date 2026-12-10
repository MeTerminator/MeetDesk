#pragma once

#include "QuickApps.h"
#include <functional>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFrame>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QPushButton>
#include <QVBoxLayout>

namespace QuickApps {
class Dialog : public QDialog {
public:
    Dialog(QWidget *parent, const QString &title, const QString &action)
        : QDialog(parent, Qt::Dialog | Qt::FramelessWindowHint), shade(parent)
    {
        setAttribute(Qt::WA_TranslucentBackground);
        // WindowModal becomes a title-bar sheet on macOS. Keep this panel centered.
        setWindowModality(Qt::ApplicationModal);
        setWindowTitle(title);
        if (parent) {
            shade.setObjectName("shortcutShade");
            shade.setGeometry(parent->rect());
            shade.show();
            shade.raise();
        }
        auto *outer = new QVBoxLayout(this);
        outer->setContentsMargins(0, 0, 0, 0);
        auto *card = new QFrame;
        card->setObjectName("shortcutDialog");
        outer->addWidget(card);
        auto *form = new QVBoxLayout(card);
        form->setSpacing(12);
        form->setContentsMargins(20, 18, 20, 16);
        header = new QHBoxLayout;
        auto *caption = new QLabel(title);
        caption->setObjectName("shortcutTitle");
        header->addWidget(caption);
        header->addStretch();
        form->addLayout(header);
        status = new QLabel;
        status->setTextFormat(Qt::PlainText);
        status->setWordWrap(true);
        status->setProperty("type", "status");
        form->addWidget(status);
        list = new QListWidget;
        list->setObjectName("quickAppList");
        list->setAccessibleName(title);
        list->setSpacing(3);
        list->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        list->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
        form->addWidget(list, 1);
        auto *line = new QFrame;
        line->setObjectName("shortcutDivider");
        line->setFixedHeight(1);
        form->addWidget(line);
        auto *buttons = new QDialogButtonBox;
        buttons->addButton("取消", QDialogButtonBox::RejectRole);
        done = buttons->addButton(action, QDialogButtonBox::AcceptRole);
        done->setProperty("kind", "primary");
        done->setEnabled(false);
        form->addWidget(buttons);
        connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
        resize(parent ? QSize(508, 560).boundedTo(parent->size() - QSize(32, 32)) : QSize(508, 560));
        if (parent) move(parent->mapToGlobal(parent->rect().center()) - rect().center());
    }
    QHBoxLayout *header;
    QLabel *status;
    QListWidget *list;
    QPushButton *done;
private:
    QWidget shade;
};

class Picker final : public Dialog {
public:
    Picker(QWidget *parent, const QString &key);
    void receiveCatalog(const QJsonObject &result);
private:
    void updateCount();
    QString key;
    QLineEdit *search;
};

// Each request has a private, short-lived local socket so late replies from a
// cancelled request cannot populate a different device's picker.
QString catalogSocket(const QString &token);
void pick(QWidget *parent, const QString &key, const std::function<void(QString)> &request);
}
