#include "SessionWindowBase.h"
#include "ControlMenuIcons.h"
#include "ElidedLabel.h"

#include <QAbstractItemView>
#include <QAction>
#include <QApplication>
#include <QBuffer>
#include <QByteArray>
#include <QChar>
#include <QComboBox>
#include <QDateTime>
#include <QDesktopServices>
#include <QDialog>
#include <QDir>
#include <QFileIconProvider>
#include <QFileInfo>
#include <QFont>
#include <QHBoxLayout>
#include <QHash>
#include <QHeaderView>
#include <QIODevice>
#include <QIcon>
#include <QImageReader>
#include <QInputDialog>
#include <QJsonArray>
#include <QJsonObject>
#include <QLabel>
#include <QLineEdit>
#include <QList>
#include <QLocale>
#include <QMap>
#include <QMessageBox>
#include <QModelIndex>
#include <QPainter>
#include <QPalette>
#include <QPixmap>
#include <QPixmapCache>
#include <QPushButton>
#include <QRect>
#include <QScrollBar>
#include <QSignalBlocker>
#include <QSize>
#include <QSizePolicy>
#include <QSplitter>
#include <QString>
#include <QStringList>
#include <QStringLiteral>
#include <QStyle>
#include <QStyleOptionProgressBar>
#include <QStyleOptionViewItem>
#include <QStyledItemDelegate>
#include <QSvgRenderer>
#include <QSysInfo>
#include <QTreeWidget>
#include <QTreeWidgetItem>
#include <QUrl>
#include <QVBoxLayout>
#include <QVariant>
#include <QWidget>

#include <algorithm>
#include <array>
#include <functional>

#ifdef Q_OS_MACOS
#include "MacSessionToolbar.h"
#endif
#ifdef Q_OS_WIN
#include <qt_windows.h>
#include <shlobj.h>
#endif

namespace meetdesk::session {
namespace {

// Original 20-unit outlines shared by the folder toolbar and transfer queue.
namespace FileGlyph {
constexpr auto back = "M12 4l-6 6 6 6";
constexpr auto up = "M4 10l6-6 6 6 M10 4v12";
constexpr auto refresh = "M16 8a6 6 0 1 0 0 5 M16 3v5h-5";
constexpr auto create = "M2 6V4h6l2 2h8v10H2V6 M10 8v6 M7 11h6";
constexpr auto file = "M5 2h7l4 4v12H5z M12 2v5h4";
constexpr auto folder = "M2 4h6l2 2h8v10H2z";
constexpr auto drive = "M4 4h12l2 8v4H2v-4z M2 12h16 M14 14h1";
constexpr auto open = "M2 14V4h6l2 2h7v2 M2 16l3-7h14l-3 7z";
constexpr auto play = "M6 4l10 6-10 6z";
constexpr auto pause = "M7 4v12 M13 4v12";
constexpr auto cancel = "M5 5l10 10 M15 5L5 15";
constexpr auto clear = "M3 5h14 M8 5V3h4v2 M5 5l1 12h8l1-12 M8 8v6 M12 8v6";

QIcon icon(const char* path)
{
#ifdef Q_OS_WIN
  static const QHash<QByteArray, const char*> roles{
    {back, "file-back"},
    {up, "file-up"},
    {refresh, "file-refresh"},
    {create, "file-create"},
    {file, "file-file"},
    {folder, "file-folder"},
    {drive, "file-drive"},
    {open, "file-open"},
    {play, "file-play"},
    {pause, "file-pause"},
    {cancel, "file-cancel"},
    {clear, "file-clear"},
  };
  return bundledControlIcon(roles.value(path, ""), false);
#else
  const auto palette = qApp->palette();
  QIcon icon;
  for (auto mode : {QIcon::Normal, QIcon::Disabled}) {
    const auto color = palette.color(mode == QIcon::Disabled ? QPalette::Disabled : QPalette::Active,
                                     QPalette::ButtonText).name();
    const auto key = QStringLiteral("meetdesk-file/%1/%2").arg(color, QString::fromLatin1(path));
    QPixmap pixmap;
    if (!QPixmapCache::find(key, &pixmap)) {
      const auto svg = QStringLiteral("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 20'>"
          "<path d='%1' fill='none' stroke='%2' stroke-width='1.7' stroke-linecap='round' "
          "stroke-linejoin='round'/></svg>").arg(QString::fromLatin1(path), color);
      QSvgRenderer renderer(svg.toUtf8());
      pixmap = QPixmap(64, 64);
      pixmap.fill(Qt::transparent);
      QPainter painter(&pixmap);
      renderer.render(&painter);
      painter.end();
      pixmap.setDevicePixelRatio(4);
      QPixmapCache::insert(key, pixmap);
    }
    icon.addPixmap(pixmap, mode);
  }
  return icon;
#endif
}
}

QLabel* listHint(QTreeWidget* tree, const QString& message)
{
  auto* layout = new QVBoxLayout(tree->viewport());
  auto* hint = new QLabel(message);
  hint->setForegroundRole(QPalette::PlaceholderText);
  hint->setWordWrap(true);
  hint->setAlignment(Qt::AlignCenter);
  hint->setAttribute(Qt::WA_TransparentForMouseEvents);
  layout->addWidget(hint);
  return hint;
}

class FolderPane : public QWidget
{
public:
  using List = std::function<void(const QString&)>;
  using Create = std::function<void(const QString&)>;

