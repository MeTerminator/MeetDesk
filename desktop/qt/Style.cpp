#include "SessionWindow.h"

#include <QApplication>
#include <QColor>
#include <QPalette>
#include <QStyleHints>

void
applyMeetDeskStyle()
{
  const auto native = qApp->palette();
  const auto scheme = qApp->styleHints()->colorScheme();
  const bool dark = scheme == Qt::ColorScheme::Dark ||
                    (scheme == Qt::ColorScheme::Unknown && native.color(QPalette::Window).lightness() < 128);
  const QColor background(dark ? "#111a25" : "#f5f5f6");
  const QColor surface(dark ? "#1a2735" : "#ffffff");
  const QColor sidebar(dark ? "#16212e" : "#f7f7f8");
  const QColor border(dark ? "#314357" : "#dfdfe1");
  const QColor ink(dark ? "#e7f1f9" : "#202124");
  const QColor muted(dark ? "#a9bfd1" : "#65666a");
  const QColor accent(dark ? "#8fb9ff" : "#0b66dd");
  const QColor selected(dark ? "#253e61" : "#e4e7ec");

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
        QWidget#sessionBar { background: %10; border: 0; border-radius: 0; }
        QWidget#sessionBar QToolButton, QWidget#sessionBar QPushButton, QPushButton#folderTool {
            background: transparent; border: 1px solid transparent; min-height: 0; padding: 2px;
        }
        QWidget#sessionBar QToolButton:hover, QWidget#sessionBar QPushButton:hover,
        QPushButton#folderTool:hover:enabled { background: %7; }
        QWidget#sessionBar QToolButton:focus, QWidget#sessionBar QPushButton:focus,
        QPushButton#folderTool:focus { border-color: %8; }
        QWidget#sessionBar QToolButton::menu-indicator { image: none; }
        QWidget#sessionBar QLabel#sessionDeviceName { color: %5; font-size: 13px; font-weight: 500; }
        QWidget#sessionBar QLabel#sessionElapsed { color: %6; font-size: 12px; }
        QWidget#sessionBar QTabBar::tab { background: transparent; color: %6; font-size: 12px; margin: 0 1px;
            padding: 3px 8px; min-width: 58px; min-height: 28px; border-radius: 0;
            border-top-left-radius: 8px; border-top-right-radius: 8px; }
        QWidget#sessionBar QTabBar::tab:selected { background: %2; color: %5; }
        QWidget#sessionBar QToolButton#controlCenter { border-radius: 6px;
            min-height: 20px; padding: 2px 4px; font-size: 13px; }
        QWidget#sessionBar QToolButton#controlCenter:hover, QWidget#sessionBar QToolButton#controlCenter:focus { border-color: %8; }
        QWidget#sessionBar QToolButton#captionClose:hover { background: #ba353d; }
        QLabel#sessionToast { color: %5; background: %2; border: 1px solid %4; border-radius: 8px; padding: 7px 16px; }
        QLabel[type="error"] { color: %9; }
        QWidget#workspaceBody, QWidget#devicePage { background: %2; }
        QToolButton#wirelessDisplay, QDialog#displayPopup QToolButton, QPushButton#displayLayout {
            background: transparent; border: 1px solid transparent; padding: 0; min-height: 0;
        }
        QToolButton#wirelessDisplay:hover, QToolButton#wirelessDisplay:pressed,
        QDialog#displayPopup QToolButton:hover:enabled, QPushButton#displayLayout:hover { background: %7; }
        QToolButton#wirelessDisplay:focus, QDialog#displayPopup QToolButton:focus,
        QPushButton#displayLayout:focus { border-color: %8; }
        QDialog#displayPopup QScrollArea, QWidget#displayDevices { background: %2; }
        QDialog#displayPopup QLabel#displayTitle { color: %5; font-weight: 650; font-size: 16px; }
        QDialog#displayPopup QLabel#displaySection, QDialog#displayPopup QToolButton {
            color: %6; font-weight: 550; font-size: 13px;
        }
        QDialog#displayPopup QToolButton#displayOther { padding: 0 10px; }
        QDialog#displayPopup QPushButton#displayAction {
            background: %11; color: %8; border: 1px solid transparent;
            font-size: 13px; min-width: 34px; min-height: 24px; padding: 0 8px; border-radius: 6px;
        }
        QDialog#displayPopup QPushButton#displayAction:hover:enabled,
        QDialog#displayPopup QPushButton#displayAction:focus { border-color: %8; }
        QDialog#displayPopup QPushButton#displayAction:disabled { color: %6; background: %3; }
        QPushButton#displayLayout { padding: 7px 15px 3px; text-align: left; font-size: 14px; min-height: 20px; }
        QDialog#displayPopup QPushButton#displaySettings {
            background: transparent; color: %8; border: 1px solid transparent;
            font-size: 13px; padding: 0 3px; min-height: 22px; border-radius: 5px;
        }
        QDialog#displayPopup QPushButton#displaySettings:hover { background: %11; }
        QDialog#displayPopup QPushButton#displaySettings:focus { border-color: %8; }
        QDialog#displayPopup QToolButton#displayDirection {
            background: %3; border: 1px solid transparent; border-radius: 7px; min-height: 48px;
        }
        QDialog#displayPopup QToolButton#displayDirection:hover:enabled { background: %7; }
        QDialog#displayPopup QToolButton#displayDirection:checked {
            color: %8; background: %11; border-color: %8;
        }
        QDialog#displayPopup QToolButton#displayDirection:focus { border-color: %5; }
        QWidget#deviceActions { background: %2; border: 1px solid %4; border-radius: 5px; }
        QFrame#toolDivider { background: %4; border: 0; }
        QToolButton#moreTools { background: transparent; border: 1px solid transparent; padding: 0; }
        QToolButton#moreTools:hover { background: %7; }
        QToolButton#moreTools:focus { border-color: %8; }
        QWidget#shortcutShade { background: rgba(0,0,0,42); }
        QFrame#shortcutDialog { background: %2; border: 1px solid %4; border-radius: 14px; }
        QLabel#shortcutTitle { font-size: 16px; font-weight: 650; }
        QFrame#shortcutCapture { background: %3; border: 1px solid %4; border-radius: 5px; }
        QFrame#shortcutCapture QLineEdit { border: none; background: transparent; color: transparent; selection-color: transparent; selection-background-color: transparent; }
        QLabel#shortcutKeycap { min-width: 32px; min-height: 44px; padding: 0 8px; font-size: 22px; color: %8; background: %11; border-radius: 5px; }
        QFrame#shortcutDivider { background: %4; }
        QFrame#shortcutDialog QPushButton { min-width: 70px; min-height: 24px; padding: 0; border-radius: 6px; background: %3; }
        QFrame#shortcutDialog QPushButton:hover:enabled { background: %7; }
        QDialog#toolPicker { background: %2; }
        QListWidget#toolList { border: none; background: transparent; }
        QListWidget#toolList::item { min-height: 44px; padding: 0 14px; border: 1px solid %4;
            border-radius: 7px; background: %3; color: %5; }
        QListWidget#toolList::item:selected, QListWidget#toolList::item:hover { background: %7; }
        QListWidget#toolList::item:disabled { color: %6; }
        QWidget#mappingPanel { background: %2; border: 1px solid %4; border-radius: 5px; }
        QWidget#mappingPanel QTreeWidget { border: 0; }
        QWidget#mappingPanel QHeaderView::section { background: %2; color: %6; padding: 4px; }
        QWidget#workspaceRail { background: %3; border-right: 1px solid %4; }
        QToolButton#quickEmpty { min-height: 146px; background: %3; border: 1px dashed %4; border-radius: 12px; padding: 0; }
        QToolButton#quickEmpty:hover:enabled, QToolButton#quickEmpty:focus { border-color: %8; background: %11; }
        QToolButton#quickTile, QPushButton#quickManage { background: transparent; border: 1px solid transparent; padding: 0; }
        QToolButton#quickTile:hover:enabled, QToolButton#quickTile:focus { background: %11; border-radius: 10px; }
        QPushButton#quickManage { color: %8; padding: 0 6px; }
        QPushButton#quickManage:focus, QPushButton#quickManage:hover { background: %11; }
        QFrame#shortcutDialog QPushButton[kind="primary"]:enabled { background: #0b66dd; border-color: #0b66dd; color: white; }
        QListWidget#quickAppList { background: transparent; border: none; outline: none; }
        QListWidget#quickAppList::item { border: none; background: transparent; }
        QWidget#quickAppRow { background: %3; border: 1px solid %4; border-radius: 8px; }
        QFrame#shortcutDialog QPushButton#quickRemove { min-width: 24px; max-width: 24px; color: %9; padding: 0; min-height: 0; border: 1px solid %4; border-radius: 13px; }
        QFrame#shortcutDialog QPushButton#quickRemove:hover, QFrame#shortcutDialog QPushButton#quickRemove:focus { border-color: %9; }
        QToolButton#appMenu::menu-indicator { image: none; }
        QPushButton#shortcutChoice { text-align: left; background: %3; border: 1px solid %4; border-radius: 5px; padding: 8px 14px; }
        QPushButton#shortcutChoice:hover, QPushButton#shortcutChoice:focus, QPushButton#shortcutChoice:checked { border-color: %8; }
        QLabel[type="title"] { color: %5; font-size: 17px; font-weight: 650; border: none; }
        QLabel[type="status"] { color: %6; border: none; }
        QLabel#devicePresence { color: white; background: #282a2e; padding: 2px 7px; border-radius: 9px; font-size: 12px; }
        QLabel#endpointRole { color: %5; background: %7; border-radius: 4px; padding: 2px 6px; }
        QPushButton#deviceCover { min-height: 240px; max-height: 240px; padding: 0; border: none; }
        QPushButton#sessionTool { background: %2; border-radius: 0; border: 1px solid transparent; min-height: 46px; padding: 2px 4px; font-size: 14px; }
        QPushButton#sessionTool:hover:enabled { background: %7; }
        QPushButton#sessionTool:focus { border-color: %8; }
        QPushButton#sessionTool:disabled { background: %1; color: %6; }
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
        QToolButton#bulkTransferAction {
            min-height: 22px; padding: 0 7px; font-size: 12px; border-radius: 5px;
        }
        QToolButton#bulkTransferAction:disabled { color: %6; background: %2; border-color: %4; }
        QPushButton#editShortcuts { border-style: dashed; color: %5; min-height: 30px; }
        QPushButton:disabled, QToolButton:disabled { color: %6; border-color: %4; background: %1; }
        QPushButton[kind="primary"] { font-weight: 650; min-height: 30px; }
        QPushButton[kind="primary"]:enabled { background: #0b66dd; color: white; border-color: #0b66dd; }
        QPushButton[kind="primary"]:enabled:hover { background: #1740b0; }
        QPushButton[kind="primary"]:focus { border-color: %5; }
        QPushButton[kind="danger"]:enabled { color: %9; }
        QListWidget#navigation { background: %3; border: none; border-radius: 8px; outline: none; }
        QListWidget#navigation::item { min-height: 30px; padding: 2px 30px; margin: 1px 0; font-size: 14px; border-radius: 6px; }
        QListWidget#navigation::item:selected { background: %7; color: %5; }
        QListWidget#navigation::item:hover:!selected { background: %2; }
        QTreeWidget { background: %2; border: 1px solid %4; border-radius: 7px; }
        QMenu { background: %2; color: %5; border: 1px solid %4; padding: 4px; }
        QMenu::item { padding: 5px 22px; border-radius: 4px; }
        QMenu::item:selected { background: %7; }
        QMenu::item:disabled { color: %6; }
        QMenu#sessionControls, QMenu#sessionControls QMenu { padding: 5px; }
        QMenu#sessionControls::item, QMenu#sessionControls QMenu::item {
            min-height: 18px; padding: 3px 18px 3px 10px; border-radius: 4px;
        }
        QMenu::separator { height: 1px; background: %4; margin: 4px 8px; }
        QTabWidget::pane { background: %2; border: 1px solid %4; border-radius: 7px; }
        QTabBar::tab { color: %6; background: %3; border-radius: 5px; margin: 2px; padding: 5px 8px; }
        QTabWidget#preferences::tab-bar { alignment: center; }
        QTabBar::tab:selected { color: %5; background: %7; }
        QTabBar::tab:hover:!selected { color: %5; background: %2; }
        QSlider::groove:horizontal { height: 4px; background: %4; border-radius: 2px; }
        QSlider::sub-page:horizontal { background: %8; border-radius: 2px; }
        QSlider::handle:horizontal { width: 14px; margin: -5px 0; border-radius: 7px; background: %8; }
        QWidget#filePanel QTreeWidget { border: 0; alternate-background-color: %3; }
        QWidget#filePanel QTreeWidget::item { min-height: 22px; }
        QTreeWidget::item:selected { color: %5; background: %7; }
        QTreeWidget::item { min-height: 23px; }
        QTreeWidget#deviceDirectory { border: 0; }
        QTreeWidget#deviceDirectory QToolButton { background: transparent; border: 1px solid transparent; font-size: 16px; padding: 0 4px; }
        QTreeWidget#deviceDirectory QToolButton:hover, QTreeWidget#deviceDirectory QToolButton:focus { background: %7; border-color: %4; }
        QTreeWidget#deviceDirectory::item { padding: 0 6px; background: transparent; }
        QTreeWidget#deviceDirectory::item:selected { color: %5; background: transparent; }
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
                             dark ? "#ff9c9c" : "#a52836")
                        .arg(dark ? "#283442" : "#d3d6db")
                        .arg(dark ? "#233d58" : "#deefff"));
}
