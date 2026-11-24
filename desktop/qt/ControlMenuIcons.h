#pragma once

#include <QString>

inline QString controlMenuIconPath(const QString& symbol)
{
  return QStringLiteral(":/control-menu-icons/") + symbol + QStringLiteral(".png");
}