  FolderPane(const QString& caption, bool remote, List list, Create create)
    : request(std::move(list)), remoteSide(remote)
  {
    auto* outer = new QVBoxLayout(this);
    outer->setContentsMargins(0, 0, 0, 0);
    outer->setSpacing(7);
    auto* bar = new QHBoxLayout;
    bar->setSpacing(5);
    back = new QPushButton("后退");
    up = new QPushButton("上级");
    auto* refresh = new QPushButton("刷新");
    auto* newFolder = new QPushButton("新建文件夹");
    const std::array glyphs{FileGlyph::back, FileGlyph::up, FileGlyph::refresh, FileGlyph::create};
    int symbol = 0;
    for (auto* button : { back, up, refresh, newFolder }) {
      button->setToolTip(button->text());
      button->setAccessibleName(button->text());
      button->setText({});
      button->setIcon(FileGlyph::icon(glyphs[symbol]));
      button->setObjectName("folderTool");
#ifdef Q_OS_WIN
      button->setIconSize(QSize(26, 26));
#else
      button->setIconSize(QSize(16, 16));
#endif
      button->setFixedSize(28, 28);
      ++symbol;
      bar->addWidget(button);
    }
    outer->addLayout(bar);

    locations = new QComboBox;
    locations->setEditable(true);
    locations->setInsertPolicy(QComboBox::NoInsert);
    locations->setAccessibleName(caption + "路径");
    locations->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
#ifdef Q_OS_MACOS
    locations->setAttribute(Qt::WA_MacSmallSize);
#endif
    locations->setMinimumWidth(100);
    bar->addWidget(locations, 1);
    tree = new QTreeWidget;
    tree->setHeaderLabels({ "名称", "修改日期", "类型", "大小" });
    tree->setRootIsDecorated(false);
    tree->setAlternatingRowColors(true);
    tree->setUniformRowHeights(true);
    tree->setSelectionMode(QAbstractItemView::ExtendedSelection);
    tree->setAccessibleName(caption + "文件");
    tree->setTextElideMode(Qt::ElideMiddle);
    tree->header()->setStretchLastSection(false);
    tree->header()->setMinimumSectionSize(28);
    tree->header()->setSectionResizeMode(QHeaderView::Interactive);
    tree->header()->setSectionResizeMode(0, QHeaderView::Stretch);
    tree->header()->resizeSection(1, tree->fontMetrics().horizontalAdvance("0000-00-00 00:00") + 12);
    tree->header()->resizeSection(2, 54);
    tree->header()->resizeSection(3, 72);
    hint = listHint(tree, "等待读取目录");
    outer->addWidget(tree, 1);
    setEnabled(false);

    connect(back, &QPushButton::clicked, this, [this] {
      if (!history.isEmpty()) {
        returning = true;
        request(history.constLast());
      }
    });
    connect(up, &QPushButton::clicked, this, [this] { request(parentPath()); });
    connect(refresh, &QPushButton::clicked, this, [this] { request(path); });
    connect(locations, &QComboBox::activated, this, [this](int index) {
      request(locations->itemData(index).toString());
    });
    connect(
      locations->lineEdit(), &QLineEdit::returnPressed, this, [this] { request(locations->currentText()); });
    connect(newFolder, &QPushButton::clicked, this, [this, create] {
      if (path.isEmpty() || computerRoot())
        return;
      auto* dialog = new QInputDialog(this);
      dialog->setAttribute(Qt::WA_DeleteOnClose);
      dialog->setWindowTitle("新建文件夹");
      dialog->setLabelText("名称");
      dialog->setWindowModality(Qt::WindowModal);
      const auto parent = path;
      connect(dialog, &QDialog::accepted, this, [this, create, dialog, parent] {
        const auto name = dialog->textValue().trimmed();
        if (name.isEmpty() || name == "." || name == ".." || name.contains('/') ||
            (windows && name.contains('\\'))) {
          auto* message = new QMessageBox(
            QMessageBox::Warning, "新建文件夹", "请输入单个文件夹名称。", QMessageBox::Close, this);
          message->setAttribute(Qt::WA_DeleteOnClose);
          message->open();
          return;
        }
        create(join(parent, name));
      });
      dialog->open();
    });
    connect(tree, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem* item) {
      if (item->data(0, Qt::UserRole + 1).toBool())
        request(entryPath(item));
    });
  }

  QLabel* hint;
  QTreeWidget* tree;
  QString path;
  bool windows = false;

  QString join(const QString& parent, const QString& entry) const
  {
    const QChar separator = windows ? QChar('\\') : QChar('/');
    return parent.endsWith(separator) ? parent + entry : parent + separator + entry;
  }

  bool computerRoot() const { return windows && path == "/"; }

  QString entryPath(QTreeWidgetItem* item) const
  {
    const auto entry = item->data(0, Qt::UserRole).toString();
    return item->data(0, Qt::UserRole + 2).toBool() ? entry + "\\" : join(path, entry);
  }

  void fail()
  {
    returning = false;
    locations->setEditText(path);
    if (path.isEmpty()) hint->setText("无法读取目录");
  }

