#pragma once

#include <QString>
#include <functional>

class QWidget;

namespace meetdesk::session {
// Called on the GUI thread. The reason names the remote device and the action.
// Destroying the parent cancels delivery of the result.
void verifyOwner(QWidget *parent, const QString &reason, std::function<void(bool)> done);
}
