#!/bin/bash
set -eu
cd "$(dirname "$0")/../../.."
: "${ANDROID_SERIAL:?}" "${IOSRUNTIME_DEVICE_ROOT:?}"
start() { adb shell am start -W -n dev.iosruntime.networkprobe/dev.iosruntime.ikernel.Probe --ei wifi-tcp-port "$IOSRUNTIME_WIFI_PORT" --ez publish "${publish:-false}" --es peer "${IOSRUNTIME_NETWORK_ECHO:-none}"; }
export IOSRUNTIME_WIFI_PORT=48961 IKERNEL="$PWD/app/build/ikernel/ikernel"
if [[ ${1:-} == join || ${1:-} == hold ]]; then
    if [[ $1 == hold ]]; then export IOSRUNTIME_NETWORK_HOLD=1; fi
    unset IOSRUNTIME_NETWORK_ECHO IOSRUNTIME_NETWORK_CYCLE IOSRUNTIME_KEEP_DEVICE_ROOT
    read -r -p 'WPA2 SSID: ' name
    IFS= read -rs -p 'WPA2 passphrase: ' pass
    echo
    adb shell am force-stop dev.iosruntime.networkprobe
    trap 'adb shell am force-stop dev.iosruntime.networkprobe' EXIT
    start
    IOSRUNTIME_NETWORK_CONTROL=1 IOSRUNTIME_TEST_SECONDS=140 \
        guest/runtime-render/test-backboard.sh --network 3< <(printf '%s\n%s\n' "$name" "$pass")
    exit
fi
: "${IOSRUNTIME_NETWORK_ECHO:?}"
publish=true
export IOSRUNTIME_NETWORK_CYCLE=1 IOSRUNTIME_TEST_SECONDS=42
peer=$(adb shell ip -o -4 addr show wlan0 | awk '{split($4,a,"/");print a[1];exit}')
: "${peer:?No IPv4 address on wlan0}"
output=$(mktemp "$PWD/build/network-cycle.XXXXXX")
echo "Network test log: $output"
python3 tests/ikernel/android-network/echo.py "$IOSRUNTIME_NETWORK_ECHO" "$peer" >"$output.multicast" &
echo_pid=$!
# Publish during the browse rather than relying on a pre-existing NSD cache.
(
    for i in {1..240}; do
        if [[ -s "$output.multicast" ]]; then break; fi
        sleep 0.25
    done
    sleep 1
    exec dns-sd -R RuntimeProbe _rtprobe._tcp local 45938
) >/dev/null 2>&1 &
dns_pid=$!
cleanup() {
    kill "$dns_pid" 2>/dev/null || true
    kill "$echo_pid" 2>/dev/null || true
    wait "$echo_pid" 2>/dev/null || true
    adb shell am force-stop dev.iosruntime.networkprobe || true
}
trap cleanup EXIT
adb shell am force-stop dev.iosruntime.networkprobe
start
guest/runtime-render/test-backboard.sh --network >"$output" 2>&1 & test_pid=$!
wait_state() {
    for i in {1..100}; do
        if ! kill -0 "$test_pid" 2>/dev/null; then tail -6 "$output"; return 1; fi
        root=$(awk '/^Device root: / {print $3}' "$output")
        if [[ -n $root ]] && adb shell "grep -q 'NetworkProbe $1' '$root/guest.log' 2>/dev/null"; then echo "$1"; return; fi
        sleep 0.5
    done
    return 1
}
wait_state online
adb shell am force-stop dev.iosruntime.networkprobe
wait_state withdrawn
start
wait "$test_pid"
log=$(sed -n 's/^Logs: //p' "$output")/guest.log
grep -aE 'NetworkProbe (child|parent|browse|echo|withdrawn|restored|reverse_multicast)' "$log"
cat "$output.multicast"
if [[ ${1:-} == mdns ]]; then
    grep -aq 'NetworkProbe browse=1 resolve=1 error=0 service=RuntimeProbe' "$log"
    grep -aq reverse_multicast=1 "$log"
    grep -q mac_multicast=1 "$output.multicast"
fi
if [[ ${1:-} == raw-mdns ]]; then grep -aq 'NetworkProbe parent=.* mdns=1' "$log"; fi
