"""Exercise the dynamically loaded X11 input library on the test Xvfb server."""

import ctypes as ct


def load_xdo():
    errors = []
    # Keep this list in sync with XdoLib::load in libxdo-sys-stub.
    for name in ("libxdo.so.4", "libxdo.so.3", "libxdo.so"):
        try:
            lib = ct.CDLL(name)
            lib.xdo_new.argtypes = [ct.c_char_p]
            lib.xdo_new.restype = ct.c_void_p
            lib.xdo_free.argtypes = [ct.c_void_p]
            lib.xdo_free.restype = None
            lib.xdo_send_keysequence_window.argtypes = [
                ct.c_void_p, ct.c_ulong, ct.c_char_p, ct.c_uint
            ]
            lib.xdo_move_mouse.argtypes = [ct.c_void_p, ct.c_int, ct.c_int, ct.c_int]
            lib.xdo_get_mouse_location.argtypes = [ct.c_void_p] + [ct.POINTER(ct.c_int)] * 3
            return lib
        except OSError as error:
            errors.append(str(error))
        except AttributeError as error:
            raise SystemExit(f"Incompatible X11 input library: {error}") from error
    raise SystemExit("X11 input requires libxdo (loaded at runtime): " + "; ".join(errors))


def main():
    lib = load_xdo()
    context = lib.xdo_new(None)
    if not context:
        raise SystemExit("libxdo could not open the X11 test display")
    try:
        x, y, screen = ct.c_int(), ct.c_int(), ct.c_int()
        for target in [(17, 23), (1191, 638)]:
            if lib.xdo_move_mouse(context, *target, 0):
                raise SystemExit("X11 pointer injection failed")
            if lib.xdo_get_mouse_location(context, ct.byref(x), ct.byref(y), ct.byref(screen)):
                raise SystemExit("X11 pointer query failed")
            if (x.value, y.value) != target:
                raise SystemExit(f"X11 pointer expected {target}, got {(x.value, y.value)}")
    finally:
        lib.xdo_free(context)
    print("X11 pointer round trip passed")


if __name__ == "__main__":
    main()
