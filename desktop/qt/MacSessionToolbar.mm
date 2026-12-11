#import <AppKit/AppKit.h>

#include "MacSessionToolbar.h"
#include "ControlMenuIcons.h"

#include <QAction>
#include <QFile>
#include <QFileInfo>
#include <QMenu>
#include <QPointer>
#include <QSlider>
#include <QTimer>
#include <QWidgetAction>
#include <cmath>

@interface MeetDeskReopenHandler : NSObject {
@public
  std::function<void()> reopen;
}
@end

@implementation MeetDeskReopenHandler
- (void)handleReopen:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply
{
  reopen();
}
@end

void installMeetDeskMacReopenHandler(std::function<void()> reopen)
{
  static MeetDeskReopenHandler *handler = [MeetDeskReopenHandler new];
  handler->reopen = std::move(reopen);
  [[NSAppleEventManager sharedAppleEventManager] setEventHandler:handler
      andSelector:@selector(handleReopen:reply:) forEventClass:kCoreEventClass andEventID:kAEReopenApplication];
}

void observeMeetDeskMacWake(QObject *owner, std::function<void()> wake)
{
  auto *center = NSWorkspace.sharedWorkspace.notificationCenter;
  id observer = [center addObserverForName:NSWorkspaceDidWakeNotification
      object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) { wake(); }];
  QObject::connect(owner, &QObject::destroyed, [center, observer] {
    [center removeObserver:observer];
  });
}

void observeMeetDeskMacScroll(QObject *owner,
                              std::function<bool(QPointF, MacScrollPhase)> scroll)
{
  id monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
      handler:^NSEvent *(NSEvent *event) {
    if (!event.hasPreciseScrollingDeltas ||
        (event.phase == NSEventPhaseNone && event.momentumPhase == NSEventPhaseNone))
      return event;
    // Cocoa reports content scrolling. Undo the user's scroll preference so
    // screen-space motion always follows the fingers (right/down positive).
    const double sign = event.directionInvertedFromDevice ? 1.0 : -1.0;
    const QPointF delta(sign * event.scrollingDeltaX, sign * event.scrollingDeltaY);
    MacScrollPhase phase = MacScrollPhase::Move;
    if (event.phase == NSEventPhaseMayBegin || event.phase == NSEventPhaseBegan)
      phase = MacScrollPhase::Contact;
    else if (event.phase == NSEventPhaseEnded) phase = MacScrollPhase::End;
    else if (event.phase == NSEventPhaseCancelled) phase = MacScrollPhase::Cancel;
    else if (event.momentumPhase != NSEventPhaseNone) phase = MacScrollPhase::Momentum;
    return scroll(delta, phase) ? nil : event;
  }];
  QObject::connect(owner, &QObject::destroyed, [monitor] { [NSEvent removeMonitor:monitor]; });
}

void activateMeetDeskMacApp()
{
  [NSApp activateIgnoringOtherApps:YES];
}

void setMeetDeskMacDashboardActivationPolicy()
{
  [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
}

void setMeetDeskMacSessionActivationPolicy()
{
  if (![NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory])
    qWarning("Could not set the MeetDesk session window activation policy");
}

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

@interface MeetDeskMenuItem : NSMenuItem {
@public
  QMetaObject::Connection actionChanged;
}
@property(nonatomic, copy) void (^invoke)(void);
- (void)performAction:(id)sender;
@end

@implementation MeetDeskMenuItem
- (void)dealloc
{
  QObject::disconnect(actionChanged);
}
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
- (NSEdgeInsets)alignmentRectInsets
{
  return self.isBordered ? super.alignmentRectInsets : NSEdgeInsetsZero;
}
- (void)performAction:(id)sender
{
  if (self.invoke)
    self.invoke(self);
}
@end

// Inset only the artwork so the button still tracks clicks across the whole tab.
@interface MeetDeskDisplayTabCell : NSButtonCell
@end

@implementation MeetDeskDisplayTabCell
- (void)drawWithFrame:(NSRect)frame inView:(NSView*)view
{
  [super drawWithFrame:NSInsetRect(frame, 8, 0) inView:view];
}
@end

@interface MeetDeskDisplayTab : NSStackView
@property(nonatomic) BOOL selected;
@property(nonatomic, strong) NSLayoutConstraint* tabWidth;
@end

@implementation MeetDeskDisplayTab
- (void)drawRect:(NSRect)dirtyRect
{
  [super drawRect:dirtyRect];
  if (!self.selected) return;
  [NSColor.controlBackgroundColor setFill];
  // Leave 6 pt above the tab and extend the lower corners past the canvas edge.
  const CGFloat radius = 8;
  const NSRect rect = NSMakeRect(0, -radius, NSWidth(self.bounds), NSHeight(self.bounds) - 6 + radius);
  [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] fill];
}
@end

