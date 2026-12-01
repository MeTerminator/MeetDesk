#pragma once

#include <QKeySequence>
#include <QMap>
#include <QSettings>
#include <QStringList>

struct KeyboardPreferences {
    // The wire key names serve as stable identifiers regardless of UI language.
    static QStringList modifierKeys() { return {"Meta", "VK_MENU", "VK_CONTROL"}; }
    static QStringList deleteKeys() { return {"VK_BACK", "VK_DELETE"}; }

    QStringList localShortcuts;
    QMap<QString, QString> mapping;

    static QString fileName() {
        return qEnvironmentVariable("MEETDESK_KEYBOARD_SETTINGS",
            QSettings(QSettings::IniFormat, QSettings::UserScope, "MeetDesk", "keyboard").fileName());
    }

    static KeyboardPreferences load() {
        KeyboardPreferences prefs;
        QSettings settings(fileName(), QSettings::IniFormat);
        prefs.localShortcuts = settings.value("localShortcuts").toStringList();
        for (const auto &key : settings.childKeys()) {
            const auto choices = modifierKeys().contains(key) ? modifierKeys() : deleteKeys();
            const auto target = settings.value(key).toString();
            if (choices.contains(key) && choices.contains(target) && key != target)
                prefs.mapping.insert(key, target);
        }
        return prefs;
    }

    bool save() const {
        QSettings settings(fileName(), QSettings::IniFormat);
        settings.setValue("localShortcuts", localShortcuts);
        for (const auto &key : modifierKeys() + deleteKeys()) {
            if (mapping.contains(key)) settings.setValue(key, mapping.value(key));
            else settings.remove(key);
        }
        settings.sync();
        return settings.status() == QSettings::NoError;
    }
};
