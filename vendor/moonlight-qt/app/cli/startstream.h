#pragma once

#include <QObject>

class Session;
class StreamingPreferences;

namespace CliStartStream
{

class Launcher : public QObject
{
    Q_OBJECT

public:
    explicit Launcher(QString computer, QString app, StreamingPreferences* preferences,
                      QObject* parent = nullptr);

    Q_INVOKABLE bool isExecuted() const;
    Q_INVOKABLE void execute();

signals:
    void sessionCreated(QString appName, Session* session);

private:
    void startMeetDeskStream();

    QString m_Computer;
    QString m_App;
    StreamingPreferences* m_Preferences;
    bool m_Executed = false;
};

}
