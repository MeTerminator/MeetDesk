// CoreGraphics' virtual display classes are resolved at runtime.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <map>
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
    std::vector<MDVirtualDisplay *> extra;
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
    desc.maxPixelsWide = 3840;
    desc.maxPixelsHigh = 2160;
    desc.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    MDVirtualDisplay *display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:desc];
    MDDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    settings.hiDPI = 1;
    NSMutableArray *modes = [NSMutableArray array];
    for (auto size : {CGSizeMake(1920,1080), CGSizeMake(1280,720)}) {
        MDDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
            initWithWidth:size.width height:size.height refreshRate:60];
        if (mode) [modes addObject:mode];
    }
    settings.modes = modes;
    if (!modes.count || ![display applySettings:settings]) return nil;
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
        if (!exclusive) { state.extra.push_back(display); return true; }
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
    auto it = sessions.find(owner);
    if (it == sessions.end()) return;
    if (it->second.exclusive && !setEnabled(it->second.disabled, true))
        CGRestorePermanentDisplayConfiguration();
    sessions.erase(it);
}
