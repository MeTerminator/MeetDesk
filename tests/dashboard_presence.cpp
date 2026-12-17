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
        if (action != "refresh" && action != "reconnect") continue;
        ++step;
        const QJsonObject account{{"deviceId", "local"}, {"server", "https://127.0.0.1"},
                                  {"username", step >= 6 ? "second" : "first"}};
        const QJsonArray devices{
            QJsonObject{{"id", "local"}, {"name", "Local"}, {"platform", "linux"}, {"online", step == 2}},
            QJsonObject{{"id", "remote"}, {"name", "Remote"}, {"platform", "linux"}, {"online", false}}};
        const QJsonObject reply{{"account", account}, {"devices", devices}, {"devicesStale", step == 4}};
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
    for (auto *button : window.findChildren<QPushButton *>())
        if (button->text() == "刷新") refresh = button;
    if (!tree || !refresh) return 2;

    const QStringList expected{"连接中", "在线", "离线", "状态未知", "离线", "连接中", "离线"};
    int index = 0;
    QElapsedTimer clock;
    clock.start();
    QTimer check;
    QObject::connect(&check, &QTimer::timeout, [&] {
        if (clock.elapsed() > (index == 6 ? 12500 : 2500))
            qFatal("Presence transition %d timed out", index);
        if (!tree->topLevelItemCount() || !refresh->isEnabled()) return;
        auto *section = tree->topLevelItem(0);
        if (section->childCount() != 2) qFatal("Missing devices");
        const auto local = section->child(0)->text(2);
        const auto remote = section->child(1)->text(2);
        if ((index == 1 || index == 6) && local == "连接中") return;
        if (local != expected[index] || remote != (index == 3 ? "状态未知" : "离线"))
            qFatal("Unexpected presence at %d: %s / %s", index, qPrintable(local), qPrintable(remote));
        if (index == 6 && clock.elapsed() < 9500) qFatal("Early offline status");
        qInfo("Step %d: %s / %s after %lld ms", index, qPrintable(local), qPrintable(remote),
              static_cast<long long>(clock.restart()));
        if (++index == expected.size()) {
            check.stop();
            window.quitDesktop();
        } else if (index != 1 && index != 6) {
            // Only the first heartbeat and the timeout depend on automatic polling.
            refresh->click();
        }
    });
    check.start(15);
    return app.exec();
}
