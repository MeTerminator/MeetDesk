// CoreGraphics' virtual display classes are resolved at runtime.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <map>
#include <memory>
#include <algorithm>
#include <set>
#import <CoreAudio/CoreAudio.h>
#include <vector>
#include <mutex>

@interface MDDisplayDescriptor : NSObject
@property(copy) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@property dispatch_queue_t queue;
@end
@interface MDDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)rate;
@end
@interface MDDisplaySettings : NSObject
@property(copy) NSArray *modes;
@property unsigned int hiDPI;
@end
@interface MDVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(MDDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(MDDisplaySettings *)settings;
@property(readonly) CGDirectDisplayID displayID;
@end

namespace {
using Configure = CGError (*)(CGDisplayConfigRef, CGDirectDisplayID, bool);
Configure configure = reinterpret_cast<Configure>(dlsym(RTLD_DEFAULT, "CGSConfigureDisplayEnabled"));
std::mutex mutex;
struct SavedDisplay {
    CGDirectDisplayID id, mirror;
    CGRect bounds;
    std::shared_ptr<CGDisplayMode> mode;
};
using Layout = std::vector<SavedDisplay>;

struct SessionDisplays {
    std::map<int, MDVirtualDisplay *> extra;
    MDVirtualDisplay *exclusive = nil;
    Layout previous;
};
std::map<int, SessionDisplays> sessions;
unsigned serial = 0;
thread_local const char *failure = "";
bool fail(const char *detail) {
    failure = detail;
    return false;
}

MDVirtualDisplay *createDisplay() {
    MDDisplayDescriptor *desc = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    desc.name = @"MeetDesk";
    desc.vendorID = 0x4d44;
    desc.productID = 1;
    desc.serialNum = ++serial;
    desc.sizeInMillimeters = CGSizeMake(600, 338);
    auto primary = CGDisplayCopyDisplayMode(CGMainDisplayID());
    if (!primary) return nil;
    unsigned width = CGDisplayModeGetPixelWidth(primary);
    unsigned height = CGDisplayModeGetPixelHeight(primary);
    double rate = CGDisplayModeGetRefreshRate(primary);
    unsigned logicalWidth = CGDisplayModeGetWidth(primary);
    unsigned logicalHeight = CGDisplayModeGetHeight(primary);
    bool retina = logicalWidth * 2 == width && logicalHeight * 2 == height;
    CGDisplayModeRelease(primary);
    if (rate <= 0) {
        for (NSScreen *screen in NSScreen.screens)
            if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == CGMainDisplayID())
                if (@available(macOS 12.0, *)) rate = screen.maximumFramesPerSecond;
    }
    desc.maxPixelsWide = width;
    desc.maxPixelsHigh = height;
    desc.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    MDVirtualDisplay *display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:desc];
    MDDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    settings.hiDPI = retina;
    MDDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:(retina ? logicalWidth : width) height:(retina ? logicalHeight : height) refreshRate:rate > 0 ? rate : 60];
    if (!mode) return nil;
    settings.modes = @[mode];
    if (![display applySettings:settings]) return nil;
    return display;
}

// The online list includes mirror followers. Keep the original modes retained
// until the last transport releases the grant or restoration is confirmed.
bool snapshot(Layout& layout) {
    CGDirectDisplayID ids[64];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(64, ids, &count) || !count || count == 64) return false;
    for (unsigned i = 0; i < count; ++i) {
        auto id = ids[i];
        if (!CGDisplayIsActive(id) && !CGDisplayIsInMirrorSet(id)) continue;
        auto mode = CGDisplayCopyDisplayMode(id);
        // Some CGVirtualDisplay outputs expose bounds but no copyable mode.
        layout.push_back({id, CGDisplayMirrorsDisplay(id), CGDisplayBounds(id),
            {mode, [](auto m) { if (m) CGDisplayModeRelease(m); }}});
    }
    return !layout.empty();
}

template<class Predicate>
bool waitFor(Predicate ready) {
    for (unsigned attempt = 0; attempt < 60; ++attempt) {
        if (ready()) return true;
        [NSThread sleepForTimeInterval:0.05];
    }
    return ready();
}

