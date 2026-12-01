#pragma once

#include "KeyboardPreferences.h"
#include <QComboBox>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFormLayout>
#include <QGroupBox>
#include <QKeySequenceEdit>
#include <QLabel>
#include <QListWidget>
#include <QPushButton>
#include <QVBoxLayout>
#include <functional>

class KeyboardPage : public QWidget {
public:
    KeyboardPreferences prefs = KeyboardPreferences::load();
    std::function<void()> changed;

    KeyboardPage() {
        auto *layout = new QVBoxLayout(this);
        auto *local = new QGroupBox("仅控制端响应的快捷键");
        layout->addWidget(local);
        auto *box = new QVBoxLayout(local);
        auto *hint = new QLabel("远控时按下以下快捷键，仅在控制端本地响应，不会发送到被控端。");
        hint->setWordWrap(true);
        box->addWidget(hint);
        auto *empty = new QLabel("当前暂无设置");
        box->addWidget(empty);
        auto *list = new QListWidget;
        box->addWidget(list);
        auto *actions = new QHBoxLayout;
        box->addLayout(actions);
        actions->addStretch();
        auto *remove = new QPushButton("移除");
        auto *add = new QPushButton("添加控制端快捷键");
        actions->addWidget(remove);
        actions->addWidget(add);
        auto refresh = [=] {
            list->clear();
            for (const auto &value : prefs.localShortcuts)
                list->addItem(QKeySequence::fromString(value).toString(QKeySequence::NativeText));
            empty->setVisible(list->count() == 0);
            list->setVisible(list->count() > 0);
            remove->setVisible(list->count() > 0);
        };
        refresh();
        remove->setEnabled(false);
        connect(list, &QListWidget::currentRowChanged, this, [=](int row) { remove->setEnabled(row >= 0); });
        connect(remove, &QPushButton::clicked, this, [=] {
            prefs.localShortcuts.removeAt(list->currentRow());
            refresh();
            if (changed) changed();
        });
        connect(add, &QPushButton::clicked, this, [=] {
            QDialog dialog(this);
            dialog.setWindowTitle("添加控制端快捷键");
            QVBoxLayout form(&dialog);
            form.addWidget(new QLabel("请按下要保留在控制端的快捷键。"));
            auto *edit = new QKeySequenceEdit;
            edit->setMaximumSequenceLength(1);
            edit->setFinishingKeyCombinations({});
            form.addWidget(edit);
            auto *buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
            form.addWidget(buttons);
            connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
            connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
            edit->setFocus();
            if (dialog.exec() != QDialog::Accepted || edit->keySequence().isEmpty()) return;
            const auto value = edit->keySequence().toString();
            if (!prefs.localShortcuts.contains(value)) {
                prefs.localShortcuts.append(value);
                refresh();
                if (changed) changed();
            }
            list->setCurrentRow(prefs.localShortcuts.indexOf(value));
        });

#ifdef Q_OS_MACOS
        auto *group = new QGroupBox("远控 Windows 按键映射");
        const QStringList sources{"Command (⌘) 键", "Option (⌥) 键", "Control (⌃) 键", "Delete 键", "Fn + Delete 键"};
        const QStringList targets{"Win", "Alt", "Ctrl", "Backspace", "Delete"};
        const auto keys = prefs.modifierKeys() + prefs.deleteKeys();
#else
        auto *group = new QGroupBox("远控 macOS 按键映射");
        const QStringList sources{"Win 键", "Alt 键", "Ctrl 键"};
        const QStringList targets{"⌘ Command", "⌥ Option", "⌃ Control"};
        const auto keys = prefs.modifierKeys();
#endif
        layout->addWidget(group);
        auto *mapping = new QFormLayout(group);
        auto *reset = new QPushButton("还原默认按键映射");
        QList<QComboBox *> combos;
        for (int i = 0; i < keys.size(); ++i) {
            const auto key = keys[i];
            auto *combo = new QComboBox;
            combos.append(combo);
            const auto choices = i < 3 ? prefs.modifierKeys() : prefs.deleteKeys();
            for (const auto &choice : choices)
                combo->addItem(targets[keys.indexOf(choice)], choice);
            combo->setCurrentIndex(combo->findData(prefs.mapping.value(key, key)));
            mapping->addRow(sources[i], combo);
            connect(combo, &QComboBox::currentIndexChanged, this, [=] {
                const auto target = combo->currentData().toString();
                if (target == key) prefs.mapping.remove(key);
                else prefs.mapping.insert(key, target);
                reset->setEnabled(!prefs.mapping.isEmpty());
                if (changed) changed();
            });
        }
        mapping->addRow(QString(), reset);
        reset->setEnabled(!prefs.mapping.isEmpty());
        connect(reset, &QPushButton::clicked, this, [=] {
            for (int i = 0; i < keys.size(); ++i)
                combos[i]->setCurrentIndex(combos[i]->findData(keys[i]));
        });
        layout->addStretch();
    }
};
