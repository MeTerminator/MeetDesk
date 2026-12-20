#pragma once

#include <QDialog>
#include <functional>

class QLabel;
class QLineEdit;
class QPushButton;

namespace ClientLock {

class Page final : public QWidget {
public:
    Page();
    void updateState(const QString &username, bool signedIn, bool available, const QString &message);
    QPushButton *unlock;

private:
    void resizeEvent(QResizeEvent *) override;
    void paintEvent(QPaintEvent *) override;
    QLabel *title, *description, *identity, *status;
};

enum class Mode { Lock, Set, Change, Unlock, Login };

class Prompt final : public QDialog {
public:
    Prompt(QWidget *parent, Mode mode);
    void showError(const QString &message);
    void setBusy(bool busy);
    std::function<void(const QString &, const QString &)> submit;

private:
    QLineEdit *current = nullptr, *password, *confirmation = nullptr;
    QPushButton *confirm;
    QLabel *error;
};

} // namespace ClientLock
