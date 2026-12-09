// Run in a logged-in Mac session. Link with meetdesk_display.mm using
// -std=c++17 -fobjc-arc -framework AppKit -framework CoreGraphics -framework CoreAudio.
#import <AppKit/AppKit.h>
#include <atomic>
#include <cstdio>
#include <thread>
#include <map>
#include <tuple>
#include <unistd.h>

extern "C" void meetdesk_pump_display_events();
extern "C" const char *meetdesk_display_failure();
extern "C" bool meetdesk_display_change(int, bool, bool);
extern "C" void meetdesk_display_release(int);
extern "C" int meetdesk_extra_name(int, unsigned, char *, unsigned);
extern "C" bool meetdesk_extra_remove(int, int);

using Screen = std::tuple<bool, CGFloat, CGFloat, CGFloat, CGFloat, int32_t, CGDirectDisplayID>;
using Layout = std::map<CGDirectDisplayID, Screen>;
static Layout layout() {
    CGDirectDisplayID ids[64];
    uint32_t count = 0;
    Layout result;
    if (CGGetOnlineDisplayList(64, ids, &count)) return result;
    for (unsigned i = 0; i < count; ++i) {
        const auto id = ids[i];
        const auto b = CGDisplayBounds(id);
        auto mode = CGDisplayCopyDisplayMode(id);
        result[id] = {CGDisplayIsMain(id), b.origin.x, b.origin.y, b.size.width,
                      b.size.height, mode ? CGDisplayModeGetIODisplayModeID(mode) : -1,
                      CGDisplayMirrorsDisplay(id)};
        if (mode) CGDisplayModeRelease(mode);
    }
    return result;
}

static bool restored(const Layout& expected) {
    for (int i = 0; i < 60; ++i) {
        auto actual = layout();
        // A newly attached virtual screen may initially publish only its bounds.
        for (const auto& [id, screen] : expected) {
            if (actual.count(id) && std::get<5>(screen) == -1) std::get<5>(actual[id]) = -1;
        }
        if (actual == expected) return true;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    }
    return false;
}

static bool failed(const char *step) {
    std::fprintf(stderr, "Failed to %s (%s)\n", step, meetdesk_display_failure());
    return false;
}

static bool exercise(int owner, const Layout& original) {
    if (original.empty() || !meetdesk_display_change(owner, false, true)) return failed("create first extension");
    char name[32]{};
    int key = meetdesk_extra_name(owner, 0, name, sizeof(name));
    auto extra = static_cast<CGDirectDisplayID>(strtoul(name, nullptr, 10));
    if (key <= 0 || original.count(extra)) return failed("identify first extension");
    if (!meetdesk_display_change(owner, false, true)) return failed("create second extension");
    char secondName[32]{};
    int second = meetdesk_extra_name(owner, 1, secondName, sizeof(secondName));
    if (second <= 0 || second == key || !meetdesk_extra_remove(owner, key)) return failed("remove first extension");
    for (int i = 0; i < 60 && CGDisplayIsOnline(extra); ++i)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    if (CGDisplayIsOnline(extra)) return failed("detach first extension");
    key = second;
    extra = static_cast<CGDirectDisplayID>(strtoul(secondName, nullptr, 10));
    if (!CGDisplayIsActive(extra)) return failed("retain second extension");
    auto bounds = CGDisplayBounds(extra);
    CGFloat left = 0;
    for (const auto& entry : original) left = std::min(left, std::get<1>(entry.second));
    CGDisplayConfigRef txn = nullptr;
    if (CGBeginDisplayConfiguration(&txn)) return failed("begin layout configuration");
    if (CGConfigureDisplayOrigin(txn, extra, left - bounds.size.width, 0)) {
        CGCancelDisplayConfiguration(txn);
        return failed("place extension left of the main screen");
    }
    if (CGCompleteDisplayConfiguration(txn, kCGConfigureForAppOnly)) return failed("commit negative-origin layout");
    const auto extended = layout();
    if (extended.size() != original.size() + 1 || CGDisplayBounds(extra).origin.x >= 0)
        return failed("read negative-origin layout");
    if (!meetdesk_display_change(owner, true, true)) return failed("enter super screen");
    const auto only = layout();
    if (only.size() != 1 || extended.count(only.begin()->first)) return failed("isolate super screen");
    if (meetdesk_display_change(owner + 1, true, true) || meetdesk_extra_remove(owner + 1, key))
        return failed("enforce grant ownership");
    if (!meetdesk_display_change(owner, true, false) || !restored(extended)) return failed("restore extended layout");
    if (!meetdesk_extra_remove(owner, key) || !restored(original)) return failed("restore original layout");
    // An abrupt transport close takes the native release path without an off command.
    return meetdesk_display_change(owner, true, true);
}

int main() {
    std::atomic<bool> finished{false};
    bool ok = false;
    std::thread session([&] {
        @autoreleasepool {
            const auto original = layout();
            const auto owner = getpid();
            ok = exercise(owner, original);
            meetdesk_display_release(owner);
            meetdesk_display_release(owner + 1);
            ok = restored(original) && ok;
        }
        finished.store(true);
    });
    while (!finished.load()) meetdesk_pump_display_events();
    session.join();
    if (!ok) return 1;
    std::puts("PASS: negative-origin extension, exclusive ownership, explicit restore and grant release");
}
