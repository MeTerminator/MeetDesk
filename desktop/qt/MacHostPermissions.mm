#include "MacHostPermissions.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

#include <QApplication>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileInfo>
#include <QFutureWatcher>
#include <QLabel>
#include <QLayout>
#include <QProcess>
#include <QPushButton>
#include <QTimer>
#include <QtConcurrentRun>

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
        if (QFileInfo::exists(path)) return path;
    }
    return {};
}

enum class HelperAccess { Granted, Denied, Failed, Checking };

HelperAccess checkHelper(const QString &helper)
{
    if (helper.isEmpty()) return HelperAccess::Granted; // Standalone installations use native video.
    QProcess probe;
    probe.start(helper + "/Contents/MacOS/Sunshine", {"--meetdesk-check-screen-access"});
    if (!probe.waitForFinished(1000)) {
        if (probe.state() != QProcess::NotRunning) {
            probe.kill();
            probe.waitForFinished(100);
        }
        return HelperAccess::Failed;
    }
    if (probe.exitStatus() != QProcess::NormalExit) return HelperAccess::Failed;
    if (probe.exitCode() == 0) return HelperAccess::Granted;
    if (probe.exitCode() == 2) return HelperAccess::Denied;
    return HelperAccess::Failed;
}
} // namespace

bool macHostPermissionsReady()
{
    return AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
        && checkHelper(helperPath()) == HelperAccess::Granted;
}

bool configureMacHostPermissions(QWidget *parent)
{
    const auto helper = helperPath();
    auto access = checkHelper(helper);
    if (access == HelperAccess::Granted && AXIsProcessTrusted() && CGPreflightScreenCaptureAccess())
        return true;

    QDialog dialog(parent);
    dialog.setWindowTitle("系统权限配置");
    auto *layout = new QVBoxLayout(&dialog);
    layout->addWidget(new QLabel("被控权限检查 · 系统设置 → 隐私与安全性"));
    const QStringList names{"辅助功能", "屏幕与系统音频录制", "串流助手屏幕录制"};
    const QStringList details{"允许远端使用键盘和鼠标", "允许 MeetDesk 共享桌面", "允许 Sunshine 采集串流画面"};
    QList<QPushButton *> actions;
    int selected = -1;
    const int count = helper.isEmpty() ? 2 : names.size();
    for (int i = 0; i < count; ++i) {
        auto *row = new QHBoxLayout;
        row->addWidget(new QLabel(names[i] + "\n" + details[i]), 1);
        auto *button = new QPushButton;
        actions << button;
        row->addWidget(button);
        layout->addLayout(row);
    }
    auto *error = new QLabel("无法检测串流助手（Sunshine）的权限。请重试，若仍失败请检查应用安装和系统兼容性。");
    error->setWordWrap(true);
    error->setProperty("type", "error");
    layout->addWidget(error);
    layout->addWidget(new QLabel("如果系统提示重新打开应用，请按提示重启 MeetDesk。"));
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
    auto *ok = buttons->button(QDialogButtonBox::Ok);
    ok->setText("允许被控");
    buttons->button(QDialogButtonBox::Cancel)->setText("取消");
    layout->addWidget(buttons);
    QObject::connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
    QObject::connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    auto refresh = [&] {
        const bool granted[] = {bool(AXIsProcessTrusted()), CGPreflightScreenCaptureAccess(),
                                access == HelperAccess::Granted};
        for (int i = 0; i < actions.size(); ++i) {
            const bool checking = i == 2 && access == HelperAccess::Checking;
            const bool failed = i == 2 && access == HelperAccess::Failed;
            actions[i]->setText(checking ? "检测中…" : failed ? "重试" : granted[i] ? "已授权" : "去开启");
            actions[i]->setEnabled(!granted[i] && !checking);
        }
        error->setVisible(access == HelperAccess::Failed);
        if (selected >= 0 && (granted[selected] || (selected == 2 && access == HelperAccess::Failed))) {
            meetdesk_hide_permission_panel();
            selected = -1;
        }
        ok->setEnabled(granted[0] && granted[1] && granted[2]);
    };
    QFutureWatcher<HelperAccess> probe;
    QObject::connect(&probe, &QFutureWatcher<HelperAccess>::finished, &dialog, [&] {
        access = probe.result();
        refresh();
    });
    auto recheckHelper = [&] {
        access = HelperAccess::Checking;
        refresh();
        probe.setFuture(QtConcurrent::run(checkHelper, helper));
    };
    QObject::connect(qApp, &QGuiApplication::applicationStateChanged, &probe, [&](Qt::ApplicationState state) {
        if (state == Qt::ApplicationActive && !helper.isEmpty()
            && (access == HelperAccess::Granted || access == HelperAccess::Denied))
            recheckHelper();
    });
    for (int i = 0; i < count; ++i) {
        QObject::connect(actions[i], &QPushButton::clicked, &dialog, [&, i] {
            if (i == 2 && access == HelperAccess::Failed) {
                recheckHelper();
                return;
            }
            selected = i;
            const auto path = (i == 2 ? helper : bundlePath()).toUtf8();
            meetdesk_show_permission_panel(path.constData(), i == 0);
        });
    }
    QTimer timer;
    QObject::connect(&timer, &QTimer::timeout, &dialog, [&] {
        if (selected == 2 && access == HelperAccess::Denied) recheckHelper();
        else refresh();
    });
    refresh();
    timer.start(1500);
    const bool accepted = dialog.exec() == QDialog::Accepted;
    meetdesk_hide_permission_panel();
    return accepted;
}
