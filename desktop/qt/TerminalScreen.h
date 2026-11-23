#pragma once

#include <QWidget>
#include <functional>
#include <vterm.h>

class TerminalScreen : public QWidget {
public:
  TerminalScreen(QWidget *parent, std::function<void(QString)> write,
                 std::function<void(int, int)> resizeRemote);
  ~TerminalScreen() override;
  void append(const QByteArray &bytes);

protected:
  void paintEvent(QPaintEvent *) override;
  void resizeEvent(QResizeEvent *) override;
  void keyPressEvent(QKeyEvent *) override;
  void inputMethodEvent(QInputMethodEvent *) override;
  bool focusNextPrevChild(bool) override { return false; }

private:
  VTerm *terminal;
  VTermScreen *screen;
  std::function<void(QString)> write;
  std::function<void(int, int)> resizeRemote;
  int cellWidth, cellHeight;
};
