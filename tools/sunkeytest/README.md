# sunkeytest

Fast-and-dirty Rust key logger for Sun Type 5/6/7 USB keyboards (USB vendor
`0430`, e.g. `0430:0005` Fujitsu Component Type 6). It records evdev events and
the raw HID reports side by side so a misbehaving keyboard can be diagnosed
afterwards: dead keys, wrong mappings, stuck or chattering keys, ghosting or
rollover limits, a missing USB interface, broken LEDs.

Reading `/dev/input/event*` and `/dev/hidraw*` needs root on Tower5810 (the
nodes are `root:input` / `root:root` and the user is not in the `input` group),
so run it with `sudo`.

## Usage

List input and hidraw nodes, grouped by USB device (Sun devices marked `*`):

    sudo ./target/release/sunkeytest --list

Run the test on the first Sun (`0430`) keyboard, grabbing it so test keys do
not type into the desktop, and cycling the LEDs once:

    sudo ./target/release/sunkeytest --grab --leds

Options:

| Option | Meaning |
|---|---|
| `--list` | enumerate `/dev/input/event*` and `/dev/hidraw*`: path, kind, bus, vendor:product, USB interface number, USB device, name, phys, uniq |
| `--device PATH` | use this evdev or hidraw node; every node of the same USB device is watched |
| `--vid VID` | vendor to auto-pick, hex (default `0430`) |
| `--grab` | `EVIOCGRAB` the evdev nodes; released on exit, on Ctrl-C or holding Esc for 2 seconds, and on SIGHUP, SIGTERM and SIGINT (the kernel also releases it when the fd closes, e.g. on a crash) |
| `--leds` | turn Num/Caps/Scroll/Compose/Kana on and off once each, log the read-back, then restore the original LED state |
| `-h`, `--help` | help |

Without `--grab` a warning is printed: keys also reach the desktop.

## Output

Every line goes to stdout and to
`~/Documents/sunkeytest-logs/sunkeytest-<vid>:<pid>-<YYYYmmdd-HHMMSS>.log`
(with sudo, the log lands in the home directory of the user who ran sudo,
and new log directories and files are owned by that user). The full path is
printed at start and at exit.

Start header: kernel version, command line, uid, every node of the chosen USB
device with interface numbers, the HID report descriptor(s) in hex,
`lsusb -v -d 0430:` output, and the test plan:

1. Press every key once, left to right, row by row (including the keypad).
2. Hold 6 or more keys together to test rollover/ghosting.
3. Test the Sun extra keys: Stop Again Props Undo Front Copy Open Paste Find
   Cut, Help, mute/volume/power.
4. Ctrl-C to stop and get the summary. With `--grab`, press Ctrl-C (left or right Ctrl) on the tested keyboard, or hold Esc for 2 seconds; the tool reads these from the keyboard itself.

Event line columns: monotonic time in ms, delta since the previous event of
the same key in ms (chatter/bounce shows as deltas under ~10 ms), node,
`MSC_SCAN` value in hex (the HID usage, e.g. `0x00070004` = keyboard page,
usage 0x04 = A), key code number and name, down/up/repeat, keys held now.

Raw reports: `HID[len] xx xx ...`, flagged when the key array contains the
rollover error code `0x01`.

Summary on exit (also written to the log), including SIGHUP, SIGTERM and SIGINT: every key seen with
press/release/repeat counts and its scan values, keys pressed but never
released, chatter (re-presses under 15 ms), max simultaneous keys held, hidraw
report count and rollover-error reports, `SYN_DROPPED` count.

Every log line is flushed immediately, so a force-killed process still leaves its event lines.

## Build

    cd ~/Documents/IndianaDell/tools/sunkeytest
    ../../bin/run-build -- cargo build --release
    ../../bin/run-build -- cargo test
