#include "SessionWindowBase.h"
#include "VerifyOwner.h"
#include <QCheckBox>
#include <QDialog>
#include <QHBoxLayout>
#include <QLineEdit>
#include <QPushButton>
#include <QVBoxLayout>

namespace meetdesk::session {

void SessionWindow::handleHostPassword(const QJsonObject& event, bool terminal)
{
  const auto type = text(event, "event");
  const int id = number(event, "id");
  if (id <= 0) return;
  if (type == "hostPassword" && flag(event, "terminal") == terminal) {
    if (passwordDialog) passwordDialog->accept();
    passwordContext = event;
    if (terminal || (flag(event, "locked") && flag(event, "saved")))
      showHostPassword();
  } else if (id == number(passwordContext, "id")) {
    if (type == "hostPasswordClosed") {
      passwordContext = {};
      if (passwordDialog) passwordDialog->accept();
    } else if (type == "hostPasswordResult") {
      if (event.contains("saved")) passwordContext["saved"] = flag(event, "saved");
      const auto error = text(event, "error");
      const auto op = text(event, "op");
      if (passwordDialog && (!error.isEmpty() || (terminal && op == "forget"))) {
        passwordDialog->setEnabled(true);
        auto* notice = passwordDialog->findChild<QLabel*>("passwordNotice");
        notice->setText(error.isEmpty() ? "已清除保存的密码，请手动输入。" : error);
        passwordDialog->findChild<QPushButton*>("useSaved")->setVisible(flag(event, "saved"));
        passwordDialog->findChild<QPushButton*>("forget")->setVisible(flag(event, "saved"));
      } else if (passwordDialog) {
        passwordDialog->accept();
      }
      if (!error.isEmpty()) status->setText(error);
      else if (op == "forget") status->setText("已从本机清除系统密码");
      else if (op == "save") status->setText("系统密码已在本机加密保存");
      else if (op != "cancel") status->setText(terminal ? "正在验证系统密码…" : "已请求解锁，请查看远程屏幕");
    }
  }
}

void SessionWindow::showHostPassword()
{
  if (!supportsHostPassword() || passwordDialog) return;
  const bool terminal = flag(passwordContext, "terminal");
  const bool saved = flag(passwordContext, "saved");
  const int id = number(passwordContext, "id");
  const auto platform = text(passwordContext, "platform");
  auto* dialog = new QDialog(this);
  passwordDialog = dialog;
  dialog->setAttribute(Qt::WA_DeleteOnClose);
  dialog->setWindowTitle(terminal ? "验证身份以进入终端" : "系统密码与解锁");
  dialog->setMinimumWidth(390);
  auto* layout = new QVBoxLayout(dialog);
  layout->setContentsMargins(22, 20, 22, 18);
  layout->setSpacing(12);
  auto* target = title(QString("%1 · %2").arg(device, platform));
  target->setWordWrap(true);
  layout->addWidget(target);
  auto* notice = label(terminal
    ? "被控电脑已锁屏。请验证当前用户的系统密码，仅进入终端，屏幕将保持锁定。"
    : "密码仅在本机加密保存。解锁前请确认远程屏幕已选中正确用户的密码输入框。");
  notice->setObjectName("passwordNotice");
  notice->setWordWrap(true);
  layout->addWidget(notice);
  auto* use = new QPushButton(terminal ? "验证并使用已保存密码" : "验证并解锁");
  use->setObjectName("useSaved");
  use->setVisible(saved);
  use->setProperty("kind", "primary");
  layout->addWidget(use);
  auto* field = new QLineEdit;
  field->setEchoMode(QLineEdit::Password);
  field->setInputMethodHints(Qt::ImhHiddenText | Qt::ImhSensitiveData | Qt::ImhNoPredictiveText);
  field->setMaxLength(1024);
  field->setPlaceholderText(platform == "Windows" ? "Windows 登录密码（非 PIN）" : "macOS 登录密码");
  layout->addWidget(field);
  auto* remember = new QCheckBox("验证通过后在本机加密保存");
  remember->setVisible(terminal);
  layout->addWidget(remember);
  auto* row = new QHBoxLayout;
  auto* clear = new QPushButton("清除密码");
  clear->setObjectName("forget");
  clear->setVisible(saved);
  row->addWidget(clear);
  row->addStretch();
  auto* cancel = new QPushButton("取消");
  row->addWidget(cancel);
  auto* save = new QPushButton(saved ? "更新密码" : "保存到本机");
  save->setVisible(!terminal);
  save->setEnabled(false);
  row->addWidget(save);
  auto* manual = new QPushButton(terminal ? "验证并进入" : "仅解锁一次");
  manual->setEnabled(false);
  row->addWidget(manual);
  layout->addLayout(row);
  for (auto* button : {use, clear, cancel, save, manual}) button->setAutoDefault(false);

  connect(field, &QLineEdit::textChanged, dialog, [=](const QString& value) {
    const bool valid = !value.isEmpty() && value.toUtf8().size() <= 1024;
    save->setEnabled(valid);
    manual->setEnabled(valid);
    use->setEnabled(value.isEmpty());
  });
  auto apply = [this, dialog, id, field](const QString& op) {
    if (passwordDialog != dialog || number(passwordContext, "id") != id || !dialog->isVisible()) return;
    dialog->setEnabled(false);
    QJsonObject request{{"action","hostPassword"}, {"id",id}, {"op",op}};
    if (op == "save" || op == "manual" || op == "manualSave") request.insert("password", field->text());
    field->clear();
    send(request);
  };
  connect(clear, &QPushButton::clicked, dialog, [apply] { apply("forget"); });
  connect(save, &QPushButton::clicked, dialog, [apply] { apply("save"); });
  connect(manual, &QPushButton::clicked, dialog, [apply, remember] {
    apply(remember->isChecked() ? "manualSave" : "manual");
  });
  connect(cancel, &QPushButton::clicked, dialog, &QDialog::reject);
  connect(use, &QPushButton::clicked, dialog, [this, dialog, apply, notice, terminal] {
    dialog->setEnabled(false);
    const auto reason = terminal ? QString("验证身份以进入「%1」的终端").arg(device)
                                 : QString("使用已保存的系统密码解锁「%1」").arg(device);
    verifyOwner(dialog, reason, [dialog, apply, notice](bool verified) {
      if (verified) apply("saved");
      else {
        dialog->setEnabled(true);
        notice->setText("本机验证未通过或已取消，可重试或手动输入。");
      }
    });
  });
  connect(dialog, &QDialog::finished, this, [this, field, terminal, id](int result) {
    field->clear();
    passwordDialog = nullptr;
    if (terminal && result == QDialog::Rejected && number(passwordContext, "id") == id)
      send({{"action","hostPassword"}, {"id",id}, {"op","cancel"}});
  });
  dialog->open();
  QTimer::singleShot(60000, dialog, &QDialog::reject);
}

} // namespace meetdesk::session
