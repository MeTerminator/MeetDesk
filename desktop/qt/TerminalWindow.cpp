#include "SessionWindowBase.h"
#include "TerminalScreen.h"
#include "ElidedLabel.h"

#include <QByteArray>
#include <QDateTime>
#include <QDialog>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QInputDialog>
#include <QJsonObject>
#include <QMap>
#include <QMenu>
#include <QPushButton>
#include <QSize>
#include <QString>
#include <QTreeWidget>
#include <QTreeWidgetItem>
#include <QVBoxLayout>
#include <QWidget>

namespace meetdesk::session {
namespace {

class TerminalWindow : public SessionWindow
{
public:
  explicit TerminalWindow(const QString& device) : SessionWindow(device)
  {
    setWindowTitle("终端远控");
    resize(680, 480);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(20, 20, 20, 20);
    auto* header = new QHBoxLayout;
    header->setSpacing(12);
    auto* deviceName = new ElidedLabel(device);
    deviceName->setProperty("type", "title");
    deviceName->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    header->addWidget(deviceName, 1);
    status->setContentsMargins(0, 5, 0, 5);
    header->addWidget(status);
    create = new QPushButton("创建会话");
    create->setProperty("kind", "primary");
    create->setEnabled(false);
    header->addWidget(create);
    layout->addLayout(header);
    sessions = new QTreeWidget;
    sessions->setHeaderHidden(true);
    sessions->setRootIsDecorated(false);
    sessions->setColumnCount(2);
    sessions->header()->setStretchLastSection(false);
    sessions->header()->setSectionResizeMode(0, QHeaderView::Stretch);
    sessions->header()->setSectionResizeMode(1, QHeaderView::ResizeToContents);
    auto* emptyLayout = new QVBoxLayout(sessions->viewport());
    empty = label("暂无终端会话");
    empty->setAlignment(Qt::AlignCenter);
    empty->setProperty("type", "status");
    empty->setAttribute(Qt::WA_TransparentForMouseEvents);
    emptyLayout->addWidget(empty);
    layout->addWidget(sessions, 1);
    setCentralWidget(content);
    connect(create, &QPushButton::clicked, this, [this] {
      send({{"action","terminalOpen"}, {"id",nextId++}});
    });
  }

protected:
  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    handleHostPassword(event, true);
    const auto type = text(event, "event");
    const int id = number(event, "id");
    if (type == "peer") {
      status->setText("🟢 已连接");
      create->setEnabled(true);
    } else if (type == "terminalOpened" && flag(event, "success")) {
      if (!screens.contains(id))
        addSession(id);
    } else if (type == "terminalOpened" || type == "terminalError") {
      status->setText(text(event, "text"));
    } else if (type == "terminalData") {
      if (auto* screen = screens.value(id))
        screen->append(QByteArray::fromBase64(text(event, "data").toLatin1()));
    } else if (type == "terminalClosed") {
      delete screens.take(id);
      delete rows.take(id);
      empty->setVisible(rows.isEmpty());
      status->setText(QString("会话已结束 · 退出码 %1").arg(number(event, "code")));
    } else if (type == "message" && (flag(event, "retry") || text(event, "kind") == "error")) {
      create->setEnabled(false);
      qDeleteAll(screens);
      screens.clear();
      rows.clear();
      sessions->clear();
      empty->show();
    }
  }

private:
  QPushButton* create;
  QLabel* empty;
  QTreeWidget* sessions;
  QMap<int, TerminalScreen*> screens;
  QMap<int, QTreeWidgetItem*> rows;
  int nextId = 1;

  void addSession(int id)
  {
    auto* screen = new TerminalScreen(this,
      [this, id](const QString& data) { send({{"action","terminalInput"},{"id",id},{"data",data}}); },
      [this, id](int rows, int cols) { send({{"action","terminalResize"},{"id",id},{"rows",rows},{"cols",cols}}); });
    screens.insert(id, screen);
    screen->setWindowTitle(QString("session%1").arg(id));
    auto* row = new QTreeWidgetItem;
    rows.insert(id, row);
    sessions->insertTopLevelItem(0, row);
    empty->hide();
    const auto date = QDateTime::currentDateTime().toString("yyyy-MM-dd HH:mm");
    row->setText(0, screen->windowTitle() + "\n" + date);
    row->setSizeHint(0, QSize(150, 56));
    auto* actions = new QWidget;
    auto* buttons = new QHBoxLayout(actions);
    buttons->setContentsMargins(0, 0, 8, 0);
    buttons->setSpacing(8);
    auto* open = new QPushButton("打开终端");
    buttons->addWidget(open, 0, Qt::AlignVCenter);
    connect(open, &QPushButton::clicked, screen, [screen] {
      screen->showNormal();
      screen->raise();
      screen->activateWindow();
    });
    auto* more = new QPushButton("···");
    more->setAccessibleName("会话操作");
    more->setStyleSheet("QPushButton::menu-indicator { image: none; width: 0px; }");
    auto* menu = new QMenu(more);
    more->setMenu(menu);
    buttons->addWidget(more, 0, Qt::AlignVCenter);
    sessions->setItemWidget(row, 1, actions);
    const auto buttonSize = open->sizeHint();
    open->setFixedSize(buttonSize);
    more->setFixedSize(buttonSize.height(), buttonSize.height());
    menu->addAction("重命名", screen, [this, screen, id, date] {
      auto* dialog = new QInputDialog(this);
      dialog->setAttribute(Qt::WA_DeleteOnClose);
      dialog->setWindowTitle("重命名会话");
      dialog->setLabelText("名称");
      dialog->setTextValue(screen->windowTitle());
      connect(dialog, &QDialog::accepted, screen, [this, screen, id, date, dialog] {
        const auto name = dialog->textValue().trimmed();
        if (!name.isEmpty()) {
          screen->setWindowTitle(name);
          rows.value(id)->setText(0, name + "\n" + date);
        }
      });
      dialog->open();
    });
    menu->addAction("终止会话", this, [this, id] { send({{"action","terminalClose"},{"id",id}}); });
    screen->show();
  }
};

} // namespace

SessionWindow* createTerminalWindow(const QString& device)
{
  return new TerminalWindow(device);
}

} // namespace meetdesk::session
