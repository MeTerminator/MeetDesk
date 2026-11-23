// CoreGraphics' virtual display classes are resolved at runtime.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <map>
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
struct SessionDisplays {
    std::map<int, MDVirtualDisplay *> extra;
    MDVirtualDisplay *exclusive = nil;
    std::vector<CGDirectDisplayID> disabled;
};
std::map<int, SessionDisplays> sessions;
unsigned serial = 0;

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
    settings.hiDPI = 0;
    MDDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:width height:height refreshRate:rate > 0 ? rate : 60];
    if (!mode) return nil;
    settings.modes = @[mode];
    if (![display applySettings:settings]) return nil;
    return display;
}

bool setEnabled(const std::vector<CGDirectDisplayID>& displays, bool enabled) {
    CGDisplayConfigRef txn = nullptr;
    if (!configure || CGBeginDisplayConfiguration(&txn) != kCGErrorSuccess) return false;
    for (auto id : displays) {
        if (configure(txn, id, enabled) != kCGErrorSuccess) {
            CGCancelDisplayConfiguration(txn);
            return false;
        }
    }
    return CGCompleteDisplayConfiguration(txn, kCGConfigureForAppOnly) == kCGErrorSuccess;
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
    if (!mode) return 0;
    double rate = CGDisplayModeGetRefreshRate(mode);
    CGDisplayModeRelease(mode);
    if (rate <= 0) {
        for (NSScreen *screen in NSScreen.screens)
            if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == id)
                if (@available(macOS 12.0, *)) rate = screen.maximumFramesPerSecond;
    }
    return static_cast<unsigned>(rate + 0.5);
}

extern "C" bool meetdesk_display_supported() {
    return configure && NSClassFromString(@"CGVirtualDisplay") && NSClassFromString(@"CGVirtualDisplaySettings")
        && NSClassFromString(@"CGVirtualDisplayDescriptor") && NSClassFromString(@"CGVirtualDisplayMode");
}

extern "C" bool meetdesk_display_change(int owner, bool exclusive, bool on) {
    std::lock_guard<std::mutex> lock(mutex);
    @autoreleasepool {
        auto& state = sessions[owner];
        if (!on) {
            if (!exclusive && state.exclusive) return false;
            if (!exclusive) { state.extra.clear(); return true; }
            if (state.exclusive && !setEnabled(state.disabled, true)) return false;
            state.disabled.clear();
            state.exclusive = nil;
            return true;
        }
        if (exclusive && state.exclusive) return true;
        for (const auto& session : sessions) if (session.second.exclusive) return false;
        if (state.extra.size() >= 8) return false;
        uint32_t count = 0;
        CGDirectDisplayID active[64];
        if (CGGetActiveDisplayList(64, active, &count) != kCGErrorSuccess || count == 64) return false;
        MDVirtualDisplay *display = createDisplay();
        if (!display) return false;
        if (!exclusive) { state.extra.emplace(serial, display); return true; }
        for (int i = 0; i < 40 && !CGDisplayIsActive(display.displayID); ++i)
            [NSThread sleepForTimeInterval:0.05];
        if (!CGDisplayIsActive(display.displayID)) return false;
        std::vector<CGDirectDisplayID> previous(active, active + count);
        if (!setEnabled(previous, false)) return false;
        uint32_t remaining = 0;
        CGDirectDisplayID only[2];
        for (int i = 0; i < 40; ++i) {
            if (CGGetActiveDisplayList(2, only, &remaining) == kCGErrorSuccess &&
                remaining == 1 && only[0] == display.displayID) break;
            [NSThread sleepForTimeInterval:0.05];
        }
        if (remaining != 1 || only[0] != display.displayID) {
            if (!setEnabled(previous, true)) CGRestorePermanentDisplayConfiguration();
            return false;
        }
        state.disabled = std::move(previous);
        state.exclusive = display;
        return true;
    }
}

extern "C" void meetdesk_display_release(int owner) {
    std::lock_guard<std::mutex> lock(mutex);
    releaseMute(owner);
    auto it = sessions.find(owner);
    if (it == sessions.end()) return;
    if (it->second.exclusive && !setEnabled(it->second.disabled, true))
        CGRestorePermanentDisplayConfiguration();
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
    if (session == sessions.end() || session->second.exclusive) return false;
    auto& extra = session->second.extra;
    auto it = extra.find(key);
    if (it == extra.end()) return false;
    auto id = it->second.displayID;
    extra.erase(it);
    for (int attempt = 0; attempt < 60 && CGDisplayIsActive(id); ++attempt)
        [NSThread sleepForTimeInterval:0.05];
    return true;
}