template<class Changes>
bool configureLayout(Changes changes) {
    if (![NSThread isMainThread]) {
        __block bool ok = false;
        dispatch_sync(dispatch_get_main_queue(), ^{ ok = configureLayout(changes); });
        return ok;
    }
    CGDisplayConfigRef txn = nullptr;
    if (CGBeginDisplayConfiguration(&txn)) return false;
    if (!changes(txn)) {
        CGCancelDisplayConfiguration(txn);
        return false;
    }
    return CGCompleteDisplayConfiguration(txn, kCGConfigureForAppOnly) == kCGErrorSuccess;
}

bool matchesMode(const SavedDisplay& d) {
    if (!d.mode) return true;
    auto current = CGDisplayCopyDisplayMode(d.id);
    if (!current) return false;
    bool matches = CGDisplayModeGetIODisplayModeID(current) == CGDisplayModeGetIODisplayModeID(d.mode.get());
    CGDisplayModeRelease(current);
    return matches;
}

bool removeExtensions(SessionDisplays& state, int key = 0) {
    std::vector<CGDirectDisplayID> ids;
    for (const auto& [ownedKey, display] : state.extra)
        if (!key || key == ownedKey) ids.push_back(display.displayID);
    if (ids.empty()) return key == 0;
    // An enabled CGVirtualDisplay can outlive its last application reference
    // while an active capture still holds the WindowServer display stream.
    if (configure && !configureLayout([&](auto txn) {
        for (auto id : ids) if (CGDisplayIsActive(id) && configure(txn, id, false)) return false;
        return true;
    })) return false;
    if (key) state.extra.erase(key);
    else state.extra.clear();
    return true;
}

bool restore(SessionDisplays& state) {
    if (state.previous.empty()) return true;
    // A disabled display drops out of the online list. Attempt to enable each
    // saved ID first; only skip an unavailable device if CoreGraphics rejects it.
    if (!configureLayout([&](auto txn) {
        for (const auto& d : state.previous)
            if (configure(txn, d.id, true) && CGDisplayIsOnline(d.id)) return false;
        return true;
    })) return false;
    auto exclusiveID = state.exclusive.displayID;
    if (!waitFor([&] {
        CGDirectDisplayID active[2];
        uint32_t count = 0;
        return !CGGetActiveDisplayList(2, active, &count) &&
            (count > 1 || (count == 1 && active[0] != exclusiveID));
    })) return false;
    if (exclusiveID && CGDisplayIsActive(exclusiveID) && !configureLayout([&](auto txn) {
        return configure(txn, exclusiveID, false) == kCGErrorSuccess;
    })) return false;
    // Destroying the temporary display triggers another WindowServer reflow.
    // Apply the saved origins after removal, while keeping the snapshot for retry.
    state.exclusive = nil;
    if (!waitFor([&] { return !exclusiveID || !CGDisplayIsOnline(exclusiveID); })) return false;
    // If the former main screen was unplugged, rebase the surviving
    // arrangement on the new main screen's saved origin.
    CGPoint anchor = CGPointZero;
    const auto main = CGMainDisplayID();
    for (const auto& d : state.previous) {
        if (d.id == main) anchor = d.bounds.origin;
    }
    for (const auto& d : state.previous) {
        if (!d.mirror && CGPointEqualToPoint(d.bounds.origin, CGPointZero) && CGDisplayIsOnline(d.id))
            anchor = CGPointZero;
    }
    auto targetBounds = [&](const SavedDisplay& d) {
        return CGRectOffset(d.bounds, -anchor.x, -anchor.y);
    };
    auto applySavedLayout = [&] {
        return configureLayout([&](auto txn) {
            for (const auto& d : state.previous) {
                if (!CGDisplayIsOnline(d.id)) continue;
                auto mirror = CGDisplayIsOnline(d.mirror) ? d.mirror : kCGNullDirectDisplay;
                if (CGDisplayMirrorsDisplay(d.id) != mirror &&
                    CGConfigureDisplayMirrorOfDisplay(txn, d.id, mirror)) return false;
                if (!mirror && ((!matchesMode(d) && CGConfigureDisplayWithDisplayMode(txn, d.id, d.mode.get(), nullptr)) ||
                    CGConfigureDisplayOrigin(txn, d.id, targetBounds(d).origin.x, targetBounds(d).origin.y))) return false;
            }
            return true;
        });
    };
    auto layoutMatches = [&] {
        for (const auto& d : state.previous) {
            if (!CGDisplayIsOnline(d.id)) continue;
            if (CGDisplayMirrorsDisplay(d.id) != (CGDisplayIsOnline(d.mirror) ? d.mirror : 0) ||
                (!d.mirror && (!CGRectEqualToRect(CGDisplayBounds(d.id), targetBounds(d)) || !matchesMode(d)))) return false;
        }
        return true;
    };
    // Some reconfigurations arrive after CGCompleteDisplayConfiguration returns.
    unsigned stable = 0;
    if (!waitFor([&] {
        if (layoutMatches()) return ++stable >= 5;
        stable = 0;
        applySavedLayout();
        return false;
    })) return false;
    state.previous.clear();
    return true;
}

