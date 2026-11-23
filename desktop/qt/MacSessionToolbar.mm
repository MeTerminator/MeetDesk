#import <AppKit/AppKit.h>

#include "MacSessionToolbar.h"

#include <QAction>
#include <QMenu>
#include <QPointer>
#include <QSlider>
#include <QTimer>
#include <QWidgetAction>

@interface MeetDeskToolbarDelegate : NSObject <NSToolbarDelegate>
@property(nonatomic, copy) NSArray<NSToolbarItemIdentifier>* identifiers;
@property(nonatomic, strong) NSMutableDictionary<NSToolbarItemIdentifier, NSToolbarItem*>* items;
@end

@implementation MeetDeskToolbarDelegate
- (NSArray<NSToolbarItemIdentifier>*)toolbarAllowedItemIdentifiers:(NSToolbar*)toolbar
{
  return self.identifiers;
}
- (NSArray<NSToolbarItemIdentifier>*)toolbarDefaultItemIdentifiers:(NSToolbar*)toolbar
{
  return self.identifiers;
}
- (NSToolbarItem*)toolbar:(NSToolbar*)toolbar itemForItemIdentifier:(NSToolbarItemIdentifier)identifier
    willBeInsertedIntoToolbar:(BOOL)inserted
{
  return self.items[identifier];
}
@end

@interface MeetDeskMenuItem : NSMenuItem
@property(nonatomic, copy) void (^invoke)(void);
- (void)performAction:(id)sender;
@end

@implementation MeetDeskMenuItem
- (void)performAction:(id)sender
{
  if (self.invoke)
    self.invoke();
}
@end

@interface MeetDeskToolbarButton : NSButton
@property(nonatomic, copy) void (^invoke)(MeetDeskToolbarButton*);
- (void)performAction:(id)sender;
@end

@implementation MeetDeskToolbarButton
- (void)performAction:(id)sender
{
  if (self.invoke)
    self.invoke(self);
}
@end

@interface MeetDeskMenuSlider : NSView
@property(nonatomic, copy) void (^commit)(int);
@property(nonatomic, strong) NSTextField* valueLabel;
@property(nonatomic, copy) NSString* unit;
- (void)slide:(NSSlider*)sender;
@end

@implementation MeetDeskMenuSlider
- (void)slide:(NSSlider*)sender
{
  self.valueLabel.stringValue = [NSString stringWithFormat:@"%d%@", sender.intValue, self.unit];
  if (self.commit)
    self.commit(sender.intValue);
}
@end

