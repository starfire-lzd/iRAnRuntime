#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

: "${ANDROID_SERIAL:?Set ANDROID_SERIAL to the target device}"
if [[ $# != 0 ]]; then
    echo "usage: ANDROID_SERIAL=SERIAL [IKERNEL_TEST_BINARY=NAME] $0" >&2
    exit 2
fi

repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
remote=/data/local/tmp/iosruntime-ikernel
kernel=${IKERNEL_TEST_BINARY:-ikernel}
if [[ ! $kernel =~ ^ikernel[-A-Za-z0-9_]*$ ]]; then
    echo "IKERNEL_TEST_BINARY must name a binary in $remote." >&2
    exit 2
fi
out="$repo/build/ikernel-validation"
manager=/usr/local/bin/runtime-manager-test
xpc=/usr/local/bin/runtime-xpc-test
persona=/usr/local/bin/runtime-persona-test
service=dev.iosruntime.runtime-xpc.echo

device() { adb -s "$ANDROID_SERIAL" shell -T "$@"; }

device "test -x '$remote/$kernel' && test -f '$remote/root/usr/lib/dyld'" || {
    echo "Prepare the shell root with tools/ikernel/deploy-root.sh before running the tests." >&2
    exit 1
}

"$repo/guest/runtime-manager/build.sh" "$out/runtime-manager-test"
"$repo/guest/runtime-xpc/build.sh" "$out/runtime-xpc-test"

xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -O2 -Wall -Wextra -Werror \
    "$repo/tests/ikernel/runtime-persona.c" -o "$out/runtime-persona-test"
codesign --force --sign - "$out/runtime-persona-test"

device "mkdir -p '$remote/root/usr/local/bin' '$remote/xpc-test'"
device "cat > '$remote/root$manager' && chmod 755 '$remote/root$manager'" < "$out/runtime-manager-test"
device "cat > '$remote/root$xpc' && chmod 755 '$remote/root$xpc'" < "$out/runtime-xpc-test"

device "cat > '$remote/root$persona' && chmod 755 '$remote/root$persona'" < "$out/runtime-persona-test"

scratch=$(device "mktemp -d '$remote/xpc-test/suite.XXXXXXXX'")
run_case() {
    local mode=$1 expected=$2
    shift 2
    local log="$out/runtime-$mode.log"
    device "mkdir -p '$scratch/$mode'"
    if ! device "cd '$remote' && './$kernel' --root '$remote/root' --scratch '$scratch/$mode' --panel-port 0 $*" >"$log" 2>&1; then
        tail -n 35 "$log" >&2
        echo "$mode returned a nonzero exit status. See $log" >&2
        return 1
    fi
    if ! grep -E "^(\[pid [0-9]+ fd 1\] )?$expected$" "$log"; then
        echo "$mode exited successfully without its PASS record. See $log" >&2
        return 1
    fi
}

rbx=/usr/local/bin/runtime-board-xpc
"$repo/guest/runtime-board/build.sh" "$out/runtime-board-xpc"
device "cat > '$remote/root$rbx' && chmod 755 '$remote/root$rbx'" < "$out/runtime-board-xpc"
run_case board-xpc 'PASS RuntimeBoard native client pid=[0-9]+' \
    "--pid 1 --log trap --only runtime-manager-test,runtime-board-xpc $manager --provider-no-args com.apple.runningboard $rbx --app $rbx --client"

board=/usr/local/bin/runtime-board-test
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -O2 -Wall -Wextra -Werror \
    "$repo/tests/ikernel/runtime-board.c" -o "$out/runtime-board-test"
codesign --force --sign - "$out/runtime-board-test"
device "cat > '$remote/root$board' && chmod 755 '$remote/root$board'" < "$out/runtime-board-test"
run_case board 'PASS runtime board lifecycle' \
    "--pid 1 --log trap --only runtime-manager-test,runtime-board-test $manager --provider dev.iosruntime.scene-host $board --app $board"

run_case manager 'RuntimeManager --self-test: PASS' "$manager --self-test"
run_case endpoint 'PASS endpoint parent=[0-9]+ child=[0-9]+' "$xpc endpoint"
run_case named 'PASS named parent=[0-9]+ child=[0-9]+' \
    "--pid 1 --log trap --only runtime-manager-test,runtime-xpc-test $manager --service $service --app $xpc named $service"
run_case restart 'PASS restart first=[0-9]+ second=[0-9]+' \
    "--pid 1 --log trap --only runtime-manager-test,runtime-xpc-test $manager --provider $service $xpc --app $xpc restart $service"
run_case concurrent 'PASS concurrent provider=[0-9]+ clients=[0-9]+,[0-9]+' \
    "--pid 1 --log trap --only runtime-manager-test,runtime-xpc-test $manager --provider $service $xpc --app $xpc concurrent $service"
if [[ $(grep -Ec '^\[pid [0-9]+ fd 2\] listener pid=[0-9]+ activating ' "$out/runtime-concurrent.log") != 1 ]]; then
    echo "Expected one provider activation. See $out/runtime-concurrent.log" >&2
    exit 1
fi

run_case persona 'PASS persona mobile=[0-9]+ system=[0-9]+ restarted=[0-9]+' \
    "--pid 1 $manager --provider dev.iosruntime.persona.mobile $persona --provider-persona 1000 501 501 \
    --provider dev.iosruntime.persona.system $persona --provider-persona 1001 0 0 --app $persona --verify"

run_case app-persona 'PASS mobile app uid=501 gid=501 manager uid=0 provider pid=[0-9]+ uid=0 gid=0' \
    "--pid 1 $manager --provider dev.iosruntime.persona.mobile $persona --provider-persona 1000 501 501 \
    --provider dev.iosruntime.persona.system $persona --app-persona mobile --app $persona --verify-mobile"

run_case reset-at-close 'PASS reset-at-close provider=[0-9]+' \
    "--pid 1 $manager --provider dev.iosruntime.reset-at-close $persona --reset-at-close --app $persona --verify-reset"
grep -Eq '^(\[pid [0-9]+ fd 1\] )?PASS large bootstrap request$' "$out/runtime-reset-at-close.log"

if device "test -x '$remote/root/usr/sbin/notifyd'"; then
    notify=/usr/local/bin/runtime-notify-test
    xcrun --sdk iphoneos clang -arch arm64e -miphoneos-version-min=17.0 -fblocks \
        -Wall -Wextra -Werror -O2 "$repo/tests/ikernel/runtime-notify.c" -o "$out/runtime-notify-test"
    codesign --force --sign - "$out/runtime-notify-test"
    device "cat > '$remote/root$notify' && chmod 755 '$remote/root$notify'" < "$out/runtime-notify-test"
    run_case notify 'PASS notify observer=[0-9]+ poster=[0-9]+' \
        "--pid 1 --log trap --only runtime-manager-test,runtime-notify-test,notifyd $manager --provider-no-args com.apple.system.notification_center /usr/sbin/notifyd --app $notify"
else
    printf '%s\n' "Native notification test skipped because the shell root has no /usr/sbin/notifyd."
fi