bool placeExtension(CGDirectDisplayID id, const Layout& layout) {
    CGFloat right = 0;
    for (const auto& d : layout)
        right = std::max(right, CGRectGetMaxX(d.bounds));
    if (!configureLayout([&](auto txn) {
        if (CGDisplayIsInMirrorSet(id) &&
            CGConfigureDisplayMirrorOfDisplay(txn, id, kCGNullDirectDisplay)) return false;
        return CGConfigureDisplayOrigin(txn, id, right, 0) == kCGErrorSuccess;
    })) return false;
    return waitFor([&] {
        if (!CGDisplayIsActive(id) || CGDisplayIsInMirrorSet(id)) return false;
        for (const auto& d : layout)
            if (CGRectIntersectsRect(CGDisplayBounds(id), CGDisplayBounds(d.id))) return false;
        return true;
    });
}
}

namespace {
std::set<int> muteOwners;
AudioDeviceID mutedDevice = kAudioObjectUnknown;
UInt32 originalMute = 0;
bool setSpeakerMute(bool enable) {
    AudioObjectPropertyAddress property{kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 length = sizeof(mutedDevice);
    if (enable && AudioObjectGetPropertyData(kAudioObjectSystemObject, &property, 0, nullptr,
                                              &length, &mutedDevice) != noErr) return false;
    property.mSelector = kAudioDevicePropertyMute;
    property.mScope = kAudioDevicePropertyScopeOutput;
    if (enable && AudioObjectGetPropertyData(mutedDevice, &property, 0, nullptr, &length,
                                              &originalMute) != noErr) return false;
    UInt32 value = enable ? 1 : originalMute;
    return AudioObjectSetPropertyData(mutedDevice, &property, 0, nullptr, sizeof(value), &value) == noErr;
}
bool releaseMute(int owner) {
    if (!muteOwners.count(owner)) return true;
    if (muteOwners.size() == 1 && !setSpeakerMute(false)) return false;
    muteOwners.erase(owner);
    return true;
}
}

// A headless host still needs AppKit's WindowServer events. A bare CF
// run loop services dispatch but leaves screen-parameter events queued.
extern "C" void meetdesk_pump_display_events() {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            [app setActivationPolicy:NSApplicationActivationPolicyProhibited];
            [app finishLaunching];
        });
        NSEvent *event = [app nextEventMatchingMask:NSEventMaskAny
            untilDate:[NSDate dateWithTimeIntervalSinceNow:0.1] inMode:NSDefaultRunLoopMode dequeue:YES];
        if (event) [app sendEvent:event];
    }
}

extern "C" bool meetdesk_host_mute(int owner, bool enable) {
    std::lock_guard<std::mutex> lock(mutex);
    if (!enable) return releaseMute(owner);
    if (muteOwners.empty() && !setSpeakerMute(true)) return false;
    muteOwners.insert(owner);
    return true;
}

extern "C" unsigned meetdesk_display_rate(const char *name) {
    auto id = static_cast<CGDirectDisplayID>(strtoul(name, nullptr, 10));
    auto mode = CGDisplayCopyDisplayMode(id);
    double rate = mode ? CGDisplayModeGetRefreshRate(mode) : 0;
    if (mode) CGDisplayModeRelease(mode);
    if (rate <= 0) {
        for (NSScreen *screen in NSScreen.screens)
            if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == id)
                if (@available(macOS 12.0, *)) rate = screen.maximumFramesPerSecond;
    }
    return static_cast<unsigned>(rate + 0.5);
}