namespace {

NSImage*
symbol(NSString* name)
{
  if (name.length)
    return [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
  return nil;
}

void
trigger(QPointer<QAction> action)
{
  if (action) {
    QTimer::singleShot(0, action, [action] {
      if (action->isEnabled())
        action->trigger();
    });
  }
}

NSView*
menuSlider(QAction& action, QSlider& source)
{
  auto* view = [[MeetDeskMenuSlider alloc] initWithFrame:NSMakeRect(0, 0, 264, 32)];
  view.unit = source.property("unit").toString().toNSString();
  auto* caption = [NSTextField labelWithString:action.text().toNSString()];
  caption.frame = NSMakeRect(12, 7, 54, 18);
  [view addSubview:caption];

  auto* slider = [NSSlider sliderWithValue:source.value() minValue:source.minimum()
                                   maxValue:source.maximum() target:view action:@selector(slide:)];
  slider.frame = NSMakeRect(65, 5, 123, 22);
  slider.continuous = NO;
  slider.enabled = action.isEnabled();
  [slider setAccessibilityLabel:caption.stringValue];
  [view addSubview:slider];

  view.valueLabel = [NSTextField labelWithString:
    [NSString stringWithFormat:@"%d%@", slider.intValue, view.unit]];
  view.valueLabel.frame = NSMakeRect(194, 7, 62, 18);
  view.valueLabel.alignment = NSTextAlignmentRight;
  view.valueLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
  view.valueLabel.textColor = NSColor.secondaryLabelColor;
  [view addSubview:view.valueLabel];

  const QPointer<QSlider> guarded(&source);
  view.commit = ^(int value) {
    if (guarded)
      QTimer::singleShot(0, guarded, [guarded, value] { guarded->setValue(value); });
  };
  return view;
}

NSMenu*
nativeMenu(const QMenu& source)
{
  auto* menu = [[NSMenu alloc] initWithTitle:source.title().toNSString()];
  menu.autoenablesItems = NO;
  for (auto* action : source.actions()) {
    if (!action->isVisible())
      continue;
    if (action->isSeparator()) {
      [menu addItem:NSMenuItem.separatorItem];
      continue;
    }

    auto* item = [[MeetDeskMenuItem alloc] initWithTitle:action->text().toNSString()
                                                action:@selector(performAction:) keyEquivalent:@""];
    const QPointer<QAction> guarded(action);
    item.target = item;
    item.invoke = ^{ trigger(guarded); };
    item.enabled = action->isEnabled();
    item.state = action->isChecked() ? NSControlStateValueOn : NSControlStateValueOff;
    item.image = symbol(action->property("symbol").toString().toNSString());
    if (action->property("destructive").toBool()) {
      item.attributedTitle = [[NSAttributedString alloc] initWithString:item.title
        attributes:@{NSForegroundColorAttributeName: NSColor.systemRedColor}];
    }
    if (auto* submenu = action->menu()) {
      item.submenu = nativeMenu(*submenu);
    } else if (auto* widget = qobject_cast<QWidgetAction*>(action)) {
      if (auto* slider = qobject_cast<QSlider*>(widget->defaultWidget()))
        item.view = menuSlider(*action, *slider);
    }
    [menu addItem:item];
  }
  return menu;
}

MeetDeskToolbarButton*
button(NSString* title, NSString* icon, CGFloat width, bool bordered)
{
  auto* button = [[MeetDeskToolbarButton alloc] initWithFrame:NSMakeRect(0, 0, width, 28)];
  button.title = title;
  button.image = symbol(icon);
  button.imagePosition = title.length ? NSImageLeft : NSImageOnly;
  button.bezelStyle = NSBezelStyleRounded;
  button.bordered = bordered;
  button.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
  button.lineBreakMode = NSLineBreakByTruncatingTail;
  button.target = button;
  button.action = @selector(performAction:);
  return button;
}

void
attachMenu(MeetDeskToolbarButton* button, QMenu& menu, bool alignTrailing)
{
  const QPointer<QMenu> guarded(&menu);
  button.invoke = ^(MeetDeskToolbarButton* sender) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!guarded || !sender.window)
        return;
      auto* menu = nativeMenu(*guarded);
      const auto bounds = sender.bounds;
      const CGFloat x = alignTrailing ? NSMaxX(bounds) - menu.size.width : NSMinX(bounds);
      const CGFloat y = sender.isFlipped ? NSMaxY(bounds) : NSMinY(bounds);
      [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(x, y) inView:sender];
    });
  };
}

void
attachAction(MeetDeskToolbarButton* button, QAction* action)
{
  const QPointer<QAction> guarded(action);
  button.invoke = ^(MeetDeskToolbarButton*) { trigger(guarded); };
}

} // namespace

struct MacSessionToolbar::Impl
{
  __weak NSWindow* window;
  NSToolbar* toolbar;
  MeetDeskToolbarDelegate* delegate;
  MeetDeskToolbarButton* display;
  NSImageView* security;
  NSImageView* connection;
  NSTextField* elapsed;
  QMetaObject::Connection addDisplayConnection;
  QMetaObject::Connection voiceConnection;

  void add(NSString* identifier, NSString* label, NSView* view,
           NSToolbarItemVisibilityPriority priority = NSToolbarItemVisibilityPriorityStandard)
  {
    auto* item = [[NSToolbarItem alloc] initWithItemIdentifier:identifier];
    item.label = label;
    item.view = view;
    item.visibilityPriority = priority;
    item.autovalidates = NO;
    delegate.items[identifier] = item;
    delegate.identifiers = [delegate.identifiers arrayByAddingObject:identifier];
  }
};