@interface MeetDeskMenuSlider : NSView
@property(nonatomic, copy) void (^commit)(int);
@property(nonatomic, strong) NSTextField* valueLabel;
@property(nonatomic, copy) NSString* unit;
- (NSString*)textForValue:(int)value;
- (void)slide:(NSSlider*)sender;
@end

@implementation MeetDeskMenuSlider
- (NSString*)textForValue:(int)value
{
  return [NSString stringWithFormat:@"%d%@", value, self.unit];
}
- (void)slide:(NSSlider*)sender
{
  self.valueLabel.stringValue = [self textForValue:sender.intValue];
  if (self.commit)
    self.commit(sender.intValue);
}
@end

namespace {

NSImage*
symbol(NSString* name)
{
  if (name.length)
    return [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil]
      imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:13
        weight:NSFontWeightRegular]];
  return nil;
}

NSImage*
controlIcon(const QString& name, CGFloat size = 17, bool useTemplate = true)
{
  if (name.isEmpty())
    return nil;
  QFile resource(controlMenuIconPath(name));
  if (resource.open(QIODevice::ReadOnly)) {
    const auto bytes = resource.readAll();
    auto* image = [[NSImage alloc] initWithData:[NSData dataWithBytes:bytes.constData() length:bytes.size()]];
    if (image) {
      image.size = NSMakeSize(size, size);
      [image setTemplate:useTemplate];
      return image;
    }
  }
  return symbol(name.toNSString());
}

NSImage*
menuImage(const QAction& action)
{
  return controlIcon(action.property("symbol").toString(), 18, !action.property("destructive").toBool());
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
  const CGFloat padding = 12;
  const CGFloat gap = 8;
  const CGFloat rowHeight = 32;
  const CGFloat trackWidth = 122;
  auto* view = [[MeetDeskMenuSlider alloc] initWithFrame:NSZeroRect];
  view.unit = source.property("unit").toString().toNSString();
  if (source.property("showMaximum").toBool())
    view.unit = [NSString stringWithFormat:@"/%d%@", source.maximum(), view.unit];

  auto* caption = [NSTextField labelWithString:action.text().toNSString()];
  caption.font = [NSFont menuFontOfSize:0];
  [caption sizeToFit];
  view.valueLabel = [NSTextField labelWithString:[view textForValue:source.maximum()]];
  view.valueLabel.alignment = NSTextAlignmentRight;
  view.valueLabel.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.smallSystemFontSize weight:NSFontWeightRegular];
  view.valueLabel.textColor = NSColor.secondaryLabelColor;
  [view.valueLabel sizeToFit]; // Reserve space for the widest value while dragging.
  view.valueLabel.stringValue = [view textForValue:source.value()];

  auto* slider = [NSSlider sliderWithValue:source.value() minValue:source.minimum()
                                   maxValue:source.maximum() target:view action:@selector(slide:)];
  slider.continuous = source.property("continuousTracking").toBool();
  slider.enabled = action.isEnabled();
  [slider setAccessibilityLabel:caption.stringValue];

  CGFloat x = padding;
  auto add = [&](NSView* child, NSSize size) {
    child.frame = NSMakeRect(x, std::round((rowHeight - size.height) / 2), size.width, size.height);
    [view addSubview:child];
    x = NSMaxX(child.frame) + gap;
  };
  if (auto* image = menuImage(action))
    add([NSImageView imageViewWithImage:image], image.size);
  add(caption, caption.frame.size);
  add(slider, NSMakeSize(trackWidth, slider.intrinsicContentSize.height));
  add(view.valueLabel, view.valueLabel.frame.size);
  [view setFrameSize:NSMakeSize(x - gap + padding, rowHeight)];
  slider.autoresizingMask = NSViewWidthSizable;
  view.valueLabel.autoresizingMask = NSViewMinXMargin;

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
                                                action:nullptr keyEquivalent:@""];
    item.enabled = action->isEnabled();
    item.state = action->isChecked() ? NSControlStateValueOn : NSControlStateValueOff;
    item.image = menuImage(*action);
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
    if (@available(macOS 27.0, *))
      item.preferredImageVisibility = NSMenuItemImageVisibilityVisible;
