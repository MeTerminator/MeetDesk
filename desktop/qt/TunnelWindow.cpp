#include "SessionWindowBase.h"
#include "ElidedLabel.h"
#include "ControlMenuIcons.h"

#include <QDialog>
#include <QDialogButtonBox>
#include <QFormLayout>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QIntValidator>
#include <QJsonArray>
#include <QJsonObject>
#include <QLineEdit>
#include <QMap>
#include <QPushButton>
#include <QSizePolicy>
#include <QString>
#include <QTreeWidget>
#include <QTreeWidgetItem>
#include <QVBoxLayout>
#include <QWidget>

namespace meetdesk::session {
namespace {

class TunnelWindow : public SessionWindow
{
public:
  explicit TunnelWindow(const QString& device) : SessionWindow(device)
  {
    setWindowTitle("端口映射");
    resize(920, 680);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(24, 16, 24, 24);
    layout->setSpacing(20);
    auto* heading = new QHBoxLayout;
    heading->setSpacing(10);
    status->setContentsMargins(0, 2, 0, 2);
    auto* deviceHeading = new ElidedLabel(device);
    deviceHeading->setProperty("type", "title");
    deviceHeading->setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Preferred);
    heading->addWidget(deviceHeading);
    heading->addWidget(status);
    heading->addStretch();
    layout->addLayout(heading);
    auto* card = new QWidget;
    card->setObjectName("mappingPanel");
    auto* list = new QVBoxLayout(card);
    list->setContentsMargins(1, 1, 1, 1);
    list->setSpacing(0);
    auto* toolbar = new QHBoxLayout;
    toolbar->setContentsMargins(14, 8, 10, 8);
    toolbar->addWidget(label("映射列表"));
    toolbar->addStretch();
    add = new QPushButton("添加");
#ifdef Q_OS_WIN
    add->setIcon(bundledControlIcon("add"));
#endif
    toolbar->addWidget(add);
    list->addLayout(toolbar);
    mappings = new QTreeWidget;
    mappings->setRootIsDecorated(false);
    mappings->setHeaderLabels({"名称", "本地端口", "目标地址", "目标端口", "映射状态", "操作"});
    mappings->header()->setSectionResizeMode(QHeaderView::Stretch);
    list->addWidget(mappings, 1);
    auto* emptyLayout = new QVBoxLayout(mappings->viewport());
    empty = new QWidget;
    auto* prompt = new QVBoxLayout(empty);
    auto* illustration = label();
    illustration->setAlignment(Qt::AlignCenter);
    illustration->setPixmap(bundledControlIcon("shippingbox", true, QColor("#80bde6"))
                             .pixmap(QSize(64, 64), devicePixelRatioF()));
    prompt->addWidget(illustration);
    prompt->addWidget(label("暂无映射规则"), 0, Qt::AlignCenter);
    auto* first = new QPushButton("添加");
    first->setMinimumWidth(72);
    prompt->addWidget(first, 0, Qt::AlignCenter);
    emptyLayout->addWidget(empty, 0, Qt::AlignCenter);
    layout->addWidget(card, 1);
    setCentralWidget(content);
    for (auto* button : {add, first})
      connect(button, &QPushButton::clicked, this, [this] { addRule(); });
    add->setEnabled(false);
    empty->setEnabled(false);
  }

protected:
  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    if (text(event, "event") == "mappings" || text(event, "event") == "peer")
      status->setText("🟢 已连接");
    if (text(event, "event") == "mappingListener") {
      const auto port = QString::number(number(event, "local"));
      const auto state = flag(event, "listening") ? "监听中" : "监听失败";
      listenerStates.insert(port, state);
      for (auto* row : mappings->findItems(port, Qt::MatchExactly, 1))
        row->setText(4, state);
      return;
    }
    if (text(event, "event") != "mappings")
      return;
    mappings->clear();
    const auto names = event["names"].toObject();
    for (const auto value : event["items"].toArray()) {
      const auto rule = value.toArray();
      if (rule.size() < 3) continue;
      const int local = rule[0].toInt();
      const auto key = QString::number(local);
      const auto host = rule[1].toString(), port = QString::number(rule[2].toInt());
      auto name = names[key].toString();
      auto* row = new QTreeWidgetItem(mappings, {name.isEmpty() ? host + ":" + port : name,
                                                 key, host, port, listenerStates.value(key, "正在启用")});
      auto* remove = new QPushButton("移除");
      remove->setProperty("kind", "danger");
      mappings->setItemWidget(row, 5, remove);
      connect(remove, &QPushButton::clicked, this, [this, local] {
        listenerStates.remove(QString::number(local));
        send({{"action", "removeMapping"}, {"local", local}});
      });
    }
    empty->setVisible(mappings->topLevelItemCount() == 0);
    empty->setEnabled(true);
    add->setEnabled(true);
  }

private:
  QTreeWidget* mappings;
  QMap<QString, QString> listenerStates;
  QPushButton* add;
  QWidget* empty;

