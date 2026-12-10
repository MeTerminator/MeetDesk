#include "SessionWindow.h"

#include <QApplication>
#include <QColor>
#include <QPalette>

void
applyMeetDeskStyle()
{
  const auto native = qApp->palette();
  const bool dark = native.color(QPalette::Window).lightness() < 128;
  const QColor background(dark ? "#111a25" : "#f8fbfd");
  const QColor surface(dark ? "#1a2735" : "#ffffff");
  const QColor sidebar(dark ? "#16212e" : "#f0f4f7");
  const QColor border(dark ? "#314357" : "#cfdde7");
  const QColor ink(dark ? "#e7f1f9" : "#132a3e");
  const QColor muted(dark ? "#a9bfd1" : "#4c667a");
  const QColor accent(dark ? "#8fb9ff" : "#0b66dd");
  const QColor selected(dark ? "#253e61" : "#def0ff");

  QPalette palette(native);
  palette.setColor(QPalette::Window, background);
  palette.setColor(QPalette::Base, surface);
  palette.setColor(QPalette::AlternateBase, sidebar);
  palette.setColor(QPalette::WindowText, ink);
  palette.setColor(QPalette::Text, ink);
  palette.setColor(QPalette::ButtonText, ink);
  palette.setColor(QPalette::Button, surface);
  palette.setColor(QPalette::Link, accent);
  palette.setColor(QPalette::PlaceholderText, muted);
  for (auto role : {QPalette::ButtonText, QPalette::WindowText, QPalette::Text})
    palette.setColor(QPalette::Disabled, role, muted);
  palette.setColor(QPalette::Highlight, selected);
  palette.setColor(QPalette::HighlightedText, ink);
  qApp->setPalette(palette);

  qApp->setStyleSheet(QString(R"(
        QWidget#card, QWidget#sessionBar, QWidget#loginCard, QWidget#filePanel {
            background: %2; border: 1px solid %4; border-radius: 10px;
        }
        QWidget#sessionBar { background: %3; border: 0; border-bottom: 1px solid %4; border-radius: 0; }
        QWidget#sessionBar QToolButton, QWidget#sessionBar QPushButton, QPushButton#folderTool {
            background: transparent; border: 1px solid transparent; min-height: 0; padding: 2px;
        }
        QWidget#sessionBar QToolButton:hover, QWidget#sessionBar QPushButton:hover,
        QPushButton#folderTool:hover:enabled { background: %7; }
        QWidget#sessionBar QToolButton:focus, QWidget#sessionBar QPushButton:focus,
        QPushButton#folderTool:focus { border-color: %8; }
        QWidget#sessionBar QToolButton::menu-indicator { image: none; }
        QWidget#sessionBar QToolButton#controlCenter { background: %2; border-color: %4; padding: 3px 9px; }
        QWidget#sessionBar QToolButton#captionClose:hover { background: #ba353d; }
        QLabel#sessionToast { color: %5; background: %2; border: 1px solid %4; border-radius: 8px; padding: 7px 16px; }
        QLabel[type="error"] { color: %9; }
        QWidget#workspaceRail { background: %3; border: 1px solid %4; border-radius: 12px; }
        QLabel[type="title"] { color: %5; font-size: 17px; font-weight: 650; border: none; }
        QLabel[type="status"] { color: %6; border: none; }
        QLabel#notice { color: %5; background: %7; padding: 8px 12px; border-radius: 6px; }
        QLineEdit, QComboBox, QSpinBox {
            background: %2; color: %5; border: 1px solid %4; border-radius: 6px; min-height: 25px; padding: 2px 7px;
        }
        QLineEdit:focus, QComboBox:focus, QSpinBox:focus { border: 1px solid %8; }
        QPushButton, QToolButton {
            background: %2; color: %5; border: 1px solid %4; border-radius: 6px; min-height: 25px; padding: 2px 10px;
        }
        QPushButton:hover, QToolButton:hover { background: %7; border-color: %8; }
        QPushButton:focus, QToolButton:focus { border-color: %8; }
        QPushButton#editShortcuts { border-style: dashed; color: %5; min-height: 30px; }
        QPushButton:disabled, QToolButton:disabled { color: %6; border-color: %4; background: %1; }
        QPushButton[kind="primary"] { font-weight: 650; min-height: 30px; }
        QPushButton[kind="primary"]:enabled { background: #0b66dd; color: white; border-color: #0b66dd; }
        QPushButton[kind="primary"]:enabled:hover { background: #1740b0; }
        QPushButton[kind="primary"]:focus { border-color: %5; }
        QPushButton[kind="danger"]:enabled { color: %9; }
        QListWidget#navigation { background: %3; border: none; border-radius: 8px; outline: none; }
        QListWidget#navigation::item { min-height: 30px; padding: 2px 8px; margin: 2px 4px; border-radius: 6px; }
        QListWidget#navigation::item:selected { background: %7; color: %5; }
        QListWidget#navigation::item:hover:!selected { background: %2; }
        QTreeWidget { background: %2; border: 1px solid %4; border-radius: 7px; }
        QMenu { background: %2; color: %5; border: 1px solid %4; padding: 4px; }
        QMenu::item { padding: 5px 22px; border-radius: 4px; }
        QMenu::item:selected { background: %7; }
        QMenu::item:disabled { color: %6; }
        QMenu::separator { height: 1px; background: %4; margin: 4px 8px; }
        QTabWidget::pane { background: %2; border: 1px solid %4; border-radius: 7px; }
        QTabBar::tab { color: %6; background: %3; border-radius: 5px; margin: 2px; padding: 5px 8px; }
        QTabBar::tab:selected { color: %5; background: %7; }
        QTabBar::tab:hover:!selected { color: %5; background: %2; }
        QSlider::groove:horizontal { height: 4px; background: %4; border-radius: 2px; }
        QSlider::sub-page:horizontal { background: %8; border-radius: 2px; }
        QSlider::handle:horizontal { width: 14px; margin: -5px 0; border-radius: 7px; background: %8; }
        QWidget#filePanel QTreeWidget { border: 0; alternate-background-color: %3; }
        QWidget#filePanel QTreeWidget::item { min-height: 28px; }
        QTreeWidget::item:selected { color: %5; background: %7; }
        QTreeWidget::item { min-height: 23px; }
        QTreeWidget#deviceDirectory::item { min-height: 38px; padding: 2px 6px; }
        QTreeWidget#deviceDirectory::item:selected { color: %5; background: %7; }
        QHeaderView::section { background: %3; color: %5; padding: 5px; border: 0; border-bottom: 1px solid %4; }
        QGroupBox { background: %2; border: 1px solid %4; border-radius: 10px; margin-top: 12px; padding: 19px 8px 6px 8px; }
        QGroupBox::title { subcontrol-origin: padding; subcontrol-position: top left; left: 14px; top: 5px; color: %5; font-weight: 600; }
    )")
                        .arg(background.name(),
                             surface.name(),
                             sidebar.name(),
                             border.name(),
                             ink.name(),
                             muted.name(),
                             selected.name(),
                             accent.name(),
                             dark ? "#ff9c9c" : "#a52836"));
}