#endif
    const auto initialSymbol = action->property("symbol").toString();
    __weak MeetDeskMenuItem* weakItem = item;
    item->actionChanged = QObject::connect(action, &QAction::changed, action,
        [action, weakItem, currentSymbol = initialSymbol]() mutable {
      MeetDeskMenuItem* liveItem = weakItem;
      liveItem.title = action->text().toNSString();
      liveItem.enabled = action->isEnabled();
      liveItem.state = action->isChecked() ? NSControlStateValueOn : NSControlStateValueOff;
      const auto symbol = action->property("symbol").toString();
      if (symbol != currentSymbol) {
        liveItem.image = menuImage(*action);
        currentSymbol = symbol;
      }
    });
    if (@available(macOS 14.4, *)) {
      const auto subtitle = action->property("subtitle").toString();
      if (!subtitle.isEmpty())
        item.subtitle = subtitle.toNSString();
    }
    if (action->property("destructive").toBool()) {
      item.attributedTitle = [[NSAttributedString alloc] initWithString:item.title
        attributes:@{NSForegroundColorAttributeName: NSColor.systemRedColor}];
    }
    if (auto* submenu = action->menu()) {
      item.submenu = nativeMenu(*submenu);
    } else if (auto* widget = qobject_cast<QWidgetAction*>(action)) {
      if (auto* slider = qobject_cast<QSlider*>(widget->defaultWidget()))
        item.view = menuSlider(*action, *slider);
    } else {
      const QPointer<QAction> guarded(action);
      item.target = item;
      item.action = @selector(performAction:);
      item.invoke = ^{ trigger(guarded); };
    }
    [menu addItem:item];
  }
  return menu;
}

MeetDeskToolbarButton*
button(NSString* title, NSString* icon, CGFloat width, bool bordered, CGFloat iconButtonHeight = 0,
       NSButtonCell* cell = nil)
{
  auto* button = [[MeetDeskToolbarButton alloc] initWithFrame:NSMakeRect(0, 0, width, 28)];
  if (cell) button.cell = cell;
  button.title = title;
  button.image = symbol(icon);
  button.imagePosition = title.length ? NSImageLeft : NSImageOnly;
  button.imageHugsTitle = YES;
  button.alignment = NSTextAlignmentCenter;
  button.bezelStyle = NSBezelStyleRounded;
  button.bordered = bordered;
  button.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
  button.lineBreakMode = NSLineBreakByTruncatingTail;
  if (button.imagePosition == NSImageOnly) {
    [button.widthAnchor constraintEqualToConstant:width].active = YES;
    [button.heightAnchor constraintEqualToConstant:(iconButtonHeight > 0 ? iconButtonHeight : MIN(width, 28))].active = YES;
  }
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
      if (alignTrailing)
        menu.minimumWidth = 202;
      const auto bounds = sender.bounds;
      const CGFloat x = alignTrailing ? NSMaxX(bounds) - menu.size.width : NSMinX(bounds);
      // Anchor to the content edge so the menu clears the entire toolbar button.
      const auto contentTop = NSMakePoint(0, NSMaxY(sender.window.contentLayoutRect));
      const CGFloat y = [sender convertPoint:contentTop fromView:nil].y;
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

void revealMeetDeskFileInFinder(const QString& path)
{
  const QFileInfo file(path);
  if (file.exists()) {
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:
      @[[NSURL fileURLWithPath:file.absoluteFilePath().toNSString()]]];
  } else {
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:file.absolutePath().toNSString()
                                                                  isDirectory:YES]];
  }
}