  void addRule()
  {
    auto* dialog = new QDialog(this);
    dialog->setWindowTitle("添加映射规则");
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->setWindowModality(Qt::WindowModal);
    auto* layout = new QVBoxLayout(dialog);
    layout->setContentsMargins(20, 18, 20, 18);
    layout->addWidget(title("添加映射规则"));
    auto* card = new QWidget;
    card->setObjectName("card");
    auto* form = new QFormLayout(card);
    form->setRowWrapPolicy(QFormLayout::WrapLongRows);
    form->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);
    form->setVerticalSpacing(14);
    form->setContentsMargins(16, 16, 16, 16);
    auto* name = new QLineEdit;
    name->setPlaceholderText("名称");
    auto* local = new QLineEdit;
    auto* host = new QLineEdit("127.0.0.1");
    auto* port = new QLineEdit;
    for (auto* field : {local, port}) {
      field->setValidator(new QIntValidator(1, 65535, field));
      field->setPlaceholderText("请输入端口");
    }
    form->setLabelAlignment(Qt::AlignLeft | Qt::AlignVCenter);
    form->setFormAlignment(Qt::AlignVCenter);
    form->setHorizontalSpacing(18);
    form->addRow("名称", name);
    form->addRow("本地端口", local);
    form->addRow("目标地址", host);
    form->addRow("目标端口", port);
    layout->addWidget(card);
    auto* error = label();
    error->setProperty("type", "error");
    layout->addWidget(error);
    auto* buttons = new QDialogButtonBox;
    auto* save = buttons->addButton("保存后立即启用", QDialogButtonBox::AcceptRole);
    save->setProperty("kind", "primary");
    buttons->addButton("取消", QDialogButtonBox::RejectRole);
    layout->addWidget(buttons);
    save->setEnabled(false);
    for (auto* field : {name, local, host, port})
      connect(field, &QLineEdit::textChanged, dialog, [=] {
        const bool duplicate = !mappings->findItems(QString::number(local->text().toInt()), Qt::MatchExactly, 1).isEmpty();
        error->setText(duplicate ? "该本地端口已有映射。" : "");
        save->setEnabled(!duplicate && !name->text().trimmed().isEmpty() && !host->text().trimmed().isEmpty()
                         && local->hasAcceptableInput() && port->hasAcceptableInput());
      });
    connect(buttons, &QDialogButtonBox::accepted, dialog, [=] {
      send({{"action","addMapping"}, {"name",name->text().trimmed()}, {"local",local->text().toInt()},
            {"host",host->text().trimmed()}, {"port",port->text().toInt()}});
      dialog->accept();
    });
    connect(buttons, &QDialogButtonBox::rejected, dialog, &QDialog::reject);
    dialog->resize(496, dialog->sizeHint().height());
    dialog->open();
    name->setFocus();
  }
};

} // namespace

SessionWindow* createTunnelWindow(const QString& device)
{
  return new TunnelWindow(device);
}

} // namespace meetdesk::session
