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
ExecStartPre=/usr/bin/chvt 8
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

sudo apt-get install -y fbterm kbd fonts-dejavu-core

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

if sudo test -f "$old"; then
    sudo mv --backup=numbered -- "$old" "$old.pre-consolidation"
fi

sudo systemctl daemon-reload
systemctl --user daemon-reload
sudo systemctl enable sessionmode-terminal.service
echo "Installed. Select a boot mode with sessionmode."
