#pragma once

#include "SessionWindow.h"

#include <memory>
#include <functional>
#include <QJsonObject>

class QAction;
class QMenu;
class QWidget;

enum class MacScrollPhase { Contact, Move, End, Cancel, Momentum };
// Returns true when the remote canvas consumed this event.
void observeMeetDeskMacScroll(QObject *owner,
                              std::function<bool(QPointF delta, MacScrollPhase phase)> scroll);
void activateMeetDeskMacApp();
void installMeetDeskMacReopenHandler(std::function<void()> reopen);
void observeMeetDeskMacWake(QObject *owner, std::function<void()> wake);
void setMeetDeskMacSessionActivationPolicy();
void setMeetDeskMacDashboardActivationPolicy();
void revealMeetDeskFileInFinder(const QString& path);

class MacSessionToolbar
{
public:
  MacSessionToolbar(QWidget& window, const QString& device, QMenu* securityMenu,
                    QMenu& controls, QAction* addDisplay, QAction* voice);
  ~MacSessionToolbar();

  void setDisplays(const QList<QAction*>& choices, const QJsonObject& owned, int current,
                   std::function<void(int)> remove, bool removable);
  void setConnection(const QString& path, bool secured);
  void setElapsed(const QString& elapsed);
  void setNetworkDetails(const QString& headline, const NetworkRows& rows);

private:
  struct Impl;
  std::unique_ptr<Impl> impl;
};
