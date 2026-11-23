#pragma once

#include <QList>
#include <QPair>
#include <QString>

using NetworkRows = QList<QPair<QString, QString>>;

int runSessionWindow(const QString &mode, const QString &device);
void applyMeetDeskStyle();
