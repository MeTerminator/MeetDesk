"""On a disposable KDE test desktop, replace both selections and check a remote paste.

Run alongside linux_wheel_probe --check-text. After 'ready', send one round of
the documented Unicode sample from the controller. Requires wl-clipboard.
"""

import argparse
import subprocess
import time


def selection(primary, value=None):
    args = ["--primary"] if primary else []
    if value is None:
        return subprocess.check_output(["wl-paste", "--no-newline", *args], timeout=3)
    subprocess.run(["wl-copy", *args], input=value, check=True, timeout=3,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--copy-during-restore", choices=["clipboard", "primary"])
    args = parser.parse_args()
    expected = [b"MeetDesk clipboard", b"MeetDesk primary"]
    for index, value in enumerate(expected):
        selection(index, value)
    time.sleep(0.15)
    if [selection(i) for i in range(2)] != expected:
        raise SystemExit("Could not initialize independent selections")
    print("ready", flush=True)
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        if all(selection(i) == "🚀".encode() for i in range(2)):
            break
        time.sleep(0.05)
    else:
        raise SystemExit("Did not observe the final paste")
    if args.copy_during_restore:
        # Let the editor process Shift+Insert, then change just one selection.
        time.sleep(0.2)
        index = int(args.copy_during_restore == "primary")
        expected[index] = b"New local copy"
        selection(index, expected[index])
    time.sleep(1.2)
    for index, name in enumerate(("clipboard", "primary")):
        if selection(index) != expected[index]:
            raise SystemExit(f"Unexpected {name} contents after paste")
    print("Both Wayland text selections passed")


if __name__ == "__main__":
    main()
