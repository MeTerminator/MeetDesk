#pragma once

#include "SessionWindow.h"

#include <memory>

class QAction;
class QMenu;
class QWidget;

void activateMeetDeskMacApp();

class MacSessionToolbar
{
public:
  MacSessionToolbar(QWidget& window, const QString& device, QMenu& displays,
                    QMenu& controls, QAction* addDisplay, QAction* voice);
  ~MacSessionToolbar();

  void setDisplay(const QString& name, bool available);
  void setConnection(const QString& path, bool secured);
  void setElapsed(const QString& elapsed);
  void setNetworkDetails(const QString& headline, const NetworkRows& rows);

private:
  struct Impl;
  std::unique_ptr<Impl> impl;
};
