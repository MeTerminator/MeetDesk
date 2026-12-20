#pragma once

#include <QImage>
#include <QJsonObject>
#include <QLabel>
#include <QMainWindow>
#include <QPointer>
#include <QTimer>
#include <QStringList>
#include <memory>

namespace meetdesk::session {

struct Inbox;
struct Outbox;

QString text(const QJsonObject& event, const char* key);
int number(const QJsonObject& event, const char* key);
bool flag(const QJsonObject& event, const char* key);
QLabel* label(const QString& content = {});
QLabel* title(const QString& content);

class SessionWindow : public QMainWindow
{
public:
  explicit SessionWindow(const QString& name);
  ~SessionWindow() override;

protected:
  const QString device;
  QLabel* status;
  bool ready = false;

  void customEvent(QEvent* event) override;
  void activateSession();
#ifdef Q_OS_WIN
  bool nativeEvent(const QByteArray& type, void* message, qintptr* result) override;
#endif
  void send(const QJsonObject& command);
  void handleHostPassword(const QJsonObject& event, bool terminal);
  void showHostPassword();
  bool supportsHostPassword() const { return !passwordContext.isEmpty(); }
  void recordInputSample(qint64 elapsedMs);
  void closeEvent(QCloseEvent* event) override;
  void recycleFrame(QImage image);
  virtual void showFrame(QImage) {}
  virtual void receive(const QJsonObject& event);

private:
  QJsonObject passwordContext;
  QPointer<QDialog> passwordDialog;
  void launchNextApp();
  QStringList pendingApps;
  bool appCatalogSupported = false;
  QTimer appTimeout;
  std::shared_ptr<Inbox> inbox;
  std::shared_ptr<Outbox> outbox;
};

SessionWindow* createRemoteWindow(const QString& device, bool viewOnly);
SessionWindow* createFileWindow(const QString& device);
SessionWindow* createTunnelWindow(const QString& device);
SessionWindow* createTerminalWindow(const QString& device);

} // namespace meetdesk::session
