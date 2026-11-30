#pragma once

#include <QApplication>
#include <QCheckBox>
#include <QDesktopServices>
#include <QDialog>
#include <QDialogButtonBox>
#include <QDir>
#include <QFile>
#include <QLabel>
#include <QMessageBox>
#include <QPushButton>
#include <QSaveFile>
#include <QSignalBlocker>
#include <QStandardPaths>
#include <QUrl>
#include <QVBoxLayout>

namespace SessionDiagnostics {
inline QDir directory()
{
    const QDir application(QCoreApplication::applicationDirPath());
    if (application.exists("portable.dat"))
        return QDir(application.filePath("data/diagnostics"));
    return QDir(QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation) + "/MeetDesk/diagnostics");
}

inline void show(QWidget *parent)
{
    QDialog dialog(parent);
    dialog.setWindowTitle("会话调试");
    auto *layout = new QVBoxLayout(&dialog);
    const auto dir = directory();
    const auto flag = dir.filePath("enabled");
    auto *enabled = new QCheckBox("在本机启用双端串流日志");
    enabled->setChecked(QFile::exists(flag));
    layout->addWidget(enabled);
    auto *help = new QLabel("任一端开启后，双方会在当前和后续串流会话中记录性能数据。\n两端均关闭时停止记录。两端均需使用支持会话调试的版本。");
    layout->addWidget(help);
    auto *open = new QPushButton("打开会话日志目录");
    layout->addWidget(open);
    QObject::connect(enabled, &QCheckBox::toggled, &dialog, [&](bool on) {
        QSaveFile file(flag);
        const bool ok = on ? dir.mkpath(".") && file.open(QIODevice::WriteOnly) && file.commit()
                           : !QFile::exists(flag) || QFile::remove(flag);
        if (!ok) {
            QSignalBlocker block(enabled);
            enabled->setChecked(QFile::exists(flag));
            QMessageBox::warning(&dialog, "会话调试", "无法更新调试设置，请检查目录权限。");
        }
    });
    QObject::connect(open, &QPushButton::clicked, &dialog, [&] {
        if (!dir.mkpath(".") || !QDesktopServices::openUrl(QUrl::fromLocalFile(dir.absolutePath())))
            QMessageBox::warning(&dialog, "日志目录", dir.absolutePath());
    });
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Close);
    buttons->button(QDialogButtonBox::Close)->setText("关闭");
    QObject::connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    layout->addWidget(buttons);
    dialog.exec();
}
}
