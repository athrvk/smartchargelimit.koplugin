#!/bin/sh
# shellcheck disable=SC3023,SC2010,SC2012,SC2086  # test-only: fd 17, ls of /proc, WDSH may be "busybox ash"
# PC test of the crash watchdog shell (fake sysfs, a KOReader pid that is gone).
# Run:  cd tests && sh test_watchdog.sh
set -u
WDSH=${WDSH:-sh}   # the shell that runs the watchdog (the Kindle: busybox ash)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
luajit -e 'package.path="../?.lua;"..package.path; io.write(require("smartcharge_hw").WATCHDOG_SH)' > "$W/wd.sh"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }

# setup STATE CDEV_STATE THERMAL_LIMIT
setup() {
	rm -rf "$W/sys" "$W/state"
	mkdir -p "$W/sys/sys/class/power_supply/bd71827_bat" "$W/sys/sys/class/power_supply/Wireless" \
		"$W/sys/sys/class/thermal/cooling_device49" "$W/sys/sys/class/thermal/cooling_device3"
	echo 0 > "$W/sys/sys/class/power_supply/bd71827_bat/charging"
	echo 0 > "$W/sys/sys/class/power_supply/Wireless/input_current_limit"
	echo "$3" > "$W/sys/sys/class/power_supply/bd71827_bat/thermal_input_power_limit"
	echo other > "$W/sys/sys/class/thermal/cooling_device3/type"
	echo 0 > "$W/sys/sys/class/thermal/cooling_device3/cur_state"
	echo bd71827_cooling_dev > "$W/sys/sys/class/thermal/cooling_device49/type"
	echo "$2" > "$W/sys/sys/class/thermal/cooling_device49/cur_state"
	# shellcheck disable=SC2086  # split on purpose: one key per line
	[ -n "$1" ] && printf '%s\n' $1 > "$W/state"
}
run() {
	$WDSH "$W/wd.sh" 999999 "$W/state" "$W/wd.pid" "$W/sys"
	CHG=$(cat "$W/sys/sys/class/power_supply/bd71827_bat/charging")
	WPC=$(cat "$W/sys/sys/class/power_supply/Wireless/input_current_limit")
	ST=$([ -f "$W/state" ] && echo kept || echo gone)
}

setup "chg=1" 1 0; run
check "USB pause: battery on" "$CHG" 1; check "USB pause: receiver untouched" "$WPC" 0; check "USB: state gone" "$ST" gone
setup "chg=1" 0 0; run
check "battery thermal cut: left off" "$CHG" 0
setup "wpc=1 tlnz=1" 1 1500; run
check "Qi: receiver on" "$WPC" 1; check "Qi: battery untouched" "$CHG" 0
setup "wpc=1 tlnz=1" 1 0; run
check "Qi thermal cut: receiver left off" "$WPC" 0
setup "wpc=1" 1 0; run
check "Qi limit 0 without tlnz: receiver on" "$WPC" 1
setup "chg=1 wpc=1" 1 5; run
check "both: battery on" "$CHG" 1; check "both: receiver on" "$WPC" 1
setup "" 1 0; run
check "no state file: nothing" "$CHG$WPC" 00
check "pid file removed" "$([ -f "$W/wd.pid" ] && echo kept || echo gone)" gone

# It must not keep KOReader's fds (touch device, another plugin's FIFO) open.
setup "chg=1" 1 0
sleep 3 & KOPID=$!
$WDSH "$W/wd.sh" "$KOPID" "$W/state" "$W/wd.pid" "$W/sys" 9</dev/zero 17</dev/zero &
WDPID=$!
sleep 1
FDS=$(ls /proc/$WDPID/fd 2>/dev/null | tr '\n' ' ')
check "inherited fds closed (left: $FDS)" "$(ls /proc/$WDPID/fd 2>/dev/null | grep -cxE '9|17')" 0
check "watchdog still waiting" "$(kill -0 $WDPID 2>/dev/null && echo yes)" yes
wait "$WDPID"
check "then restored once KOReader is gone" "$(cat "$W/sys/sys/class/power_supply/bd71827_bat/charging")" 1

# Same, started through a symlinked folder (on the Kindle /tmp -> /var/tmp):
# it must still find and keep its own script fd, and keep working.
setup "chg=1" 1 0
ln -s "$W" "$W/link"
sleep 3 & KOPID=$!
$WDSH "$W/link/wd.sh" "$KOPID" "$W/state" "$W/wd.pid" "$W/sys" 9</dev/zero &
WDPID=$!
sleep 1
check "via a link: inherited fd closed" "$(ls /proc/$WDPID/fd 2>/dev/null | grep -cx '9')" 0
check "via a link: still waiting" "$(kill -0 $WDPID 2>/dev/null && echo yes)" yes
wait "$WDPID"
check "via a link: restored" "$(cat "$W/sys/sys/class/power_supply/bd71827_bat/charging")" 1

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
