// cmake --build <qt-build> --config Release --target check-dashboard-presence
#define main meetdeskDashboardMain
#include "../desktop/qt/MeetDesk.cpp"
#undef main
#include <QElapsedTimer>
#include <QTemporaryDir>
#include <iostream>

// Reply to the real dashboard's requests without an account or network.
static int serve()
{
    int step = 0;
    for (std::string line; std::getline(std::cin, line);) {
        const auto command = QJsonDocument::fromJson(QByteArray::fromStdString(line)).object();
        const auto action = command.value("action").toString();
        if (action == "shutdown") return 0;
        if (action != "refresh" && action != "reconnect" && action != "setSharing") continue;
        ++step;
        if (((step == 7 || step == 8) != (action == "setSharing")) ||
            (action == "setSharing" && command["enabled"] != QJsonValue(step == 7)))
            return 3;
        const QJsonObject account{{"deviceId", "local"}, {"server", "https://127.0.0.1"},
                                  {"username", step >= 10 ? "second" : "first"}};
        const QJsonArray devices{
            QJsonObject{{"id", "local"}, {"name", "Local"}, {"platform", "linux"},
                        {"online", step == 2 || step == 6 || step == 9}, {"sharing", false}},
            QJsonObject{{"id", "remote"}, {"name", "Remote"}, {"platform", "linux"}, {"online", false}}};
        const QJsonObject reply{{"account", account}, {"devices", devices},
                                {"sharingIntent", step == 7 ? "restore" : step == 8 ? "disabling" : "followServer"},
                                {"connectionNotice", step == 8 ? "正在等待服务器确认关闭访问。" : ""},
                                {"devicesStale", step == 4 || step == 8}};
        std::cout << QJsonDocument(reply).toJson(QJsonDocument::Compact).constData() << std::endl;
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    if (QByteArray(argv[1]) == "--serve") return serve();
    if (QByteArray(argv[1]) != "--check") return 2;
    QApplication app(argc, argv);
    QTemporaryDir prefs;
    if (!prefs.isValid()) return 2;
    QSettings::setPath(QSettings::IniFormat, QSettings::UserScope, prefs.path());
    DesktopWindow window({"--serve"});
    window.show();
    auto *tree = window.findChild<QTreeWidget *>("deviceDirectory");
    QPushButton *refresh = nullptr;
    auto *settings = window.findChild<QPushButton *>("dashboardSettings");
    for (auto *button : window.findChildren<QPushButton *>())
        if (button->text() == "刷新") refresh = button;
    if (!tree || !refresh || !settings) return 2;

    const QStringList expected{"连接中", "在线", "离线", "状态未知", "离线", "在线",
                               "离线", "状态未知", "在线", "连接中", "离线"};
    int index = 0;
    QElapsedTimer clock;
    clock.start();
    QTimer check;
    QObject::connect(&check, &QTimer::timeout, [&] {
        if (clock.elapsed() > (index == 10 ? 12500 : 2500))
            qFatal("Presence transition %d timed out", index);
        if (!tree->topLevelItemCount() || !refresh->isEnabled()) return;
        auto *section = tree->topLevelItem(0);
        if (section->childCount() != 2) qFatal("Missing devices");
        const auto local = section->child(0)->text(2);
        const auto remote = section->child(1)->text(2);
        if ((index >= 1 && index <= 8) || index == 10) {
            auto *dialog = qobject_cast<QDialog *>(QApplication::activeModalWidget());
            if (!dialog) {
                if (index >= 6 && index <= 8) QTimer::singleShot(0, settings, &QPushButton::click);
                return;
            }
            auto *share = dialog->findChild<QCheckBox *>("allowDeviceAccess");
            if (!share) qFatal("Missing sharing switch");
            if (share->isEnabled() != (local == "在线" || share->isChecked())) qFatal("Stale sharing switch");
            if (local == "连接中") return;
            if (index >= 6 && index <= 8) {
                if (share->isChecked() != (index == 6)) qFatal("Incorrect sharing intent");
                const QString hint = index == 6 ? "自动开启访问" : "等待服务器确认";
                bool explained = false;
                for (auto *label : dialog->findChildren<QLabel *>())
                    explained |= label->text().contains(hint);
                if (index != 8 && !explained) qFatal("Missing recovery explanation");
                if (index == 6) {
                    share->click();
                    auto *save = dialog->findChild<QDialogButtonBox *>()->button(QDialogButtonBox::Save);
                    if (!save->isEnabled()) qFatal("Cannot disable restoration offline");
                    save->click();
                } else dialog->reject();
            } else if (index == 10) {
                bool offline = false;
                for (auto *label : dialog->findChildren<QLabel *>())
                    offline |= label->text().contains("本机当前离线");
                if (!offline) qFatal("Stale startup explanation");
                dialog->reject();
            } else {
                auto *save = dialog->findChild<QDialogButtonBox *>()->button(QDialogButtonBox::Save);
                if (index == 1) share->click();
                if (!share->isChecked()) qFatal("Refresh discarded pending sharing change");
                if (save->isEnabled() != (local == "在线")) qFatal("Unsafe sharing save");
                if (index == 5) save->click();
            }
        }
        if (local != expected[index] || remote != (index == 3 || index == 7 ? "状态未知" : "离线"))
            qFatal("Unexpected presence at %d: %s / %s", index, qPrintable(local), qPrintable(remote));
        if (index == 10 && clock.elapsed() < 9500) qFatal("Early offline status");
        qInfo("Step %d: %s / %s after %lld ms", index, qPrintable(local), qPrintable(remote),
              static_cast<long long>(clock.restart()));
        if (++index == expected.size()) {
            check.stop();
            window.quitDesktop();
        } else if (index == 1 || index == 10) {
            // Exercise the nested event loop while the heartbeat or timeout arrives.
            QTimer::singleShot(0, settings, &QPushButton::click);
        } else if (index != 6 && index != 7) {
            refresh->click();
        }
    });
    check.start(15);
    return app.exec();
}
