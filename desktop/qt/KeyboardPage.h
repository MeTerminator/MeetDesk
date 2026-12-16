#pragma once

#include "KeyboardPreferences.h"
#include <QComboBox>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFormLayout>
#include <QGroupBox>
#include <QKeySequenceEdit>
#include <QLabel>
#include <QKeyEvent>
#include <QLineEdit>
#include <QStackedLayout>
#include <QListWidget>
#include <QPushButton>
#include <QVBoxLayout>
#include <functional>

class ShortcutRecorder final : public QKeySequenceEdit {
protected:
    void keyPressEvent(QKeyEvent *event) override {
        if (event->modifiers() == Qt::NoModifier &&
            (event->key() == Qt::Key_Backspace || event->key() == Qt::Key_Delete)) {
            clear();
            event->accept();
            return;
        }
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
        QKeySequenceEdit::keyPressEvent(event);
#else
        // Qt 6.4 has no maximumSequenceLength property. Record one chord.
        if (event->key() != Qt::Key_Control && event->key() != Qt::Key_Alt &&
            event->key() != Qt::Key_Meta && event->key() != Qt::Key_Shift &&
            event->key() != Qt::Key_AltGr && event->key() != Qt::Key_unknown)
            setKeySequence(QKeySequence(event->keyCombination()));
        event->accept();
#endif
    }
};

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
            QWidget shade(window());
            shade.setObjectName("shortcutShade");
            shade.setGeometry(window()->rect());
            shade.show();
            QDialog dialog(window(), Qt::Dialog | Qt::FramelessWindowHint);
            dialog.setAttribute(Qt::WA_TranslucentBackground);
            dialog.setWindowTitle(add->text());
            dialog.setWindowModality(Qt::WindowModal);
            QVBoxLayout outer(&dialog);
            outer.setContentsMargins(0, 0, 0, 0);
            auto *card = new QFrame;
            card->setObjectName("shortcutDialog");
            outer.addWidget(card);
            auto *form = new QVBoxLayout(card);
            form->setSpacing(0);
            form->setContentsMargins(20, 20, 20, 18);
            auto *title = new QLabel(add->text());
            title->setObjectName("shortcutTitle");
            form->addWidget(title);
            form->addSpacing(24);
            auto *hint = new QLabel("按下键盘按键可设置快捷键，按下退格键可删除快捷键。");
            hint->setProperty("type", "status");
            hint->setWordWrap(true);
            form->addWidget(hint);
            form->addSpacing(10);
            auto *capture = new QFrame;
            capture->setObjectName("shortcutCapture");
            capture->setMinimumHeight(94);
            auto *layers = new QStackedLayout(capture);
            layers->setStackingMode(QStackedLayout::StackAll);
            auto *edit = new ShortcutRecorder;
            edit->setAccessibleName("录入控制端快捷键");
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
            edit->setMaximumSequenceLength(1);
            edit->setFinishingKeyCombinations({});
#endif
            layers->addWidget(edit);
            auto *display = new QWidget;
            display->setAttribute(Qt::WA_TransparentForMouseEvents);
            auto *caps = new QHBoxLayout(display);
            caps->setAlignment(Qt::AlignCenter);
            caps->setSpacing(16);
            layers->addWidget(display);
            layers->setCurrentWidget(display);
            form->addWidget(capture);
            form->addStretch();
            form->addSpacing(24);
            auto *line = new QFrame;
            line->setObjectName("shortcutDivider");
            line->setFixedHeight(1);
            form->addWidget(line);
            form->addSpacing(16);
            auto *buttons = new QDialogButtonBox;
            auto *cancel = buttons->addButton("取消", QDialogButtonBox::RejectRole);
            auto *create = buttons->addButton("创建", QDialogButtonBox::AcceptRole);
            for (auto *button : {cancel, create}) button->setAutoDefault(false);
            form->addWidget(buttons);
            auto renderKeys = [=](const QKeySequence &sequence) {
                while (auto *item = caps->takeAt(0)) { delete item->widget(); delete item; }
                create->setEnabled(!sequence.isEmpty());
                if (sequence.isEmpty()) {
                    auto *prompt = new QLabel("请按下快捷键");
                    prompt->setProperty("type", "status");
                    caps->addWidget(prompt);
                    return;
                }
                const auto chord = sequence[0];
                QStringList parts;
                for (auto modifier : {Qt::MetaModifier, Qt::AltModifier, Qt::ShiftModifier, Qt::ControlModifier}) {
                    if (chord.keyboardModifiers().testFlag(modifier)) {
                        // Use a known base key to isolate the platform's modifier name.
                        auto name = QKeySequence(QKeyCombination(modifier, Qt::Key_A)).toString(QKeySequence::NativeText);
                        name.chop(1);
                        if (name.endsWith('+')) name.chop(1);
                        parts.append(name);
                    }
                }
                parts.append(QKeySequence(chord.key()).toString(QKeySequence::NativeText));
                for (const auto &part : parts) {
                    auto *cap = new QLabel(part);
                    cap->setAlignment(Qt::AlignCenter);
                    cap->setObjectName("shortcutKeycap");
                    caps->addWidget(cap);
                }
            };
            connect(edit, &QKeySequenceEdit::keySequenceChanged, &dialog, renderKeys);
            renderKeys({});
            connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
            connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
            dialog.resize(qMin(496, window()->width() - 24), 274);
            dialog.move(window()->mapToGlobal(window()->rect().center()) - dialog.rect().center());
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