  void showFolder(const QString& folder, const QJsonArray& entries)
  {
    if (folder != path) {
      if (returning && !history.isEmpty())
        history.removeLast();
      else if (!path.isEmpty())
        history.append(path);
    }
    returning = false;
    path = folder;
    hint->setText("此目录为空");
    hint->setVisible(entries.isEmpty());
    locations->setEditText(folder);
    locations->setToolTip(folder);
    back->setEnabled(!history.isEmpty());
    up->setEnabled(!folder.isEmpty() && folder != "/");
    const QSignalBlocker loading(tree);
    tree->clear();
    QFileIconProvider icons;
    QList<QIcon> received;
    const auto genericFile = FileGlyph::icon(FileGlyph::file);
    const auto genericFolder = FileGlyph::icon(FileGlyph::folder);
    const auto genericDrive = FileGlyph::icon(FileGlyph::drive);
    for (const auto item : entries) {
      const auto entry = item.toObject();
      const auto name = text(entry, "name");
      const bool directory = flag(entry, "directory");
      const bool drive = flag(entry, "drive");
      const auto modified = entry["modified"].toInteger();
      const auto date = modified > 0
                          ? QDateTime::fromSecsSinceEpoch(modified).toLocalTime().toString("yyyy-MM-dd HH:mm")
                          : QString();
      const auto size = directory ? QString() : QLocale().formattedDataSize(entry["size"].toInteger());
      const auto suffix = QFileInfo(name).suffix();
      auto* row = new QTreeWidgetItem(tree, { name, date, directory ? "文件夹" : suffix, size });
      QIcon icon;
#ifdef Q_OS_WIN
      static const QHash<QString, const char*> types{
        {"pdf","file-pdf"},{"doc","file-word"},{"docx","file-word"},{"ppt","file-ppt"},{"pptx","file-ppt"},
        {"xls","file-excel"},{"xlsx","file-excel"},{"txt","file-text"},{"png","file-picture"},{"jpg","file-picture"},
        {"jpeg","file-picture"},{"mp4","file-video"},{"mp3","file-music"}
      };
      if (!directory && !drive) icon = bundledControlIcon(types.value(suffix.toLower(), "file-file"), false);
#else
      if (remoteSide) {
        const auto encoded = text(entry, "icon");
        if (encoded.startsWith('@')) {
          bool ok;
          const int index = encoded.mid(1).toInt(&ok);
          if (ok && index >= 0 && index < received.size())
            icon = received.at(index);
        } else if (!encoded.isEmpty() && encoded.size() <= 6144) {
          QBuffer data;
          data.setData(QByteArray::fromBase64(encoded.toLatin1()));
          data.open(QIODevice::ReadOnly);
          QImageReader reader(&data, "PNG");
          const auto size = reader.size();
          if (size.isValid() && size.width() <= 32 && size.height() <= 32)
            icon = QIcon(QPixmap::fromImage(reader.read()));
        }
        received.append(icon);
      } else {
        icon = icons.icon(QFileInfo(drive ? name + "\\" : join(path, name)));
      }
#endif
      if (icon.isNull())
        icon = drive ? genericDrive : directory ? genericFolder : genericFile;
      row->setIcon(0, icon);
      row->setFlags(row->flags() & ~Qt::ItemIsUserCheckable);
      row->setData(3, Qt::UserRole, directory ? 0 : entry["size"].toInteger());
      row->setTextAlignment(3, Qt::AlignRight | Qt::AlignVCenter);
      row->setData(0, Qt::UserRole, name);
      row->setData(0, Qt::UserRole + 1, directory);
      row->setData(0, Qt::UserRole + 2, drive);
      row->setToolTip(0, name);
    }
    setEnabled(true);
  }

  void setLocations(const QJsonArray& items)
  {
    static const QMap<QString, QString> names{ { "computer", "此电脑" }, { "home", "个人文件夹" },
                                               { "desktop", "桌面" },    { "downloads", "下载" },
                                               { "documents", "文档" },  { "pictures", "图片" },
                                               { "music", "音乐" },      { "videos", "视频" } };
    const QSignalBlocker block(locations);
    locations->clear();
    for (const auto item : items) {
      const auto value = item.toObject();
      const auto location = text(value, "path");
      const auto kind = text(value, "kind");
      auto name = text(value, "name");
      if (name.isEmpty())
        name = names.value(kind, location);
#ifdef Q_OS_WIN
      static const QHash<QString, const char*> artwork{
        {"computer","location-computer"}, {"desktop","location-desktop"}, {"downloads","location-downloads"},
        {"documents","location-documents"}, {"home","file-folder"}, {"drive","file-drive"},
        {"pictures","file-picture"}, {"videos","file-video"}, {"music","file-music"}
      };
      const auto art = artwork.value(kind, nullptr);
      locations->addItem(art ? bundledControlIcon(art, false) : QIcon(), name, location);
#else
      QPixmap pixmap;
      pixmap.loadFromData(QByteArray::fromBase64(text(value, "icon").toLatin1()), "PNG");
      locations->addItem(QIcon(pixmap), name, location);
#endif
    }
    locations->setEditText(path);
  }

private:
  List request;
  bool remoteSide;
  QComboBox* locations;
  QPushButton* back;
  QPushButton* up;
  QStringList history;
  bool returning = false;

  QString parentPath() const
  {
    if (!windows) {
      const auto trimmed = path.endsWith('/') ? path.chopped(1) : path;
      return trimmed.left(qMax(1, trimmed.lastIndexOf('/')));
    }
    const auto trimmed = path.endsWith('\\') ? path.chopped(1) : path;
    const auto separator = trimmed.lastIndexOf('\\');
    if (separator < 0)
      return "/";
    return separator == 2 ? trimmed.left(3) : trimmed.left(separator);
  }
};

class TransferProgressDelegate : public QStyledItemDelegate
{
public:
  using QStyledItemDelegate::QStyledItemDelegate;
  static constexpr int ProgressRole = Qt::UserRole + 1;
  static constexpr int BytesRole = Qt::UserRole + 2;
  static constexpr int SpeedRole = Qt::UserRole + 3;