struct MacSessionToolbar::Impl
{
  __weak NSWindow* window;
  NSToolbar* toolbar;
  MeetDeskToolbarDelegate* delegate;
  NSStackView* displays;
  NSScrollView* tabStrip;
  NSLayoutConstraint* tabWidth;
  __weak NSView* selectedDisplay;
  id resizeObserver;
  MeetDeskToolbarButton* security;
  MeetDeskToolbarButton* connection;
  NSPopover* network;
  NSTextField* networkHeadline;
  NSMutableArray<NSTextField*>* networkValues;
  NSTextField* elapsed;
  QMetaObject::Connection addDisplayConnection;
  QMetaObject::Connection voiceConnection;

  void resizeDisplayStrip()
  {
    const CGFloat budget = MAX(72, window.frame.size.width - 480);
    for (MeetDeskDisplayTab* group in displays.arrangedSubviews) {
      auto* tab = (NSButton*)group.arrangedSubviews.firstObject;
      const CGFloat tabWidth = MIN(232, budget);
      const CGFloat accessories = group.arrangedSubviews.count > 1 ? 28 : 0;
      tab.imagePosition = tabWidth - accessories < 88 ? NSImageOnly : NSImageLeft;
      tab.alignment = tab.imagePosition == NSImageOnly ? NSTextAlignmentCenter : NSTextAlignmentLeft;
      group.tabWidth.constant = tabWidth;
    }
    const CGFloat width = MAX(1, ceil(displays.fittingSize.width));
    [displays setFrameSize:NSMakeSize(width, 40)];
    [displays layoutSubtreeIfNeeded];
    tabWidth.constant = MAX(32, MIN(width, budget));
    [tabStrip.superview layoutSubtreeIfNeeded];
    if (selectedDisplay)
      [displays scrollRectToVisible:selectedDisplay.frame];
  }

  void add(NSString* identifier, NSString* label, NSView* view,
           NSToolbarItemVisibilityPriority priority = NSToolbarItemVisibilityPriorityStandard)
  {
    auto* item = [[NSToolbarItem alloc] initWithItemIdentifier:identifier];
    item.label = label;
    item.view = view;
    item.bordered = NO;
    item.visibilityPriority = priority;
    item.autovalidates = NO;
    delegate.items[identifier] = item;
    delegate.identifiers = [delegate.identifiers arrayByAddingObject:identifier];
  }
};

