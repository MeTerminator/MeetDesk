// Native single-contact input for the RustDesk control channel.
#define WINVER 0x0A00
#define _WIN32_WINNT 0x0A00
#define NTDDI_VERSION 0x0A000006
#include <windows.h>
#include <mutex>
#include <unordered_map>

namespace {
struct TouchApi {
    HMODULE user = GetModuleHandleW(L"user32.dll");
    // Older Windows versions must still be able to load the desktop app.
    decltype(&CreateSyntheticPointerDevice) create =
        reinterpret_cast<decltype(create)>(GetProcAddress(user, "CreateSyntheticPointerDevice"));
    decltype(&InjectSyntheticPointerInput) inject =
        reinterpret_cast<decltype(inject)>(GetProcAddress(user, "InjectSyntheticPointerInput"));
    decltype(&DestroySyntheticPointerDevice) destroy =
        reinterpret_cast<decltype(destroy)>(GetProcAddress(user, "DestroySyntheticPointerDevice"));

    HSYNTHETICPOINTERDEVICE open() const {
        return create && inject && destroy ? create(PT_TOUCH, 1, POINTER_FEEDBACK_DEFAULT) : nullptr;
    }
};
const TouchApi api;

struct Contact {
    HSYNTHETICPOINTERDEVICE device = nullptr;
    POINT last{};
    bool down = false;

    ~Contact() {
        if (device) api.destroy(device);
    }
    bool send(POINTER_FLAGS flags, POINT position) {
        POINTER_TYPE_INFO frame{};
        frame.type = PT_TOUCH;
        auto &info = frame.touchInfo.pointerInfo;
        info.pointerType = PT_TOUCH;
        info.pointerId = 1;
        info.pointerFlags = flags;
        info.ptPixelLocation = position;
        if (!api.inject(device, &frame, 1)) return false;
        last = position;
        down = (flags & POINTER_FLAG_INCONTACT) != 0;
        return true;
    }
    bool cancel() {
        return !down || send(POINTER_FLAG_CANCELED | POINTER_FLAG_UP, last);
    }
};

// Portable-service input can share a worker across connections.
std::mutex lock;
std::unordered_map<int, Contact> contacts;
constexpr auto held = POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT;
}

extern "C" bool meetdesk_touch_supported() {
    auto device = api.open();
    if (!device) return false;
    api.destroy(device);
    return true;
}

// Phase values match MeetDeskTouch.Phase. Cancel also tears down an idle
// device on permission revocation or disconnect.
extern "C" bool meetdesk_touch(int conn, int phase, int x, int y) {
    std::lock_guard<std::mutex> guard(lock);
    auto it = contacts.find(conn);
    if (phase == 4) {
        if (it == contacts.end()) return true;
        bool ok = it->second.cancel();
        contacts.erase(it);
        return ok;
    }
    if (phase < 1 || phase > 3) return false;
    if (phase != 1 && (it == contacts.end() || !it->second.down)) return false;
    auto &contact = contacts[conn];
    POINT point{x, y};
    bool ok = MonitorFromPoint(point, MONITOR_DEFAULTTONULL) != nullptr;
    if (ok && phase == 1) {
        if (!contact.device) contact.device = api.open();
        ok = contact.device && contact.cancel() && contact.send(held | POINTER_FLAG_DOWN, point);
    } else if (ok) {
        // Windows expects an UP at the most recently submitted location.
        if (phase == 3 || contact.last.x != x || contact.last.y != y)
            ok = contact.send(held | POINTER_FLAG_UPDATE, point);
        if (ok && phase == 2) ok = contact.send(POINTER_FLAG_UP, point);
    }
    if (!ok) {
        contact.cancel();
        contacts.erase(conn);
    }
    return ok;
}