  void paint(QPainter* painter, const QStyleOptionViewItem& option, const QModelIndex& index) const override
  {
    const auto progress = index.data(ProgressRole);
    if (!progress.isValid()) {
      QStyledItemDelegate::paint(painter, option, index);
      return;
    }

    QStyleOptionViewItem cell(option);
    initStyleOption(&cell, index);
    auto* style = cell.widget ? cell.widget->style() : QApplication::style();
    cell.text.clear();
    style->drawControl(QStyle::CE_ItemViewItem, &cell, painter, cell.widget);

    const QRect bounds = cell.rect.adjusted(4, 0, -4, 0);
    auto summary = QString("%1%").arg(progress.toInt());
    const auto speed = index.data(SpeedRole).toLongLong();
    if (speed > 0) {
      const auto withSpeed = summary + " · " + QLocale().formattedDataSize(speed) + "/s";
      if (cell.fontMetrics.horizontalAdvance(withSpeed) + 32 <= bounds.width())
        summary = withSpeed;
    }
    const int textWidth = cell.fontMetrics.horizontalAdvance(summary);
    const int width = qMin(52, bounds.width() - textWidth - 8);
    int textOffset = 0;
    if (width >= 24) {
      QStyleOptionProgressBar bar;
      bar.rect = QRect(bounds.left(), bounds.top(), width, bounds.height());
      bar.state = (cell.state & (QStyle::State_Enabled | QStyle::State_Active)) | QStyle::State_Horizontal;
      bar.palette = cell.palette;
      bar.minimum = 0;
      bar.maximum = 100;
      bar.progress = progress.toInt();
      style->drawControl(QStyle::CE_ProgressBar, &bar, painter, cell.widget);
      textOffset = width + 8;
    }
    painter->save();
    painter->setClipRect(cell.rect, Qt::IntersectClip);
    painter->setFont(cell.font);
    painter->setPen(cell.palette.color(cell.state & QStyle::State_Selected
                                        ? QPalette::HighlightedText : QPalette::Text));
    painter->drawText(bounds.adjusted(textOffset, 0, 0, 0), Qt::AlignVCenter, summary);
    painter->restore();
  }
};

#ifdef Q_OS_MACOS
constexpr auto revealFileCaption = "在 Finder 中显示";
#elif defined(Q_OS_WIN)
constexpr auto revealFileCaption = "在资源管理器中显示";
#else
constexpr auto revealFileCaption = "打开本机文件夹";
#endif

void revealLocalFile(const QString& path)
{
#ifdef Q_OS_MACOS
  revealMeetDeskFileInFinder(path);
#else
  const QFileInfo file(path);
#ifdef Q_OS_WIN
  if (file.exists()) {
    const HRESULT initialized = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    if (SUCCEEDED(initialized)) {
      const auto nativePath = QDir::toNativeSeparators(file.absoluteFilePath()).toStdWString();
      auto* item = ILCreateFromPathW(nativePath.c_str());
      const bool revealed = item && SUCCEEDED(SHOpenFolderAndSelectItems(item, 0, nullptr, 0));
      if (item)
        ILFree(item);
      CoUninitialize();
      if (revealed)
        return;
    }
  }
#endif
  QDesktopServices::openUrl(QUrl::fromLocalFile(file.absolutePath()));
#endif
}

class TransferRowControls : public QWidget
{
public:
  TransferRowControls()
  {
    auto* layout = new QHBoxLayout(this);
    layout->setContentsMargins(2, 0, 2, 0);
    layout->setSpacing(4);
    for (auto* button : {primary, secondary}) {
#ifdef Q_OS_MACOS
      button->setAttribute(Qt::WA_MacSmallSize);
#endif
      button->setFixedWidth(27);
      button->setIconSize(QSize(13, 13));
      layout->addWidget(button);
    }
  }

  void setState(const QString& state)
  {
    const bool running = state == "正在传输";
    const bool waiting = state == "等待继续";
    setAction(primary, running ? "暂停传输" : waiting ? "继续传输" : revealFileCaption,
              running ? FileGlyph::pause : waiting ? FileGlyph::play : FileGlyph::open);
    setAction(secondary, running || waiting ? "取消传输" : "移除任务",
              running || waiting ? FileGlyph::cancel : FileGlyph::clear);
  }

