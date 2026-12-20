#pragma once

#include <QDialog>
#include <QJsonArray>
#include <QJsonObject>
#include <functional>

class QButtonGroup;
class QLabel;
class QPushButton;
class QScrollArea;
class QToolButton;

class WirelessDisplay final : public QDialog {
public:
    explicit WirelessDisplay(QWidget *parent);
    QToolButton *button;
    std::function<void(const QJsonObject &)> submit;
    void updateDevices(const QJsonArray &devices, const QString &local, bool busy, bool stale,
                       const QString &direction = {});
    void showError(const QString &message);
    bool awaitingConnection() const { return waiting; }

private:
    void rebuild();
    void place();
    void paintEvent(QPaintEvent *) override;
    void hideEvent(QHideEvent *) override;

    QToolButton *refresh;
    QScrollArea *list;
    QLabel *alert;
    QPushButton *settings;
    QWidget *directionPicker;
    QButtonGroup *directions;
    int currentDirection = -1;
    int focusedDirection = -1;
    QJsonArray ready, other;
    QString blocker;
    bool waiting = false;
    bool active = false;
    bool expanded = true;
    int arrow = 0;
};
