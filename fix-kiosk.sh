#!/bin/bash
# Temporary: turns the bar screen and touches and stops the keyring popup on a running unit (rack-control-surface PR 52).
# Run with: curl -fsSL <this url> | bash   (it uses sudo)
set -e
sudo apt-get install -y wlr-randr
sudo install -d /usr/local/lib/rcs /etc/systemd/system/rcs-kiosk.service.d

sudo tee /usr/local/lib/rcs/rcs-kiosk-setup.sh >/dev/null <<'RCS_EOF'
#!/bin/bash
# Runs as root before the kiosk starts (ExecStartPre=+ in rcs-kiosk.service). Works out how far to
# turn the screen and the touches from /etc/default/rcs-kiosk (rcs-kiosk.conf), then:
#   - writes the screen turn to /run/rcs-kiosk/rotate, which rcs-kiosk.sh applies inside cage
#   - gives touchscreens a libinput calibration matrix through a udev rule in /run, because cage
#     maps touches straight onto the screen and does not turn them with it
# Everything it writes is in /run, so a reboot starts from the settings file again.

set -u

DRM_DIR="${RCS_DRM_DIR:-/sys/class/drm}"
RUN_DIR="${RCS_RUN_DIR:-/run/rcs-kiosk}"
RULE="${RCS_TOUCH_RULE:-/run/udev/rules.d/99-rcs-touch.rules}"

rotate="${RCS_SCREEN_ROTATE:-auto}"
touch="${RCS_TOUCH_ROTATE:-follow}"

if [ "$rotate" = auto ]; then
  # The first connected screen's preferred mode, as the controller reads it (panel/src/screen.ts).
  rotate=0
  for dev in "$DRM_DIR"/card*-*; do
    [ "$(cat "$dev/status" 2>/dev/null)" = connected ] || continue
    mode="$(head -n1 "$dev/modes" 2>/dev/null)"
    if [[ "$mode" =~ ^([0-9]+)x([0-9]+) ]]; then
      if [ "${BASH_REMATCH[2]}" -gt "${BASH_REMATCH[1]}" ]; then rotate=90; fi
      break
    fi
  done
fi
case "$rotate" in
  0|90|180|270) ;;
  *) echo "RCS_SCREEN_ROTATE must be auto, 0, 90, 180 or 270, not \"$rotate\". Not turning the screen."; rotate=0 ;;
esac

case "$touch" in
  follow) touch="$rotate" ;;
  none) touch=0 ;;
  0|90|180|270) ;;
  *) echo "RCS_TOUCH_ROTATE must be follow, none, 0, 90, 180 or 270, not \"$touch\". Leaving touches as they are."; touch=0 ;;
esac

# libinput's matrix maps the touch controller's 0..1 position (u, v) to the screen's (x, y):
# x = a*u + b*v + c, y = d*u + e*v + f. Turning the picture 90 clockwise puts the picture's top left
# at the panel's native top right, so x = v and y = 1 - u.
case "$touch" in
  90) matrix="0 1 0 -1 0 1" ;;
  180) matrix="-1 0 1 0 -1 1" ;;
  270) matrix="0 -1 1 1 0 0" ;;
  *) matrix="" ;;
esac

install -d -m 755 "$RUN_DIR"
echo "$rotate" > "$RUN_DIR/rotate"

if [ -n "$matrix" ]; then
  install -d "$(dirname "$RULE")"
  printf 'SUBSYSTEM=="input", ENV{ID_INPUT_TOUCHSCREEN}=="1", ENV{LIBINPUT_CALIBRATION_MATRIX}="%s"\n' "$matrix" > "$RULE"
else
  rm -f "$RULE"
fi
if [ -z "${RCS_DRM_DIR:-}" ] && command -v udevadm >/dev/null; then
  # libinput reads the matrix when cage opens the touchscreen, so it has to be in place before cage starts.
  udevadm control --reload-rules || true
  udevadm trigger --subsystem-match=input --action=change || true
  udevadm settle --timeout=5 || true
fi

echo "Screen turned ${rotate}, touches turned ${touch}."
RCS_EOF

sudo tee /usr/local/lib/rcs/rcs-kiosk.sh >/dev/null <<'RCS_EOF'
#!/bin/bash
# Runs inside cage as rcs-kiosk (rcs-kiosk.service). Turns the screen as rcs-kiosk-setup.sh worked out,
# then shows the panel in Chromium.

rotate="$(cat /run/rcs-kiosk/rotate 2>/dev/null || echo 0)"
if [ "$rotate" != 0 ]; then
  # The setting is how far the picture turns clockwise. A Wayland output transform counts the other
  # way (on the first unit, --transform 90 showed the bar upside down), so 90 clockwise is transform 270.
  transform=$(( (360 - rotate) % 360 ))
  # cage gives each connected screen an output; wlr-randr lists them, one name at the start of a line.
  for output in $(wlr-randr | awk '/^[^ \t]/ { print $1 }'); do
    wlr-randr --output "$output" --transform "$transform" || echo "Could not turn ${output} by ${rotate}."
  done
fi

# --disable-pinch: a two-finger pinch on the touchscreen must not zoom the panel.
# --password-store=basic: the kiosk saves no passwords, and without it Chromium asks the desktop
# keyring for one, which pops up "the default keyring is locked" on the panel.
exec /usr/bin/chromium --kiosk --disable-pinch --noerrdialogs --disable-infobars --no-first-run \
  --disable-translate --disable-features=Translate,TouchpadOverscrollHistoryNavigation \
  --overscroll-history-navigation=0 --password-store=basic --ozone-platform=wayland \
  --user-data-dir=/home/rcs-kiosk/.chromium http://127.0.0.1:5173/
RCS_EOF

sudo tee /etc/default/rcs-kiosk >/dev/null <<'RCS_EOF'
# Touchscreen settings for the kiosk, read each time it starts. Installed as /etc/default/rcs-kiosk;
# after a change run: sudo systemctl restart rcs-kiosk
#
# How far to turn the picture, clockwise: 0, 90, 180 or 270. auto turns a portrait screen (taller
# than wide, like the 440x1920 bar) by 90 and leaves a landscape one alone. If the panel shows upside
# down, set 270.
RCS_SCREEN_ROTATE=auto

# How touches are turned to match. follow turns them with the picture, which suits a touch controller
# that reports in the panel's native orientation (most do). none leaves them as the controller sends
# them. 0, 90, 180 or 270 turns them by that much, for a controller mounted differently from the panel.
RCS_TOUCH_ROTATE=follow
RCS_EOF

sudo chmod 755 /usr/local/lib/rcs/rcs-kiosk.sh /usr/local/lib/rcs/rcs-kiosk-setup.sh
sudo tee /etc/systemd/system/rcs-kiosk.service.d/rotate.conf >/dev/null <<'RCS_EOF'
[Service]
EnvironmentFile=-/etc/default/rcs-kiosk
ExecStartPre=+/usr/local/lib/rcs/rcs-kiosk-setup.sh
ExecStart=
ExecStart=/usr/bin/cage -s -- /usr/local/lib/rcs/rcs-kiosk.sh
RCS_EOF
sudo systemctl daemon-reload
sudo systemctl restart rcs-kiosk
echo "Done. If the panel is upside down: sudo sed -i s/^RCS_SCREEN_ROTATE=.*/RCS_SCREEN_ROTATE=270/ /etc/default/rcs-kiosk && sudo systemctl restart rcs-kiosk"