MacSessionToolbar::MacSessionToolbar(QWidget& widget, const QString& device, QMenu* securityMenu,
                                     QMenu& controls, QAction* addDisplay, QAction* voice)
  : impl(std::make_unique<Impl>())
{
  auto* view = (__bridge NSView*)(reinterpret_cast<void*>(widget.winId()));
  impl->window = view.window;
  impl->delegate = [MeetDeskToolbarDelegate new];
  impl->delegate.identifiers = @[];
  impl->delegate.items = [NSMutableDictionary dictionary];

  auto* name = [NSTextField labelWithString:device.toNSString()];
  name.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
  name.lineBreakMode = NSLineBreakByTruncatingTail;
  name.toolTip = name.stringValue;
  [name.widthAnchor constraintEqualToConstant:qBound<CGFloat>(48, ceil(name.intrinsicContentSize.width), 154)].active = YES;
  auto* deviceItem = [NSStackView stackViewWithViews:@[name]];
  deviceItem.edgeInsets = NSEdgeInsetsMake(0, 8, 0, 0);
  impl->add(@"device", @"设备", deviceItem);

  impl->security = button(@"", @"shield", 24, false);
  if (securityMenu) attachMenu(impl->security, *securityMenu, false);
  impl->security.enabled = securityMenu != nullptr;
  impl->add(@"security", @"安全状态", impl->security);

  impl->displays = [NSStackView stackViewWithViews:@[]];
  impl->displays.orientation = NSUserInterfaceLayoutOrientationHorizontal;
  impl->displays.alignment = NSLayoutAttributeCenterY;
  impl->displays.edgeInsets = NSEdgeInsetsZero;
  impl->displays.spacing = 6;
  impl->tabStrip = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 32, 40)];
  impl->tabStrip.borderType = NSNoBorder;
  impl->tabStrip.drawsBackground = NO;
  impl->tabStrip.documentView = impl->displays;
  impl->tabStrip.hasHorizontalScroller = YES;
  impl->tabStrip.scrollerStyle = NSScrollerStyleOverlay;
  impl->tabStrip.autohidesScrollers = YES;
  [impl->tabStrip.heightAnchor constraintEqualToConstant:40].active = YES;
  impl->tabWidth = [impl->tabStrip.widthAnchor constraintEqualToConstant:32];
  impl->tabWidth.active = YES;
  impl->resizeObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResizeNotification
      object:impl->window queue:nil usingBlock:^(NSNotification*) {
    impl->resizeDisplayStrip();
  }];
  impl->add(@"display", @"显示屏", impl->tabStrip, NSToolbarItemVisibilityPriorityHigh);
  if (addDisplay) {
    auto* add = button(@"", @"plus", 28, false);
    add.toolTip = addDisplay->text().toNSString();
    [add setAccessibilityLabel:add.toolTip];
    attachAction(add, addDisplay);
    add.enabled = addDisplay->isEnabled();
    auto* spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    spinner.style = NSProgressIndicatorStyleSpinning;
    spinner.controlSize = NSControlSizeSmall;
    spinner.displayedWhenStopped = NO;
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [add addSubview:spinner];
    [NSLayoutConstraint activateConstraints:@[
      [spinner.centerXAnchor constraintEqualToAnchor:add.centerXAnchor],
      [spinner.centerYAnchor constraintEqualToAnchor:add.centerYAnchor],
      [spinner.widthAnchor constraintEqualToConstant:16],
      [spinner.heightAnchor constraintEqualToConstant:16]
    ]];
    impl->addDisplayConnection = QObject::connect(addDisplay, &QAction::changed, &widget, [add, addDisplay, spinner] {
      bool busy = addDisplay->property("busy").toBool();
      add.image = busy ? nil : symbol(@"plus");
      if (busy) [spinner startAnimation:nil]; else [spinner stopAnimation:nil];
      add.enabled = addDisplay->isEnabled();
    });
    impl->add(@"addDisplay", add.toolTip, add);
  }

  impl->connection = button(@"", @"cellularbars", 28, false);
  impl->connection.image = [impl->connection.image imageWithSymbolConfiguration:
      [NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightRegular]];
  impl->network = [NSPopover new];
  impl->network.behavior = NSPopoverBehaviorTransient;
  impl->network.contentViewController = [NSViewController new];
  auto* popover = impl->network;
  impl->connection.invoke = ^(MeetDeskToolbarButton* sender) {
    if (popover.isShown)
      [popover performClose:sender];
    else if (popover.contentViewController.isViewLoaded)
      [popover showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMinY];
  };
  [impl->connection setAccessibilityLabel:@"网络状态"];
  impl->add(@"connection", @"网络状态", impl->connection, NSToolbarItemVisibilityPriorityHigh);
  setConnection(QStringLiteral("连接中"), false);

  impl->elapsed = [NSTextField labelWithString:@"00:00:00"];
  impl->elapsed.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightMedium];
  impl->elapsed.textColor = NSColor.secondaryLabelColor;
  [impl->elapsed setAccessibilityLabel:@"连接时长"];
  impl->elapsed.alignment = NSTextAlignmentCenter;
  [impl->elapsed.widthAnchor constraintEqualToConstant:ceil(impl->elapsed.intrinsicContentSize.width)].active = YES;
  impl->add(@"elapsed", @"连接时长", impl->elapsed, NSToolbarItemVisibilityPriorityLow);

  impl->delegate.identifiers = [impl->delegate.identifiers arrayByAddingObject:NSToolbarFlexibleSpaceItemIdentifier];

  if (voice) {
    auto* mic = button(@"", nil, 30, false);
    mic.toolTip = voice->text().toNSString();
    [mic setAccessibilityLabel:mic.toolTip];
    attachAction(mic, voice);
    const auto refreshVoice = [mic, voice] {
      mic.image = controlIcon(voice->isChecked() ? QStringLiteral("mic.fill") : QStringLiteral("mic.slash"), 28);
      mic.state = voice->isChecked() ? NSControlStateValueOn : NSControlStateValueOff;
    };
    refreshVoice();
    impl->voiceConnection = QObject::connect(voice, &QAction::changed, &widget, refreshVoice);
    impl->add(@"microphone", mic.toolTip, mic);
  }

  auto* control = button(@"控制中心", @"switch.2", 84, false);
  control.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
  [control.widthAnchor constraintEqualToConstant:84].active = YES;
  [control.heightAnchor constraintEqualToConstant:28].active = YES;
  attachMenu(control, controls, true);
  control.toolTip = @"打开控制中心，调整画面、声音和会话工具";
  impl->add(@"controls", @"控制中心", control, NSToolbarItemVisibilityPriorityUser);

  impl->toolbar = [[NSToolbar alloc] initWithIdentifier:@"MeetDeskSession"];
  impl->toolbar.delegate = impl->delegate;
  impl->toolbar.displayMode = NSToolbarDisplayModeIconOnly;
  impl->window.titleVisibility = NSWindowTitleHidden;
  impl->window.titlebarAppearsTransparent = YES;
  impl->window.backgroundColor = [NSColor colorWithName:nil dynamicProvider:^NSColor*(NSAppearance* appearance) {
    auto* match = [appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    if ([match isEqualToString:NSAppearanceNameDarkAqua])
      return [NSColor colorWithWhite:0.17 alpha:1];
    return [NSColor colorWithSRGBRed:0.85 green:0.86 blue:0.88 alpha:1];
  }];
  impl->window.toolbarStyle = NSWindowToolbarStyleUnifiedCompact;
  impl->window.toolbar = impl->toolbar;
}