  QPushButton* const primary = new QPushButton(this);
  QPushButton* const secondary = new QPushButton(this);

private:
  void setAction(QPushButton* button, const QString& name, const char* glyph)
  {
    if (button->accessibleName() == name)
      return;
    button->setIcon(FileGlyph::icon(glyph));
    button->setToolTip(name);
    button->setAccessibleName(name);
  }
};

class FileWindow : public SessionWindow
{
public:
  explicit FileWindow(const QString& device)
    : SessionWindow(device)
  {
    setWindowTitle("文件传输 · " + device);
    resize(962, 616);
    setMinimumSize(790, 540);
    auto* content = new QWidget;
    auto* layout = new QVBoxLayout(content);
    layout->setContentsMargins(16, 14, 16, 16);
    localName = new ElidedLabel(QSysInfo::machineHostName());
    remoteName = new ElidedLabel(device);
    for (auto* name : {localName, remoteName}) {
      auto font = name->font();
      font.setWeight(QFont::DemiBold);
      name->setFont(font);
      name->setToolTip(name->text());
    }
    upload = new QPushButton("发送");
    download = new QPushButton("接收");
#ifdef Q_OS_WIN
    upload->setIcon(bundledControlIcon("file-right", false));
    download->setIcon(bundledControlIcon("file-left", false));
#else
    upload->setIcon(style()->standardIcon(QStyle::SP_ArrowRight));
    download->setIcon(style()->standardIcon(QStyle::SP_ArrowLeft));
#endif
    upload->setAccessibleName("将所选文件发送到远端");
    download->setAccessibleName("将所选文件接收到本机");
    for (auto* button : {upload, download}) {
#ifdef Q_OS_MACOS
      button->setAttribute(Qt::WA_MacSmallSize);
#endif
      button->setToolTip(button->accessibleName());
    }

    auto* vertical = new QSplitter(Qt::Vertical);
    auto* panes = new QSplitter(Qt::Horizontal);
    local = buildPane("本机", false);
#ifdef Q_OS_WIN
    local->windows = true;
#endif
    remote = buildPane("远端 · " + device, true);
    auto addSide = [panes](FolderPane* pane, QLabel* name, QPushButton* send, bool remote) {
      auto* side = new QWidget;
      side->setObjectName("filePanel");
      auto* column = new QVBoxLayout(side);
      column->setContentsMargins(10, 8, 10, 8);
      auto* heading = new QHBoxLayout;
      column->setSpacing(8);
      name->setMinimumWidth(1);
      name->setAlignment(Qt::AlignVCenter | (remote ? Qt::AlignRight : Qt::AlignLeft));
      if (remote) {
        heading->addWidget(send);
        heading->addStretch();
        heading->addWidget(label("远端"));
        heading->addWidget(name);
      } else {
        heading->addWidget(name);
        heading->addWidget(label("本机"));
        heading->addStretch();
        heading->addWidget(send);
      }
      column->addLayout(heading);
      column->addWidget(pane, 1);
      panes->addWidget(side);
    };
    addSide(local, localName, upload, false);
    addSide(remote, remoteName, download, true);
    panes->setHandleWidth(10);
    panes->setSizes({ 450, 450 });
    panes->setChildrenCollapsible(false);
    vertical->addWidget(panes);

    auto* transfers = new QWidget;
    transfers->setObjectName("filePanel");
    auto* transferLayout = new QVBoxLayout(transfers);
    transferLayout->setContentsMargins(10, 8, 10, 8);
    status->setContentsMargins(0, 0, 0, 0);
    auto* transferBar = new QHBoxLayout;
    auto* queueTitle = label("传输列表");
    queueTitle->setFont(localName->font());
    transferBar->addWidget(queueTitle);
    counts = label();
    transferBar->addWidget(counts);
    transferBar->addWidget(status);
    transferBar->addStretch();
    resume = new QAction("全部继续", this);
    pause = new QAction("全部暂停", this);
    cancel = new QAction("全部取消", this);
    clear = new QAction("清除已结束任务", this);
    const std::array glyphs{FileGlyph::play, FileGlyph::pause, FileGlyph::cancel, FileGlyph::clear};
    size_t symbolIndex = 0;
    for (auto* action : {resume, pause, cancel, clear}) {
      auto* button = new QPushButton;
      button->setAccessibleName(action->text());
      button->setToolTip(action->text());
      button->setObjectName("folderTool");
      button->setFixedSize(28, 28);
      button->setIcon(FileGlyph::icon(glyphs[symbolIndex]));
      ++symbolIndex;
      connect(button, &QPushButton::clicked, action, &QAction::trigger);
      connect(action, &QAction::changed, button, [button, action] {
        button->setEnabled(action->isEnabled());
      });
      transferBar->addWidget(button);
    }
    transferLayout->addLayout(transferBar);
    queue = new QTreeWidget;
    queue->setHeaderLabels({ "名称", "状态", "大小", "发送路径", "接收路径", "操作" });
    queue->setRootIsDecorated(false);
    queue->setTextElideMode(Qt::ElideMiddle);
    queue->setSelectionMode(QAbstractItemView::ExtendedSelection);
    queue->setAccessibleName(queueTitle->text());
    queue->setAlternatingRowColors(true);
    queue->setItemDelegateForColumn(1, new TransferProgressDelegate(queue));
    auto* header = queue->header();
    header->setStretchLastSection(false);
    header->setMinimumSectionSize(36);
    header->setSectionResizeMode(QHeaderView::Interactive);
    header->setSectionResizeMode(0, QHeaderView::Stretch);
    header->resizeSection(1, 170);
    header->resizeSection(2, 96);
    header->resizeSection(3, 145);
    header->resizeSection(4, 145);
    header->setSectionResizeMode(5, QHeaderView::ResizeToContents);
    queueHint = listHint(queue, "选择本机文件后点击“发送”，或选择远端文件后点击“接收”。");
    transferLayout->addWidget(queue, 1);
    vertical->addWidget(transfers);
    vertical->setHandleWidth(8);
    vertical->setSizes({ 340, 165 });
    vertical->setChildrenCollapsible(false);
    layout->addWidget(vertical, 1);
    setCentralWidget(content);
#ifdef Q_OS_WIN
    content->setStyleSheet(R"(
      QWidget {background:white;color:#202124;font:14px "Microsoft YaHei UI";}
      QWidget#filePanel {background:white;border:1px solid #d9d9d9;border-radius:4px;}
      QTreeWidget {background:white;alternate-background-color:#f8fafb;color:#222;border:0;border-top:1px solid #d9d9d9;selection-color:#181818;selection-background-color:#dcdcdc;}
      QTreeWidget::item {height:27px;background:white;color:#222;} QTreeWidget::item:alternate {background:#f8fafb;} QTreeWidget::item:selected {background:#dcdcdc;color:#181818;}
      QHeaderView::section {background:transparent;color:rgba(0,0,0,156);height:28px;padding:4px 0 0 7px;border:0;border-left:1px solid #e9ecf1;font:14px "Microsoft YaHei UI";}
      QScrollBar:vertical {background:transparent;width:4px;margin-right:2px;border:0;}
      QScrollBar::handle:vertical {background:rgba(0,0,0,64);border-radius:1px;min-height:8px;}
      QScrollBar::handle:vertical:hover,QScrollBar::handle:vertical:pressed {background:rgba(0,0,0,115);}
      QScrollBar::add-page:vertical,QScrollBar::sub-page:vertical {background:transparent;}
      QScrollBar::add-line:vertical,QScrollBar::sub-line:vertical {height:0;}
      QSplitter {background:#f9fbfd;}
      QComboBox,QLineEdit,QPushButton {background:white;color:#222;border:1px solid #d9d9d9;border-radius:4px;padding:2px 6px;}
      QPushButton:disabled {color:#959595;}
      QPushButton#folderTool {background:transparent;border:0;border-radius:3px;padding:2px;}
      QPushButton#folderTool:hover:enabled {background:#e8ebed;}
      QLabel {color:#26282b;background:transparent;}
    )");
#else
    setStyleSheet(R"(
      QWidget#filePanel { background:palette(base); border:1px solid palette(midlight); border-radius:8px; }
      QTreeWidget { border:0; background:palette(base); }
      QHeaderView::section { background:palette(base); color:palette(window-text); padding:4px;
                             border:0; border-bottom:1px solid palette(midlight); }
      QPushButton#folderTool { background:transparent; border:1px solid transparent; border-radius:5px; padding:2px; }
      QPushButton#folderTool:hover:enabled { background:palette(alternate-base); border-color:palette(midlight); }
      QPushButton#folderTool:pressed, QPushButton#folderTool:focus { border-color:palette(highlight); }
    )");
#endif

    connect(local->tree, &QTreeWidget::itemSelectionChanged, this, [this] { updateActions(); });
    connect(remote->tree, &QTreeWidget::itemSelectionChanged, this, [this] { updateActions(); });
    setupDeletion(local, false);
    setupDeletion(remote, true);
    connect(upload, &QPushButton::clicked, this, [this] { transfer(false); });
    connect(download, &QPushButton::clicked, this, [this] { transfer(true); });
    connect(pause, &QAction::triggered, this, [this] {
      for (auto* row : jobs.values()) {
        if (row->text(1) == "正在传输")
          pauseJob(row);
      }
      updateQueue();
    });
    connect(cancel, &QAction::triggered, this, [this] {
      for (auto* row : jobs.values()) {
        if (row->text(1) == "已完成" || row->text(1) == "已取消" || row->text(1) == "失败")
          continue;
        cancelJob(row);
      }
      updateQueue();
    });
    connect(resume, &QAction::triggered, this, [this] {
      for (auto* row : jobs.values()) {
        if (row->text(1) == "等待继续")
          resumeJob(row);
      }
      updateQueue();
    });
    connect(clear, &QAction::triggered, this, [this] {
      for (auto it = jobs.begin(); it != jobs.end();) {
        auto* row = it.value();
        if (row->text(1) == "已完成" || row->text(1) == "失败" || row->text(1) == "已取消") {
          delete row;
          it = jobs.erase(it);
        } else {
          ++it;
        }
      }
      updateQueue();
    });
    updateQueue();
    updateActions();
  }

protected:
  void receive(const QJsonObject& event) override
  {
    SessionWindow::receive(event);
    const auto type = text(event, "event");
    auto* pane = flag(event, "remote") ? remote : local;
    if (type == "peer") {
      status->hide();
      if (!text(event, "hostname").isEmpty()) {
        remoteName->setText(text(event, "hostname"));
        remoteName->setToolTip(remoteName->text());
      }
      remote->windows = text(event, "platform") == "Windows";
      requestFolder(true, remote->path);
      updateActions();
    } else if (type == "message") {
      status->setVisible(text(event, "kind") == "error" || flag(event, "retry"));
    } else if (type == "folder") {
      pane->showFolder(text(event, "path"), event["entries"].toArray());
      updateActions();
    } else if (type == "fileError") {
      pane->fail();
      status->show();
      status->setText("无法打开文件夹 · " + text(event, "text"));
    } else if (type == "locations") {
      pane->setLocations(event["items"].toArray());
    } else if (type == "options") {
      localName->setText(text(event, "local"));
      localName->setToolTip(localName->text());
    } else if (type == "job") {
      updateJob(event);
      updateQueue();
    } else if (type == "jobSize") {
      if (auto* row = jobs.value(number(event, "id"))) {
        row->setData(2, Qt::UserRole, event["size"].toInteger());
        row->setData(2, Qt::UserRole + 1, number(event, "files"));
        updateProgress(row);
      }
    } else if (type == "deleteListing") {
      const int id = number(event, "id");
      auto deletion = removals.find(id);
      if (deletion != removals.end()) {
        deletion->files = number(event, "files");
        if (deletion->files == 0) {
          finishRemoval(id);
        } else {
          auto* source = deletion->remote ? remote : local;
          send({ { "action", "deleteContents" },
                 { "id", id },
                 { "remote", deletion->remote },
                 { "first", source->join(deletion->path, text(event, "first")) } });
        }
      }
    } else if (type == "restoreJob") {
      const auto job = event["job"].toObject();
      const int id = number(event, "id");
      if (jobs.contains(id))
        return;
      const bool incoming = flag(job, "is_remote");
      const auto source = text(job, incoming ? "remote" : "to");
      const auto target = text(job, incoming ? "to" : "remote");
      auto* restored = addRow(id, incoming, source, target);
      setJobState(restored, "等待继续");
      restored->setData(1, Qt::UserRole, number(job, "file_num"));
      updateQueue();
      send({ { "action", "restore" },
             { "id", id },
             { "remote", incoming },
             { "path", source },
             { "to", target },
             { "file", number(job, "file_num") } });
    } else if (type == "overwrite") {
      auto* box = new QMessageBox(QMessageBox::Question,
                                  "文件冲突",
                                  "目标已存在。覆盖此文件？\n" + text(event, "path"),
                                  QMessageBox::NoButton,
                                  this);
      box->setTextFormat(Qt::PlainText);
      box->setAttribute(Qt::WA_DeleteOnClose);
      box->setWindowModality(Qt::WindowModal);
      auto* replace = box->addButton("覆盖", QMessageBox::AcceptRole);
      box->addButton("跳过", QMessageBox::RejectRole);
      connect(box, &QMessageBox::finished, this, [=] {
        send({ { "action", "overwrite" },
               { "id", number(event, "id") },
               { "file", number(event, "file") },
               { "replace", box->clickedButton() == replace },
               { "upload", flag(event, "upload") } });
      });
      box->open();
    }
  }

private:
  QLabel* localName;
  QLabel* remoteName;
  FolderPane* local;
  FolderPane* remote;
  QPushButton* upload;
  QPushButton* download;
  QTreeWidget* queue;
  QAction *resume, *pause, *cancel, *clear;
  QLabel* counts;
  QLabel* queueHint;

  void updateQueue()
  {
    int completed = 0, ended = 0, running = 0, waiting = 0;
    for (auto* row : jobs) {
      const auto state = row->text(1);
      if (state == "正在传输") ++running;
      else if (state == "等待继续") ++waiting;
      else {
        ++ended;
        if (state == "已完成") ++completed;
      }
    }
    queueHint->setVisible(jobs.isEmpty());
    counts->setVisible(!jobs.isEmpty());
    counts->setText(QString("共 %1 项 · 已完成 %2 项").arg(jobs.size()).arg(completed));
    resume->setEnabled(waiting > 0);
    pause->setEnabled(running > 0);
    cancel->setEnabled(running + waiting > 0);
    clear->setEnabled(ended > 0);
  }
  QMap<int, QTreeWidgetItem*> jobs;
  QMap<int, bool> creates;
  struct Removal
  {
    QString path;
    bool remote;
    bool directory;
    int files = 0;
  };
  QMap<int, Removal> removals;
  int nextId = 100000;

  void setupDeletion(FolderPane* pane, bool remoteSide)
  {
    auto* remove = new QAction("删除所选…", pane->tree);
    pane->tree->addAction(remove);
    pane->tree->setContextMenuPolicy(Qt::ActionsContextMenu);
    remove->setEnabled(false);
    connect(pane->tree, &QTreeWidget::itemSelectionChanged, this, [pane, remove] {
      remove->setEnabled(!pane->computerRoot() && !pane->tree->selectedItems().isEmpty());
    });
    connect(remove, &QAction::triggered, this, [this, pane, remoteSide] {
      QList<Removal> targets;
      QStringList paths;
      for (auto* item : pane->tree->selectedItems()) {
        const auto path = pane->entryPath(item);
        targets.append({ path, remoteSide, item->data(0, Qt::UserRole + 1).toBool() });
        paths.append(path);
      }
      if (targets.isEmpty() || pane->computerRoot())
        return;
      auto* box = new QMessageBox(QMessageBox::Warning,
                                  "删除文件",
                                  "删除以下项目及所选文件夹中的内容？\n" + paths.join('\n'),
                                  QMessageBox::NoButton,
                                  this);
      box->setTextFormat(Qt::PlainText);
      box->setAttribute(Qt::WA_DeleteOnClose);
      box->setWindowModality(Qt::WindowModal);
      auto* confirm = box->addButton("删除", QMessageBox::DestructiveRole);
      box->setDefaultButton(box->addButton("取消", QMessageBox::RejectRole));
      connect(confirm, &QPushButton::clicked, this, [this, targets] {
        for (const auto& target : targets) {
          const int id = nextId++;
          removals.insert(id, target);
          send({ { "action", "delete" },
                 { "id", id },
                 { "remote", target.remote },
                 { "path", target.path },
                 { "directory", target.directory } });
        }
      });
      box->open();
    });
  }

  void finishRemoval(int id)
  {
    const auto deletion = removals.take(id);
    if (deletion.directory)
      send({ { "action", "finishDelete" },
             { "id", id },
             { "remote", deletion.remote },
             { "path", deletion.path } });
    requestFolder(deletion.remote, (deletion.remote ? remote : local)->path);
  }

  FolderPane* buildPane(const QString& name, bool remote)
  {
    return new FolderPane(
      name, remote,
      [this, remote](const QString& path) { requestFolder(remote, path); },
      [this, remote](const QString& path) {
        const int id = nextId++;
        creates.insert(id, remote);
        send({ { "action", "createDir" }, { "remote", remote }, { "id", id }, { "path", path } });
      });
  }

  void requestFolder(bool remote, const QString& path)
  {
    send({ { "action", "list" }, { "remote", remote }, { "path", path } });
  }

  void updateActions()
  {
    const bool usable = ready && !local->path.isEmpty() && !remote->path.isEmpty() &&
                        !local->computerRoot() && !remote->computerRoot();
    upload->setEnabled(usable && !local->tree->selectedItems().isEmpty());
    download->setEnabled(usable && !remote->tree->selectedItems().isEmpty());
  }

  void transfer(bool incoming)
  {
    auto* from = incoming ? remote : local;
    auto* to = incoming ? local : remote;
    for (auto* selected : from->tree->selectedItems()) {
      const auto source = from->entryPath(selected);
      const auto target = to->join(to->path, selected->data(0, Qt::UserRole).toString());
      const int id = nextId++;
      auto* row = addRow(id, incoming, source, target, selected->icon(0));
      if (!selected->data(0, Qt::UserRole + 1).toBool()) {
        row->setData(2, Qt::UserRole, selected->data(3, Qt::UserRole));
        updateProgress(row);
      }
      send({ { "action", "transfer" },
             { "id", id },
             { "remote", incoming },
             { "path", source },
             { "to", target } });
    }
  }

  QTreeWidgetItem* addRow(int id, bool incoming, const QString& source, const QString& target, const QIcon& sourceIcon = {})
  {
    auto name = source;
    if ((incoming ? remote : local)->windows)
      name.replace('\\', '/');
    auto* row = new QTreeWidgetItem(queue, { QFileInfo(name).fileName(), "正在传输", {}, source, target });
    row->setData(0, Qt::UserRole, id);
    row->setData(0, Qt::UserRole + 1, incoming);
    if (!sourceIcon.isNull())
      row->setIcon(0, sourceIcon);
#ifdef Q_OS_WIN
    else
      row->setIcon(0, FileGlyph::icon(FileGlyph::file));
#else
    else if (incoming)
      row->setIcon(0, FileGlyph::icon(FileGlyph::file));
    else
      row->setIcon(0, QFileIconProvider().icon(QFileInfo(source)));
#endif
    row->setToolTip(0, row->text(0));
    row->setTextAlignment(2, Qt::AlignRight | Qt::AlignVCenter);
    row->setToolTip(3, source);
    row->setToolTip(4, target);
    row->setText(3, (incoming ? "远端  " : "本机  ") + source);
    row->setText(4, (incoming ? "本机  " : "远端  ") + target);
    auto* actions = new TransferRowControls;
    actions->setState(row->text(1));
    connect(actions->primary, &QPushButton::clicked, this, [this, row, incoming, source, target] {
      const auto state = row->text(1);
      if (state == "正在传输")
        pauseJob(row);
      else if (state == "等待继续")
        resumeJob(row);
      else
        revealLocalFile(incoming ? target : source);
      updateQueue();
    });
    connect(actions->secondary, &QPushButton::clicked, this, [this, row] {
      const auto state = row->text(1);
      if (state == "正在传输" || state == "等待继续")
        cancelJob(row);
      else
        delete jobs.take(row->data(0, Qt::UserRole).toInt());
      updateQueue();
    });
    queue->setItemWidget(row, 5, actions);
    jobs.insert(id, row);
    updateQueue();
    return row;
  }

  void setJobState(QTreeWidgetItem* row, const QString& state)
  {
    if (row->text(1) != state) {
      row->setText(1, state);
      static_cast<TransferRowControls*>(queue->itemWidget(row, 5))->setState(state);
    }
    updateProgress(row);
  }

  void pauseJob(QTreeWidgetItem* row)
  {
    // Late completions for the cancelled operation must never finish the replacement job.
    const int oldId = row->data(0, Qt::UserRole).toInt();
    send({ { "action", "cancel" }, { "id", oldId } });
    jobs.remove(oldId);
    const int id = nextId++;
    jobs.insert(id, row);
    row->setData(0, Qt::UserRole, id);
    setJobState(row, "等待继续");
    send({ { "action", "restore" },
           { "id", id },
           { "remote", row->data(0, Qt::UserRole + 1).toBool() },
           { "path", row->toolTip(3) },
           { "to", row->toolTip(4) },
           { "file", row->data(1, Qt::UserRole).toInt() } });
  }

  void resumeJob(QTreeWidgetItem* row)
  {
    send({ { "action", "resume" },
           { "id", row->data(0, Qt::UserRole).toInt() },
           { "remote", row->data(0, Qt::UserRole + 1).toBool() } });
    setJobState(row, "正在传输");
  }

  void cancelJob(QTreeWidgetItem* row)
  {
    send({ { "action", "cancel" }, { "id", row->data(0, Qt::UserRole).toInt() } });
    setJobState(row, "已取消");
  }

  void updateProgress(QTreeWidgetItem* row)
  {
    const auto size = row->data(2, Qt::UserRole);
    const auto bytes = row->data(1, TransferProgressDelegate::BytesRole);
    const auto speed = row->data(1, TransferProgressDelegate::SpeedRole).toLongLong();
    const auto state = row->text(1);
    const bool running = state == "正在传输";
    const auto total = size.toLongLong();
    const bool showsProgress = running && total > 0 && bytes.isValid();
    auto amount = size.isValid() ? QLocale().formattedDataSize(total) : QString();
    auto detailAmount = amount;
    if (running && bytes.isValid()) {
      const auto sent = QLocale().formattedDataSize(bytes.toLongLong());
      detailAmount = total > 0 ? sent + " / " + amount : sent;
      if (!size.isValid())
        amount = sent;
    }
    row->setText(2, amount);
    row->setToolTip(2, detailAmount);
    const int percentage = showsProgress ? qRound(qBound(0.0, 100.0 * bytes.toLongLong() / total, 100.0)) : 0;
    row->setData(1, TransferProgressDelegate::ProgressRole, showsProgress ? QVariant(percentage) : QVariant());
    if (state != "失败") {
      auto detail = state;
      if (showsProgress)
        detail += QString(" · %1%").arg(percentage);
      if (running && speed > 0)
        detail += " · " + QLocale().formattedDataSize(speed) + "/s";
      row->setToolTip(1, detail);
      row->setData(1, Qt::AccessibleTextRole, detail);
    } else {
      row->setData(1, Qt::AccessibleTextRole, state + " · " + row->toolTip(1));
    }
  }

  void updateJob(const QJsonObject& event)
  {
    const int id = number(event, "id");
    const auto state = text(event, "state");
    if (auto removal = removals.find(id); removal != removals.end()) {
      if (state == "error") {
        status->show();
        status->setText("删除失败 · " + text(event, "text"));
        removals.erase(removal);
      } else if (state == "done" && number(event, "file") >= removal->files - 1) {
        finishRemoval(id);
      }
      return;
    }
    if (creates.contains(id)) {
      const bool incoming = creates.take(id);
      if (state == "done")
        requestFolder(incoming, (incoming ? remote : local)->path);
      else {
        status->show();
        status->setText(text(event, "text"));
      }
      return;
    }
    if (auto* row = jobs.value(id); row && row->text(1) != "已取消") {
      if (state == "done") {
        const int count = row->data(2, Qt::UserRole + 1).toInt();
        const int file = number(event, "file");
        if (file >= 0 && file < count - 1)
          return;
        setJobState(row, "已完成");
        const bool incoming = row->data(0, Qt::UserRole + 1).toBool();
        requestFolder(!incoming, (incoming ? local : remote)->path);
      } else if (state == "error") {
        row->setToolTip(1, text(event, "text"));
        setJobState(row, "失败");
      } else {
        row->setData(1, Qt::UserRole, qMax(0, number(event, "file")));
        row->setData(1, TransferProgressDelegate::BytesRole, event["bytes"].toInteger());
        row->setData(1, TransferProgressDelegate::SpeedRole, event["speed"].toVariant().toLongLong());
        setJobState(row, "正在传输");
      }
    }
  }
};

} // namespace

SessionWindow* createFileWindow(const QString& device)
{
  return new FileWindow(device);
}

} // namespace meetdesk::session