MacSessionToolbar::MacSessionToolbar(QWidget& widget, const QString& device, QMenu& displays,
                                     QMenu& controls, QAction* addDisplay, QAction* voice)
  : impl(std::make_unique<Impl>())
{
  auto* view = (__bridge NSView*)(reinterpret_cast<void*>(widget.winId()));
  impl->window = view.window;
  impl->delegate = [MeetDeskToolbarDelegate new];
  impl->delegate.identifiers = @[];
  impl->delegate.items = [NSMutableDictionary dictionary];

  auto* name = [NSTextField labelWithString:device.toNSString()];
  name.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
  name.lineBreakMode = NSLineBreakByTruncatingTail;
  name.toolTip = name.stringValue;
  [name sizeToFit];
  [name setFrameSize:NSMakeSize(qBound<CGFloat>(48, NSWidth(name.frame), 154), NSHeight(name.frame))];
  impl->add(@"device", @"设备", name);

  impl->security = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 20, 20)];
  [impl->security setAccessibilityElement:YES];
  [impl->security setAccessibilityRole:NSAccessibilityImageRole];
  impl->add(@"security", @"连接安全", impl->security, NSToolbarItemVisibilityPriorityLow);

  impl->display = button(@"显示屏", @"display", 158, true);
  impl->display.enabled = displays.isEnabled();
  attachMenu(impl->display, displays, false);
  impl->add(@"display", @"显示屏", impl->display, NSToolbarItemVisibilityPriorityHigh);
  if (addDisplay) {
    auto* add = button(@"", @"plus", 28, false);
    add.toolTip = addDisplay->text().toNSString();
    [add setAccessibilityLabel:add.toolTip];
    attachAction(add, addDisplay);
    add.enabled = addDisplay->isEnabled();
    impl->addDisplayConnection = QObject::connect(addDisplay, &QAction::changed, &widget, [add, addDisplay] {
      add.enabled = addDisplay->isEnabled();
    });
    impl->add(@"addDisplay", add.toolTip, add);
  }

  impl->connection = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 21, 20)];
  impl->connection.image = symbol(@"cellularbars");
  [impl->connection setAccessibilityElement:YES];
  [impl->connection setAccessibilityRole:NSAccessibilityImageRole];
  impl->add(@"connection", @"连接状态", impl->connection, NSToolbarItemVisibilityPriorityLow);
  setConnection(QStringLiteral("连接中"), false);

  impl->elapsed = [NSTextField labelWithString:@"00:00:00"];
  impl->elapsed.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
  impl->elapsed.textColor = NSColor.secondaryLabelColor;
  [impl->elapsed setAccessibilityLabel:@"连接时长"];
  [impl->elapsed setFrameSize:NSMakeSize(75, 20)];
  impl->add(@"elapsed", @"连接时长", impl->elapsed, NSToolbarItemVisibilityPriorityLow);
  impl->delegate.identifiers = [impl->delegate.identifiers arrayByAddingObject:NSToolbarFlexibleSpaceItemIdentifier];

  if (voice) {
    auto* mic = button(@"", @"mic.slash", 30, false);
    mic.toolTip = voice->text().toNSString();
    [mic setAccessibilityLabel:mic.toolTip];
    attachAction(mic, voice);
    impl->voiceConnection = QObject::connect(voice, &QAction::changed, &widget, [mic, voice] {
      mic.image = symbol(voice->isChecked() ? @"mic.fill" : @"mic.slash");
      mic.state = voice->isChecked() ? NSControlStateValueOn : NSControlStateValueOff;
    });
    impl->add(@"microphone", mic.toolTip, mic);
  }

  auto* control = button(@"控制中心", @"switch.2", 99, true);
  attachMenu(control, controls, true);
  impl->add(@"controls", @"控制中心", control, NSToolbarItemVisibilityPriorityUser);

  impl->toolbar = [[NSToolbar alloc] initWithIdentifier:@"MeetDeskSession"];
  impl->toolbar.delegate = impl->delegate;
  impl->toolbar.displayMode = NSToolbarDisplayModeIconOnly;
  impl->window.titleVisibility = NSWindowTitleHidden;
  impl->window.toolbarStyle = NSWindowToolbarStyleUnifiedCompact;
  impl->window.toolbar = impl->toolbar;
}

MacSessionToolbar::~MacSessionToolbar()
{
  QObject::disconnect(impl->addDisplayConnection);
  QObject::disconnect(impl->voiceConnection);
  impl->window.toolbar = nil;
}

void
MacSessionToolbar::setDisplay(const QString& name, bool available)
{
  impl->display.title = name.toNSString();
  impl->display.enabled = available;
  impl->display.toolTip = impl->display.title;
  impl->delegate.items[@"display"].label = impl->display.title;
  [impl->display setAccessibilityLabel:impl->display.title];
}

void
MacSessionToolbar::setConnection(const QString& path, bool secured)
{
  const bool connected = path != QStringLiteral("连接中");
  impl->security.image = symbol(secured ? @"lock.shield" : @"shield");
  impl->security.contentTintColor = NSColor.secondaryLabelColor;
  impl->security.toolTip = !connected ? @"等待连接" : secured ? @"连接已加密" : @"连接未加密";
  [impl->security setAccessibilityLabel:impl->security.toolTip];
  impl->connection.contentTintColor = connected ? NSColor.systemGreenColor : NSColor.secondaryLabelColor;
  impl->connection.toolTip = path.toNSString();
  [impl->connection setAccessibilityLabel:impl->connection.toolTip];
}

void
MacSessionToolbar::setElapsed(const QString& elapsed)
{
  auto* value = elapsed.toNSString();
  if (![impl->elapsed.stringValue isEqualToString:value])
    impl->elapsed.stringValue = value;
}
