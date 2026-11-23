#include "TerminalScreen.h"

#include <QApplication>
#include <QClipboard>
#include <QFontDatabase>
#include <QInputMethodEvent>
#include <QKeyEvent>
#include <QPainter>

TerminalScreen::TerminalScreen(QWidget *parent,
                               std::function<void(QString)> input,
                               std::function<void(int, int)> dimensions)
    : QWidget(parent, Qt::Window), terminal(vterm_new(28, 96)),
      screen(vterm_obtain_screen(terminal)), write(std::move(input)),
      resizeRemote(std::move(dimensions)) {
  setAttribute(Qt::WA_InputMethodEnabled);
  setFocusPolicy(Qt::StrongFocus);
  auto fixed = QFontDatabase::systemFont(QFontDatabase::FixedFont);
  fixed.setPointSize(11);
  setFont(fixed);
  cellWidth = qMax(1, fontMetrics().horizontalAdvance('M'));
  cellHeight = fontMetrics().height();
  vterm_set_utf8(terminal, 1);
  vterm_screen_enable_altscreen(screen, 1);
  vterm_screen_reset(screen, 1);
  vterm_output_set_callback(
      terminal,
      [](const char *data, size_t size, void *user) {
        static_cast<TerminalScreen *>(user)->write(
            QString::fromUtf8(data, size));
      },
      this);
  resize(800, 490);
}

TerminalScreen::~TerminalScreen() { vterm_free(terminal); }

void TerminalScreen::append(const QByteArray &bytes) {
  vterm_input_write(terminal, bytes.constData(), bytes.size());
  vterm_screen_flush_damage(screen);
  update();
}

void TerminalScreen::resizeEvent(QResizeEvent *) {
  const int rows = qBound(1, height() / cellHeight, 500);
  const int cols = qBound(1, width() / cellWidth, 1000);
  vterm_set_size(terminal, rows, cols);
  resizeRemote(rows, cols);
}

void TerminalScreen::paintEvent(QPaintEvent *) {
  QPainter painter(this);
  const QColor base("#202020"), ink("#dedede");
  painter.fillRect(rect(), base);
  int rows, cols;
  vterm_get_size(terminal, &rows, &cols);
  VTermPos cursor;
  vterm_state_get_cursorpos(vterm_obtain_state(terminal), &cursor);
  auto color = [this](VTermColor c, QColor fallback) {
    if (VTERM_COLOR_IS_DEFAULT_FG(&c) || VTERM_COLOR_IS_DEFAULT_BG(&c))
      return fallback;
    vterm_screen_convert_color_to_rgb(screen, &c);
    return QColor(c.rgb.red, c.rgb.green, c.rgb.blue);
  };
  for (int y = 0; y < rows; ++y) {
    for (int x = 0; x < cols; ++x) {
      VTermScreenCell cell{};
      if (!vterm_screen_get_cell(screen, {y, x}, &cell) ||
          cell.chars[0] == UINT32_MAX)
        continue;
      auto fg = color(cell.fg, ink), bg = color(cell.bg, base);
      if (cell.attrs.reverse)
        std::swap(fg, bg);
      if (x == cursor.col && y == cursor.row)
        bg = QColor("#486277");
      const QRect box(x * cellWidth, y * cellHeight,
                      qMax(1, int(cell.width)) * cellWidth, cellHeight);
      if (bg != base)
        painter.fillRect(box, bg);
      if (!cell.chars[0] || cell.attrs.conceal)
        continue;
      QString glyph;
      for (auto c : cell.chars) {
        if (!c)
          break;
        glyph += QChar::fromUcs4(c);
      }
      auto face = font();
      face.setBold(cell.attrs.bold);
      face.setItalic(cell.attrs.italic);
      face.setUnderline(cell.attrs.underline);
      painter.setFont(face);
      painter.setPen(fg);
      painter.drawText(box, Qt::AlignLeft | Qt::AlignVCenter, glyph);
    }
  }
}

void TerminalScreen::inputMethodEvent(QInputMethodEvent *event) {
  if (!event->commitString().isEmpty())
    write(event->commitString());
}

void TerminalScreen::keyPressEvent(QKeyEvent *event) {
  if (event->matches(QKeySequence::Paste)) {
    vterm_keyboard_start_paste(terminal);
    write(QApplication::clipboard()->text());
    vterm_keyboard_end_paste(terminal);
    return;
  }
  const auto modifiers = event->modifiers();
#ifdef Q_OS_MACOS
  const bool ctrl = modifiers.testFlag(Qt::MetaModifier);
#else
  const bool ctrl = modifiers.testFlag(Qt::ControlModifier);
#endif
  auto mod = static_cast<VTermModifier>(
      (ctrl ? VTERM_MOD_CTRL : 0) |
      (modifiers.testFlag(Qt::AltModifier) ? VTERM_MOD_ALT : 0) |
      (modifiers.testFlag(Qt::ShiftModifier) ? VTERM_MOD_SHIFT : 0));
  static const QMap<int, VTermKey> special{
      {Qt::Key_Return, VTERM_KEY_ENTER},
      {Qt::Key_Enter, VTERM_KEY_ENTER},
      {Qt::Key_Tab, VTERM_KEY_TAB},
      {Qt::Key_Backtab, VTERM_KEY_TAB},
      {Qt::Key_Backspace, VTERM_KEY_BACKSPACE},
      {Qt::Key_Escape, VTERM_KEY_ESCAPE},
      {Qt::Key_Left, VTERM_KEY_LEFT},
      {Qt::Key_Right, VTERM_KEY_RIGHT},
      {Qt::Key_Down, VTERM_KEY_DOWN},
      {Qt::Key_Up, VTERM_KEY_UP},
      {Qt::Key_Home, VTERM_KEY_HOME},
      {Qt::Key_End, VTERM_KEY_END},
      {Qt::Key_Delete, VTERM_KEY_DEL},
      {Qt::Key_Insert, VTERM_KEY_INS},
      {Qt::Key_PageUp, VTERM_KEY_PAGEUP},
      {Qt::Key_PageDown, VTERM_KEY_PAGEDOWN}};
  auto key = special.value(event->key(), VTERM_KEY_NONE);
  if (event->key() >= Qt::Key_F1 && event->key() <= Qt::Key_F12)
    key = static_cast<VTermKey>(
        VTERM_KEY_FUNCTION(event->key() - Qt::Key_F1 + 1));
  if (key != VTERM_KEY_NONE)
    vterm_keyboard_key(terminal, key, mod);
  else if (ctrl && event->key() >= Qt::Key_A && event->key() <= Qt::Key_Z)
    vterm_keyboard_unichar(terminal, 'a' + event->key() - Qt::Key_A, mod);
  else if (!event->text().isEmpty())
    for (auto c : event->text().toUcs4())
      vterm_keyboard_unichar(
          terminal, c, static_cast<VTermModifier>(mod & ~VTERM_MOD_SHIFT));
}
