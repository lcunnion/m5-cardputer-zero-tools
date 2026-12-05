#!/bin/sh
set -eu

cd "$(dirname "$0")"
[ "$(id -u)" = 1000 ] || {
    echo "Run as the main CardputerZero user, without sudo." >&2
    exit 1
}
test -r ./sessionmode
test -r /boot/firmware/config.txt
test -r /usr/share/keymaps/tca8418_keypad_m5stack_keymap.map
/usr/bin/python3 -I ./sessionmode --status

stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT

cat > "$stage/sessionmode-terminal.service" <<'EOF'
[Unit]
Description=CardputerZero framebuffer login
RequiresMountsFor=/boot/firmware
After=fb_load.service console-setup.service systemd-user-sessions.service
StartLimitIntervalSec=30s
StartLimitBurst=3

[Service]
Type=simple
ExecCondition=/usr/local/bin/sessionmode --allow-terminal
ExecStartPre=/usr/bin/timeout 30 /bin/sh -c 'until test -c /dev/fb_lcd; do sleep 1; done'
ExecStartPre=/usr/bin/loadkeys -C /dev/tty0 /usr/share/keymaps/tca8418_keypad_m5stack_keymap.map
ExecStartPre=/bin/sh -c 'test -e /run/sessionmode-idle/brightness || exec /usr/bin/chvt 8'
Environment=FRAMEBUFFER=/dev/fb_lcd
Environment=HOME=/root
TTYPath=/dev/tty8
StandardInput=tty
StandardOutput=tty
StandardError=journal
ExecStart=/usr/bin/fbterm "--font-names=DejaVu Sans Mono" --font-size=12 -- /bin/sh -mc 'trap "" HUP; /bin/login; exit'
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

cat > "$stage/90-sessionmode.conf" <<'EOF'
[Service]
ExecCondition=/usr/local/bin/sessionmode --allow-launcher
EOF

cat > "$stage/90-sessionmode-splash.conf" <<'EOF'
[Unit]
RequiresMountsFor=/boot/firmware

[Service]
ExecCondition=/bin/sh -c 'if test -r /run/sessionmode-boot-mode; then ! grep -Fxq terminal /run/sessionmode-boot-mode; else ! grep -Fxq "# sessionmode managed terminal" /boot/firmware/config.txt; fi'
EOF

cat > "$stage/sessionmode-idle.service" <<'EOF'
[Unit]
Description=CardputerZero terminal screen sleep and wake
After=sessionmode-terminal.service
RequiresMountsFor=/boot/firmware

[Service]
ExecCondition=/usr/local/bin/sessionmode --allow-terminal
RuntimeDirectory=sessionmode-idle
ExecStart=/usr/local/libexec/sessionmode-idle
ExecStopPost=/usr/local/libexec/sessionmode-idle --restore
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

cat > "$stage/sessionmode-idle" <<'PYTHON'
#!/usr/bin/python3 -I
import array
from contextlib import closing
import fcntl
from pathlib import Path
import select
import subprocess
import sys
import time

from evdev import InputDevice, ecodes, list_devices
from PIL import Image, ImageDraw, ImageFont

ACTIVE = Path("/sys/class/tty/tty0/active")
BRIGHT = Path("/sys/class/backlight/backlight/brightness")
SAVED = Path("/run/sessionmode-idle/brightness")
LCD = Path("/dev/fb_lcd")


def switch(vt):
    subprocess.run(["/usr/bin/chvt", str(vt)], check=True, timeout=5)


def restore():
    if SAVED.exists():
        try:
            if ACTIVE.read_text().strip() == "tty9":
                switch(8)
        finally:
            BRIGHT.write_text(SAVED.read_text())
        SAVED.unlink()


