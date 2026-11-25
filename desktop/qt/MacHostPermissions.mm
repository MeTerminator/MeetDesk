#include "MacHostPermissions.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

#include <QApplication>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileInfo>
#include <QLabel>
#include <QLayout>
#include <QProcess>
#include <QPushButton>
#include <QTimer>

extern "C" void meetdesk_show_permission_panel(const char *path, bool accessibility);
extern "C" void meetdesk_hide_permission_panel();

namespace {
QString bundlePath()
{
    const auto bundle = QString::fromNSString(NSBundle.mainBundle.bundlePath);
    return bundle.endsWith(".app", Qt::CaseInsensitive) ? bundle : QApplication::applicationFilePath();
}

QString helperPath()
{
    const QStringList candidates{bundlePath() + "/Contents/Helpers/Sunshine.app",
                                 QApplication::applicationDirPath() + "/streaming/Sunshine.app"};
    for (const auto &path : candidates) {
        if (QFileInfo::exists(path + "/Contents/MacOS/Sunshine")) return path;
    }
    return {};
}

bool helperGranted()
{
    const auto helper = helperPath();
    if (helper.isEmpty()) return true; // Standalone installations can use the native video path.
    QProcess probe;
    probe.start(helper + "/Contents/MacOS/Sunshine", {"--meetdesk-check-screen-access"});
    return probe.waitForFinished(1000) && probe.exitStatus() == QProcess::NormalExit && probe.exitCode() == 0;
}
} // namespace

bool macHostPermissionsReady()
{
    return AXIsProcessTrusted() && CGPreflightScreenCaptureAccess() && helperGranted();
}

bool configureMacHostPermissions(QWidget *parent)
{
    QDialog dialog(parent);
    dialog.setWindowTitle("系统权限配置");
    auto *layout = new QVBoxLayout(&dialog);
    layout->addWidget(new QLabel("请在「系统设置 → 隐私与安全性」中允许以下权限。"));
    const QStringList names{"辅助功能", "屏幕与系统音频录制", "串流助手屏幕录制"};
    const QStringList details{"允许远端使用键盘和鼠标", "允许 MeetDesk 共享桌面", "允许 Sunshine 采集串流画面"};
    QList<QPushButton *> actions;
    int selected = -1;
    const int count = helperPath().isEmpty() ? 2 : names.size();
    for (int i = 0; i < count; ++i) {
        auto *row = new QHBoxLayout;
        row->addWidget(new QLabel(names[i] + "\n" + details[i]), 1);
        auto *button = new QPushButton;
        actions << button;
        row->addWidget(button);
        layout->addLayout(row);
        QObject::connect(button, &QPushButton::clicked, &dialog, [&, i] {
            selected = i;
            const auto path = (i == 2 ? helperPath() : bundlePath()).toUtf8();
            meetdesk_show_permission_panel(path.constData(), i == 0);
        });
    }
    layout->addWidget(new QLabel("如果系统提示重新打开应用，请按提示重启 MeetDesk。"));
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
    auto *ok = buttons->button(QDialogButtonBox::Ok);
    ok->setText("允许被控");
    buttons->button(QDialogButtonBox::Cancel)->setText("取消");
    layout->addWidget(buttons);
    QObject::connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
    QObject::connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    auto refresh = [&] {
        const bool granted[] = {bool(AXIsProcessTrusted()), CGPreflightScreenCaptureAccess(), helperGranted()};
        for (int i = 0; i < actions.size(); ++i) {
            actions[i]->setText(granted[i] ? "已授权" : "去开启");
            actions[i]->setEnabled(!granted[i]);
        }
        if (selected >= 0 && granted[selected]) {
            meetdesk_hide_permission_panel();
            selected = -1;
        }
        ok->setEnabled(granted[0] && granted[1] && granted[2]);
    };
    QTimer timer;
    QObject::connect(&timer, &QTimer::timeout, &dialog, refresh);
    refresh();
    timer.start(1500);
    const bool accepted = dialog.exec() == QDialog::Accepted;
    meetdesk_hide_permission_panel();
    return accepted;
}