MacSessionToolbar::~MacSessionToolbar()
{
  [NSNotificationCenter.defaultCenter removeObserver:impl->resizeObserver];
  QObject::disconnect(impl->addDisplayConnection);
  QObject::disconnect(impl->voiceConnection);
  [impl->network close];
  impl->window.toolbar = nil;
}

void
MacSessionToolbar::setDisplays(const QList<QAction*>& choices, const QJsonObject& owned, int current,
                               std::function<void(int)> remove, bool removable)
{
  for (NSView* view in impl->displays.arrangedSubviews) {
    [impl->displays removeArrangedSubview:view];
    [view removeFromSuperview];
  }
  impl->selectedDisplay = nil;
  int index = 0;
  for (auto* choice : choices) {
    auto* group = [MeetDeskDisplayTab stackViewWithViews:@[]];
    group.selected = index++ == current;
    group.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    group.alignment = NSLayoutAttributeCenterY;
    group.spacing = 0;
    group.distribution = NSStackViewDistributionFill;
    group.edgeInsets = NSEdgeInsetsZero;
    [group.heightAnchor constraintEqualToConstant:40].active = YES;
    group.tabWidth = [group.widthAnchor constraintEqualToConstant:232];
    group.tabWidth.active = YES;
    auto* tab = button(choice->text().toNSString(), @"rectangle", 120, false, 0,
                       [[MeetDeskDisplayTabCell alloc] initTextCell:@""]);
    [tab setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    tab.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
    tab.toolTip = choice->text().toNSString();
    [tab setAccessibilityLabel:tab.toolTip];
    if (group.selected) impl->selectedDisplay = group;
    attachAction(tab, choice);
    [group addArrangedSubview:tab];
    [tab.heightAnchor constraintEqualToAnchor:group.heightAnchor].active = YES;
    const int key = owned.value(choice->data().toString()).toInt();
    if (removable && key > 0) {
      auto* close = button(@"", @"xmark", 28, false, 40);
      close.toolTip = @"关闭虚拟显示器";
      [close setAccessibilityLabel:close.toolTip];
      close.invoke = ^(MeetDeskToolbarButton*) { remove(key); };
      [group addArrangedSubview:close];
    }
    [impl->displays addArrangedSubview:group];
  }
  impl->resizeDisplayStrip();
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
  impl->connection.toolTip = [NSString stringWithFormat:@"%@ · 查看网络状态与传输统计", path.toNSString()];
}

void
MacSessionToolbar::setElapsed(const QString& elapsed)
{
  auto* value = elapsed.toNSString();
  if (![impl->elapsed.stringValue isEqualToString:value])
    impl->elapsed.stringValue = value;
}


void
MacSessionToolbar::setNetworkDetails(const QString& headline, const NetworkRows& rows)
{
  if (!impl->networkValues) {
    constexpr CGFloat width = 304;
    constexpr CGFloat margin = 14;
    constexpr CGFloat headlineBottomPadding = 6;
    const CGFloat height = 54 + headlineBottomPadding + 20 * rows.size();
    auto* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
    auto* signal = [[NSImageView alloc] initWithFrame:NSMakeRect(margin, height - 33, 20, 20)];
    signal.image = symbol(@"cellularbars");
    signal.contentTintColor = NSColor.systemGreenColor;
    [view addSubview:signal];
    impl->networkHeadline = [NSTextField labelWithString:@""];
    impl->networkHeadline.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    impl->networkHeadline.frame = NSMakeRect(42, height - 33, width - 56, 20);
    [view addSubview:impl->networkHeadline];

    impl->networkValues = [NSMutableArray array];
    CGFloat y = height - 48 - headlineBottomPadding;
    for (const auto& [caption, value] : rows) {
      if (caption.isEmpty()) {
        auto* separator = [[NSBox alloc] initWithFrame:NSMakeRect(margin, y + 9, width - 2 * margin, 1)];
        separator.boxType = NSBoxSeparator;
        [view addSubview:separator];
      } else {
        auto* label = [NSTextField labelWithString:caption.toNSString()];
        label.textColor = NSColor.secondaryLabelColor;
        label.frame = NSMakeRect(margin, y, 110, 18);
        [view addSubview:label];

        auto* field = [NSTextField labelWithString:value.toNSString()];
        field.lineBreakMode = NSLineBreakByTruncatingTail;
        field.frame = NSMakeRect(125, y, width - 125 - margin, 18);
        [view addSubview:field];
        [impl->networkValues addObject:field];
      }
      y -= 20;
    }
    impl->network.contentViewController.view = view;
    impl->network.contentSize = view.frame.size;
  }
  impl->networkHeadline.stringValue = headline.toNSString();
  NSUInteger index = 0;
  for (const auto& [caption, value] : rows) {
    if (!caption.isEmpty()) {
      auto* field = impl->networkValues[index++];
      field.stringValue = value.toNSString();
      field.toolTip = field.stringValue;
    }
  }
}
