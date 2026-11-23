#pragma once

#include <QList>
#include <QPair>
#include <QString>

using NetworkRows = QList<QPair<QString, QString>>;

int runSessionWindow(const QString &mode, const QString &device, const QString &controlWindow);
#ifdef Q_OS_WIN
bool activateControlWindow(const QString &controller, const QString &target);
#endif
void applyMeetDeskStyle();
