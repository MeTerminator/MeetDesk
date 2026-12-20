#import <LocalAuthentication/LocalAuthentication.h>

#include "VerifyOwner.h"
#include <QPointer>
#include <QTimer>
#include <QWidget>

namespace meetdesk::session {
void verifyOwner(QWidget *parent, const QString &reason, std::function<void(bool)> done)
{
    LAContext *context = [LAContext new];
    const auto policy = LAPolicyDeviceOwnerAuthentication;
    if (reason.trimmed().isEmpty() || ![context canEvaluatePolicy:policy error:nil]) {
        QTimer::singleShot(0, parent, [done = std::move(done)] { done(false); });
        return;
    }

    const QPointer<QWidget> guard(parent);
    const auto cancel = QObject::connect(parent, &QObject::destroyed, [context] { [context invalidate]; });
    [context evaluatePolicy:policy localizedReason:reason.toNSString() reply:^(BOOL success, NSError *) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QObject::disconnect(cancel);
            if (guard) done(success);
        });
    }];
}
}
