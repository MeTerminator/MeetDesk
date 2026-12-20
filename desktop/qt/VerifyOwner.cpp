#if defined(_MSC_VER) && __has_include(<UserConsentVerifierInterop.h>) && __has_include(<winrt/Windows.Security.Credentials.UI.h>)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <UserConsentVerifierInterop.h>
#if defined(__IUserConsentVerifierInterop_INTERFACE_DEFINED__)
#define MEETDESK_HAS_HELLO
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Security.Credentials.UI.h>
#include <QFutureWatcher>
#include <QOperatingSystemVersion>
#include <QScopeGuard>
#include <QtConcurrentRun>
#endif
#endif

#include "VerifyOwner.h"
#include <QAbstractButton>
#include <QMessageBox>

namespace meetdesk::session {
namespace {
void confirmUse(QWidget *parent, const QString &reason, std::function<void(bool)> done)
{
    auto *box = new QMessageBox(QMessageBox::Question, "确认使用已保存的密码", {},
                                QMessageBox::Ok | QMessageBox::Cancel, parent);
    box->setTextFormat(Qt::PlainText);
    box->setText(reason);
    box->setInformativeText("是否允许 MeetDesk 使用本机加密保存的密码？");
    box->button(QMessageBox::Ok)->setText("允许使用");
    box->button(QMessageBox::Cancel)->setText("取消");
    box->setDefaultButton(QMessageBox::Cancel);
    box->setAttribute(Qt::WA_DeleteOnClose);
    QObject::connect(box, &QDialog::finished, parent, [done = std::move(done)](int result) {
        done(result == QMessageBox::Ok);
    }, Qt::SingleShotConnection);
    box->open();
}

#ifdef MEETDESK_HAS_HELLO
enum class Consent { Denied, Verified, Unconfigured };

Consent windowsHello(HWND window, const QString &reason)
{
    using namespace winrt::Windows::Security::Credentials::UI;
    try {
        winrt::init_apartment();
        auto cleanup = qScopeGuard([] { winrt::uninit_apartment(); });
        const auto status = UserConsentVerifier::CheckAvailabilityAsync().get();
        if (status == UserConsentVerifierAvailability::NotConfiguredForUser ||
            status == UserConsentVerifierAvailability::DeviceNotPresent)
            return Consent::Unconfigured;
        if (status != UserConsentVerifierAvailability::Available || !IsWindow(window))
            return Consent::Denied;

        const winrt::hstring message(reason.toStdWString());
        auto interop = winrt::get_activation_factory<UserConsentVerifier, ::IUserConsentVerifierInterop>();
        auto request = winrt::capture<winrt::Windows::Foundation::IAsyncOperation<UserConsentVerificationResult>>(
            interop, &::IUserConsentVerifierInterop::RequestVerificationForWindowAsync,
            window, reinterpret_cast<HSTRING>(winrt::get_abi(message)));
        if (request.get() == UserConsentVerificationResult::Verified)
            return Consent::Verified;
    } catch (...) {
        // Once verification starts, failure or cancellation must never open a fallback prompt.
    }
    return Consent::Denied;
}
#endif
}

void verifyOwner(QWidget *parent, const QString &reason, std::function<void(bool)> done)
{
#ifdef MEETDESK_HAS_HELLO
    if (QOperatingSystemVersion::current() >= QOperatingSystemVersion::Windows11) {
        auto *watcher = new QFutureWatcher<Consent>(parent);
        QObject::connect(watcher, &QFutureWatcher<Consent>::finished, parent,
                         [watcher, parent, reason, done = std::move(done)] {
            watcher->deleteLater();
            const auto result = watcher->result();
            if (result == Consent::Unconfigured)
                confirmUse(parent, reason, done);
            else
                done(result == Consent::Verified);
        });
        const auto window = reinterpret_cast<HWND>(parent->window()->winId());
        watcher->setFuture(QtConcurrent::run(windowsHello, window, reason));
        return;
    }
#endif
    confirmUse(parent, reason, std::move(done));
}
}
