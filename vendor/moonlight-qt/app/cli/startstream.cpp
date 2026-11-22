#include "startstream.h"
#include "backend/nvhttp.h"
#include "streaming/session.h"

#include <QCoreApplication>
#include <QTimer>

namespace CliStartStream
{

Launcher::Launcher(QString computer, QString app, StreamingPreferences* preferences, QObject* parent)
    : QObject(parent),
      m_Computer(std::move(computer)),
      m_App(std::move(app)),
      m_Preferences(preferences)
{
}

bool Launcher::isExecuted() const
{
    return m_Executed;
}

void Launcher::execute()
{
    if (!m_Executed) {
        m_Executed = true;
        QTimer::singleShot(0, this, &Launcher::startMeetDeskStream);
    }
}

void Launcher::startMeetDeskStream()
{
    const auto address = qEnvironmentVariable("MEETDESK_MOONLIGHT_RELAY");
    const auto loopback = QStringLiteral("127.0.0.1:");
    bool validPort = false;
    const auto port = address.mid(loopback.size()).toUShort(&validPort);
    const QSslCertificate certificate(qgetenv("MEETDESK_MOONLIGHT_CERT"));
    if (m_Computer == address && address.startsWith(loopback) && validPort && port > 5 && !certificate.isNull()) {
        try {
            NvHTTP http(NvAddress(QStringLiteral("127.0.0.1"), port), port - 5, certificate, false);
            auto computer = std::make_unique<NvComputer>(http, http.getServerInfo(NvHTTP::NVLL_ERROR, true));
            for (auto app : http.getAppList()) {
                if (app.name == m_App && (computer->currentGameId == 0 || computer->currentGameId == app.id)) {
                    auto host = computer.get();
                    auto session = new Session(host, app, m_Preferences, std::move(computer));
                    emit sessionCreated(app.name, session);
                    return;
                }
            }
        }
        catch (const std::exception& error) {
            qWarning() << "MeetDesk stream setup failed:" << error.what();
        }
    }
    QCoreApplication::exit(1);
}

}