def draw_prompt():
    with LCD.open("r+b", buffering=0) as fb:
        # fb_var_screeninfo begins with geometry, offsets, and pixel depth.
        info = array.array("I", [0]) * 40
        fcntl.ioctl(fb, 0x4600, info, True)
        width, height, _, _, x, y, bits = info[:7]
        if bits not in (16, 24, 32):
            raise ValueError(f"Unsupported LCD depth: {bits}")

        stride_file = Path("/sys/class/graphics") / LCD.resolve().name / "stride"
        stride = int(stride_file.read_text())
        mask = Image.new("1", (width, height))
        font = ImageFont.truetype(
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", 16
        )
        ImageDraw.Draw(mask).text(
            (width // 2, height // 2), "press enter",
            font=font, fill=1, anchor="mm",
        )

        # Pure black and white use identical component bytes at these depths.
        gray = mask.convert("L")
        channels = {16: "LA", 24: "RGB", 32: "RGBA"}[bits]
        pixels = Image.merge(channels, [gray] * (bits // 8)).tobytes()
        rowbytes = width * (bits // 8)
        for row in range(height):
            fb.seek((y + row) * stride + x * (bits // 8))
            fb.write(pixels[row * rowbytes:(row + 1) * rowbytes])


def keyboard():
    for path in list_devices():
        dev = InputDevice(path)
        if "tca8418" in dev.name.lower():
            return dev
        dev.close()
    raise RuntimeError("Cardputer keyboard not available")


def monitor(dev):
    state = "awake"
    deadline = time.monotonic() + 60
    while True:
        timeout = None if deadline is None else max(0, deadline - time.monotonic())
        ready, _, _ = select.select([dev], [], [], timeout)
        now = time.monotonic()

        if deadline is not None and now >= deadline:
            if state == "prompt":
                BRIGHT.write_text("0")
                state, deadline = "asleep", None
            elif state == "awake":
                if ready or ACTIVE.read_text().strip() != "tty8" or dev.active_keys():
                    deadline = now + 60
                else:
                    dev.grab()
                    if dev.active_keys():
                        dev.ungrab()
                        deadline = now + 60
                        continue
                    SAVED.write_text(BRIGHT.read_text())
                    BRIGHT.write_text("0")
                    switch(9)
                    state, deadline = "asleep", None

        if not ready:
            continue

        for event in dev.read():
            if event.type != ecodes.EV_KEY:
                continue

            if state == "awake":
                deadline = time.monotonic() + 60

            elif state == "asleep" and event.code == ecodes.KEY_TAB and event.value == 1:
                draw_prompt()
                BRIGHT.write_text(SAVED.read_text())
                state, deadline = "prompt", time.monotonic() + 5

            elif (state == "prompt" and time.monotonic() < deadline
                  and event.code in (ecodes.KEY_ENTER, ecodes.KEY_KPENTER)
                  and event.value == 1):
                restore()
                state, deadline = "releasing", None

        # Keep the wake key out of the shell, including repeats if held.
        if state == "releasing" and not dev.active_keys():
            dev.ungrab()
            state, deadline = "awake", time.monotonic() + 60


if __name__ == "__main__":
    if sys.argv[1:] == ["--restore"]:
        restore()
    else:
        with closing(keyboard()) as device:
            monitor(device)
PYTHON

cat > "$stage/sessionmode.1" <<'EOF'
.TH SESSIONMODE 1
.SH NAME
sessionmode \- choose the CardputerZero boot interface
.SH SYNOPSIS
.B sessionmode
.RB { desktop | headless | terminal }
.RB [ \-r ]
.br
.B sessionmode \-\-status
.SH DESCRIPTION
Desktop enables APPLaunch and restores the original firmware memory settings.
Headless suppresses the launcher. Terminal starts a local login on tty8 using
fbterm, the internal LCD, and the factory keyboard map. Logging out returns
to the login prompt. The vendor splash service skips terminal boots.
Headless and terminal request 16 MiB of GPU firmware RAM.
.PP
In terminal mode, 60 seconds without built-in keyboard activity turns off
the backlight. Tab shows "press enter" for five seconds. Enter during
that interval returns to the session. Other keys leave the screen asleep.
.SH OPTIONS
.TP
.B \-r
Reboot immediately after saving the mode.
.TP
.B \-\-status
Show the configured mode for the next boot.
.SH FILES
.I /boot/firmware/config.txt
contains a managed block at the end in terminal and headless modes.
Place other edits above that block.
EOF

sudo apt-get install -y fbterm kbd fonts-dejavu-core python3-evdev python3-pil

unit=/etc/systemd/system/sessionmode-terminal.service
old="$unit.d/direct-vt.conf"

sudo install -D -o root -g root -m 0755 ./sessionmode /usr/local/bin/sessionmode
sudo install -D -o root -g root -m 0644 "$stage/sessionmode-terminal.service" "$unit"
sudo install -D -o root -g root -m 0644 "$stage/90-sessionmode.conf" \
    /etc/systemd/user/APPLaunch.service.d/90-sessionmode.conf
sudo install -D -o root -g root -m 0644 "$stage/90-sessionmode-splash.conf" \
    /etc/systemd/system/fb_load.service.d/90-sessionmode.conf
sudo install -D -o root -g root -m 0644 "$stage/sessionmode.1" \
    /usr/local/share/man/man1/sessionmode.1
sudo install -D -o root -g root -m 0755 "$stage/sessionmode-idle" \
    /usr/local/libexec/sessionmode-idle
sudo install -D -o root -g root -m 0644 "$stage/sessionmode-idle.service" \
    /etc/systemd/system/sessionmode-idle.service

if sudo test -f "$old"; then
    sudo mv --backup=numbered -- "$old" "$old.pre-consolidation"
fi

sudo systemctl daemon-reload
systemctl --user daemon-reload
sudo systemctl enable sessionmode-terminal.service sessionmode-idle.service
sudo systemctl restart sessionmode-idle.service
echo "Installed. Select a boot mode with sessionmode."