extern "C" bool meetdesk_display_supported() {
    return NSClassFromString(@"CGVirtualDisplay") && NSClassFromString(@"CGVirtualDisplaySettings")
        && NSClassFromString(@"CGVirtualDisplayDescriptor") && NSClassFromString(@"CGVirtualDisplayMode");
}

extern "C" bool meetdesk_virtual_only_supported() {
    return configure && meetdesk_display_supported();
}

extern "C" const char *meetdesk_display_failure() { return failure; }

extern "C" bool meetdesk_display_change(int owner, bool exclusive, bool on) {
    std::lock_guard<std::mutex> lock(mutex);
    @autoreleasepool {
        failure = "";
        auto& state = sessions[owner];
        if (!on) {
            if (!exclusive && !state.previous.empty()) return fail("请先恢复原有显示器");
            if (!exclusive) return removeExtensions(state) || fail("扩展屏仍在使用，请重试移除");
            return restore(state) || fail("未能恢复原有布局，请重试恢复显示器");
        }
        if (exclusive && state.exclusive) return true;
        for (const auto& session : sessions) if (!session.second.previous.empty()) return fail("另一项超级屏操作正在使用显示器");
        if (exclusive && !configure) return fail("系统不支持临时停用显示器");
        if (!exclusive && state.extra.size() >= 8) return fail("本会话已创建八块扩展屏");
        Layout previous;
        if (!snapshot(previous)) return fail("无法读取当前显示器布局");
        MDVirtualDisplay *display = createDisplay();
        if (!display || !waitFor([&] {
            CGDirectDisplayID ids[64];
            uint32_t count = 0;
            const auto id = display.displayID;
            return !CGGetOnlineDisplayList(64, ids, &count) &&
                std::find(ids, ids + count, id) != ids + count &&
                CGDisplayMirrorsDisplay(id) != UINT32_MAX && !CGRectIsEmpty(CGDisplayBounds(id));
        }))
            return fail("系统未能创建活动的虚拟显示器");
        if (!exclusive) {
            if (!placeExtension(display.displayID, previous)) return fail("无法为扩展屏分配独立桌面");
            state.extra.emplace(serial, display);
            return true;
        }
        if (!configureLayout([&](auto txn) {
            for (const auto& d : previous) if (configure(txn, d.id, false)) return false;
            return true;
        })) return fail("无法临时停用现有显示器");
        state.previous = std::move(previous);
        state.exclusive = display;
        // WindowServer can keep the previous secondary active during the
        // primary handoff. Reapply the temporary configuration to survivors.
        for (const auto& d : state.previous) {
            if (CGDisplayIsActive(d.id))
                configureLayout([&](auto txn) { return configure(txn, d.id, false) == kCGErrorSuccess; });
        }
        if (waitFor([&] {
            CGDirectDisplayID ids[2];
            uint32_t count = 0;
            return !CGGetActiveDisplayList(2, ids, &count) && count == 1 && ids[0] == display.displayID;
        })) return true;
        if (!restore(state)) {
            CGRestorePermanentDisplayConfiguration();
            state.exclusive = nil;
            state.previous.clear();
        }
        return fail("系统未切换到单一虚拟显示器");
    }
}

extern "C" void meetdesk_display_release(int owner) {
    std::lock_guard<std::mutex> lock(mutex);
    releaseMute(owner);
    auto it = sessions.find(owner);
    if (it == sessions.end()) return;
    if (!restore(it->second))
        CGRestorePermanentDisplayConfiguration();
    removeExtensions(it->second);
    sessions.erase(it);
}

extern "C" int meetdesk_extra_name(int owner, unsigned slot, char *out, unsigned capacity) {
    std::lock_guard<std::mutex> lock(mutex);
    auto session = sessions.find(owner);
    if (session == sessions.end() || slot >= session->second.extra.size()) return 0;
    auto it = std::next(session->second.extra.begin(), slot);
    auto name = std::to_string(it->second.displayID);
    if (name.size() >= capacity) return 0;
    memcpy(out, name.c_str(), name.size() + 1);
    return it->first;
}

extern "C" bool meetdesk_extra_remove(int owner, int key) {
    std::lock_guard<std::mutex> lock(mutex);
    auto session = sessions.find(owner);
    if (session == sessions.end() || !session->second.previous.empty()) return false;
    return key > 0 && removeExtensions(session->second, key);
}
