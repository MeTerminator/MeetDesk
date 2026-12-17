"""Private Windows desktop for qt_reconnect_input.py. No global SendInput."""

from contextlib import contextmanager
import ctypes as c
from ctypes import wintypes as w
import subprocess
import sys
import time
import uuid


user = c.WinDLL("user32", use_last_error=True)
kernel = c.WinDLL("kernel32", use_last_error=True)
user.CreateDesktopW.restype = user.GetThreadDesktop.restype = w.HANDLE
kernel.GetStdHandle.restype = w.HANDLE


def require(result):
    if not result:
        raise c.WinError(c.get_last_error())
    return result


@contextmanager
def private_desktop():
    name = "MeetDesk-test-" + uuid.uuid4().hex
    old = w.HANDLE(require(user.GetThreadDesktop(kernel.GetCurrentThreadId())))
    desktop = w.HANDLE(require(user.CreateDesktopW(name, None, None, 0, 0x1ff, None)))
    try:
        require(user.SetThreadDesktop(desktop))
        user.SetThreadDpiAwarenessContext(c.c_void_p(-4))
        yield name
    finally:
        require(user.SetThreadDesktop(old))
        require(user.CloseDesktop(desktop))


def inputs(pid):
    thread = kernel.GetCurrentThreadId()
    desktop = w.HANDLE(require(user.GetThreadDesktop(thread)))
    windows = []
    ctrl = False
    target = None

    @c.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
    def collect(hwnd, _):
        owner = w.DWORD()
        tid = user.GetWindowThreadProcessId(hwnd, c.byref(owner))
        rect = w.RECT()
        if owner.value == pid and user.IsWindowVisible(hwnd) and user.GetClientRect(hwnd, c.byref(rect)):
            if rect.right > 400 and rect.bottom > 300:
                windows.append((w.HWND(hwnd), tid, rect.right // 2, rect.bottom // 2))
        return True

    def post(message, value, data):
        require(user.PostMessageW(window, message, value, data))
        time.sleep(0.1)

    def focus():
        nonlocal window, target, position
        require(user.EnumDesktopWindows(desktop, collect, 0))
        if len(windows) != 1:
            raise RuntimeError(f"Expected one viewer on private desktop, got {len(windows)}")
        window, tid, x, y = windows[0]
        require(user.AttachThreadInput(thread, tid, True))
        target = tid
        user.SetFocus(window)
        post(6, 1, 0)  # WM_ACTIVATE
        post(7, 0, 0)  # WM_SETFOCUS
        position = (x, y)

    def key(name, down):
        nonlocal ctrl
        vk, scan = {"ctrl": (17, 0x1d), "backspace": (8, 0x0e)}[name]
        if name == "ctrl":
            # Qt queries the input queue, so MK_CONTROL on its own is insufficient.
            state = (c.c_ubyte * 256)()
            state[17] = state[162] = 128 if down else 0
            require(user.SetKeyboardState(state))
            ctrl = down
        post(0x100 if down else 0x101, vk, (scan << 16) | (1 if down else 0xc0000001))

    def click(button):
        flags = 8 if ctrl else 0
        x, y = position
        if button == 1:
            post(0x201, flags | 1, (y << 16) | x)
            post(0x202, flags, (y << 16) | x)
        else:
            point = w.POINT(x, y)
            require(user.ClientToScreen(window, c.byref(point)))
            delta = 120 if button == 4 else -120
            post(0x20a, (delta << 16) | flags, (point.y << 16) | (point.x & 65535))

    def close():
        if target is not None:
            require(user.AttachThreadInput(thread, target, False))

    window = position = None
    return focus, key, click, close


# Python's subprocess.STARTUPINFO omits lpDesktop. Launch the viewer with
# an explicit desktop name, inheriting the helper's protocol pipes.
class StartupInfo(c.Structure):
    _fields_ = [
        ("size", w.DWORD), ("reserved", w.LPWSTR), ("desktop", w.LPWSTR), ("title", w.LPWSTR),
        ("geometry", w.DWORD * 7), ("flags", w.DWORD), ("show", w.WORD),
        ("reserved_size", w.WORD), ("reserved_data", c.c_void_p),
        ("stdin", w.HANDLE), ("stdout", w.HANDLE), ("stderr", w.HANDLE),
    ]


class ProcessInfo(c.Structure):
    _fields_ = [("process", w.HANDLE), ("thread", w.HANDLE), ("pid", w.DWORD), ("tid", w.DWORD)]


if __name__ == "__main__":
    info = StartupInfo()
    info.size = c.sizeof(info)
    info.desktop = sys.argv[1]
    info.flags = 0x100  # STARTF_USESTDHANDLES
    info.stdin, info.stdout, info.stderr = (kernel.GetStdHandle(i) for i in (-10, -11, -12))
    child = ProcessInfo()
    command = c.create_unicode_buffer(subprocess.list2cmdline(sys.argv[2:]))
    require(kernel.CreateProcessW(None, command, None, None, True, 0, None, None,
                                  c.byref(info), c.byref(child)))
    print(child.pid, flush=True)
    handle = w.HANDLE(child.process)
    if kernel.WaitForSingleObject(handle, 20000) != 0:
        kernel.TerminateProcess(handle, 1)
        raise TimeoutError("Viewer did not exit")
    code = w.DWORD()
    require(kernel.GetExitCodeProcess(handle, c.byref(code)))
    sys.exit(code.value)
