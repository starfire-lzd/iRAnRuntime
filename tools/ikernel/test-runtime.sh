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
manager=/usr/local/bin/runtime-manager
xpc=/usr/local/bin/runtime-xpc-test
persona=/usr/local/bin/runtime-persona-test
service=dev.iosruntime.runtime-xpc.echo

device() { adb -s "$ANDROID_SERIAL" shell -T "$@"; }

device "test -x '$remote/$kernel' && test -f '$remote/root/usr/lib/dyld'" || {
    echo "Prepare the shell root with tools/ikernel/deploy-root.sh before running the tests." >&2
    exit 1
}

(cd "$repo" && ./gradlew :app:buildRuntimeManager :app:buildRuntimeServices)
cp -p "$repo/app/build/generated/guest/assets/RuntimeManager" "$out/runtime-manager-test"
cp -p "$repo/app/build/generated/guest/assets/RuntimeServices" "$out/runtime-services"
"$repo/guest/runtime-xpc/build.sh" "$out/runtime-xpc-test"

xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -O2 -Wall -Wextra -Werror \
    "$repo/tests/ikernel/runtime-persona.c" -o "$out/runtime-persona-test"
codesign --force --sign - "$out/runtime-persona-test"

device "mkdir -p '$remote/root/usr/local/bin' '$remote/xpc-test'"
device "cat > '$remote/root$manager' && chmod 755 '$remote/root$manager'" < "$out/runtime-manager-test"
device "cat > '$remote/root/usr/local/bin/runtime-services' && chmod 755 '$remote/root/usr/local/bin/runtime-services'" < "$out/runtime-services"
device "cat > '$remote/root$xpc' && chmod 755 '$remote/root$xpc'" < "$out/runtime-xpc-test"

device "cat > '$remote/root$persona' && chmod 755 '$remote/root$persona'" < "$out/runtime-persona-test"

providers_path=$remote/root/usr/local/share/runtime/providers.plist
mkdir -p "$out"
original_providers=
if device "test -f '$providers_path'"; then
    original_providers="$out/runtime-providers-original.plist"
    adb -s "$ANDROID_SERIAL" exec-out cat "$providers_path" > "$original_providers"
fi
restore_providers() {
    if [[ -n $original_providers ]]; then
        device "cat > '$providers_path'" < "$original_providers"
    else
        device "rm -f '$providers_path'"
    fi
}
trap restore_providers EXIT
prepare_providers() {
    local mode=$1
    python3 - "$repo/guest/runtime-manager/providers.plist" "$out/runtime-providers.plist" "$mode" <<'PYPROVIDERS'
from pathlib import Path
import plistlib, sys
providers = plistlib.loads(Path(sys.argv[1]).read_bytes())
mode = sys.argv[3]
jobs = []
def provider(name, executable, persona=None, reset=False, register=False):
    job = {'Label': name, 'MachServices': {name: {'ResetAtClose': True} if reset else True}}
    if register: job['RuntimeRegisterOnly'] = True
    else: job.update(Program=executable, ProgramArguments=[executable, name])
    if persona: job['RuntimePersona'] = persona
    jobs.append(job)
if mode == 'board':
    provider('dev.iosruntime.scene-host', '/usr/local/bin/runtime-board-test')
elif mode == 'named':
    provider('dev.iosruntime.runtime-xpc.echo', None, register=True)
elif mode in ('restart', 'concurrent'):
    provider('dev.iosruntime.runtime-xpc.echo', '/usr/local/bin/runtime-xpc-test')
elif mode in ('persona', 'app-persona'):
    provider('dev.iosruntime.persona.mobile', '/usr/local/bin/runtime-persona-test', [1000,501,501])
    provider('dev.iosruntime.persona.system', '/usr/local/bin/runtime-persona-test', [1001,0,0])
elif mode == 'reset-at-close':
    provider('dev.iosruntime.reset-at-close', '/usr/local/bin/runtime-persona-test', reset=True)
names = {name for job in jobs for name in job['MachServices']}
providers['Providers'] = [job for job in providers['Providers'] if not names.intersection(job.get('MachServices', {}))] + jobs
Path(sys.argv[2]).write_bytes(plistlib.dumps(providers))
PYPROVIDERS
    device "mkdir -p '$remote/root/usr/local/share/runtime'; cat > '$providers_path'" < "$out/runtime-providers.plist"
}

scratch=$(device "mktemp -d '$remote/xpc-test/suite.XXXXXXXX'")
run_case() {
    local mode=$1 expected=$2
    shift 2
    local log="$out/runtime-$mode.log"
    prepare_providers "$mode"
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
"$repo/guest/runtime-services/board/build.sh" "$out/runtime-board-xpc"
device "cat > '$remote/root$rbx' && chmod 755 '$remote/root$rbx'" < "$out/runtime-board-xpc"
run_case board-xpc 'PASS RuntimeBoard native client pid=[0-9]+' \
    "--pid 1 --log trap --only runtime-manager,runtime-services,runtime-board-xpc $manager --probe-exec $rbx --client"

board=/usr/local/bin/runtime-board-test
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -O2 -Wall -Wextra -Werror \
    "$repo/tests/ikernel/runtime-board.c" -o "$out/runtime-board-test"
codesign --force --sign - "$out/runtime-board-test"
device "cat > '$remote/root$board' && chmod 755 '$remote/root$board'" < "$out/runtime-board-test"
run_case board 'PASS runtime board lifecycle' \
    "--pid 1 --log trap --only runtime-manager,runtime-board-test $manager --probe-exec $board"

run_case manager 'RuntimeManager --self-test: PASS' "$manager --self-test"
run_case endpoint 'PASS endpoint parent=[0-9]+ child=[0-9]+' "$xpc endpoint"
run_case named 'PASS named parent=[0-9]+ child=[0-9]+' \
    "--pid 1 --log trap --only runtime-manager,runtime-xpc-test $manager --probe-exec $xpc named $service"
run_case restart 'PASS restart first=[0-9]+ second=[0-9]+' \
    "--pid 1 --log trap --only runtime-manager,runtime-xpc-test $manager --probe-exec $xpc restart $service"
run_case concurrent 'PASS concurrent provider=[0-9]+ clients=[0-9]+,[0-9]+' \
    "--pid 1 --log trap --only runtime-manager,runtime-xpc-test $manager --probe-exec $xpc concurrent $service"
if [[ $(grep -Ec '^\[pid [0-9]+ fd 2\] listener pid=[0-9]+ activating ' "$out/runtime-concurrent.log") != 1 ]]; then
    echo "Expected one provider activation. See $out/runtime-concurrent.log" >&2
    exit 1
fi

run_case persona 'PASS persona mobile=[0-9]+ system=[0-9]+ restarted=[0-9]+' \
    "--pid 1 $manager --probe-exec $persona --verify"

run_case app-persona 'PASS mobile app uid=501 gid=501 manager uid=0 provider pid=[0-9]+ uid=0 gid=0' \
    "--pid 1 $manager --probe-exec $persona --verify-mobile"

run_case reset-at-close 'PASS reset-at-close provider=[0-9]+' \
    "--pid 1 $manager --probe-exec $persona --verify-reset"
grep -Eq '^(\[pid [0-9]+ fd 1\] )?PASS large bootstrap request$' "$out/runtime-reset-at-close.log"

if device "test -x '$remote/root/usr/sbin/notifyd'"; then
    notify=/usr/local/bin/runtime-notify-test
    xcrun --sdk iphoneos clang -arch arm64e -miphoneos-version-min=17.0 -fblocks \
        -Wall -Wextra -Werror -O2 "$repo/tests/ikernel/runtime-notify.c" -o "$out/runtime-notify-test"
    codesign --force --sign - "$out/runtime-notify-test"
    device "cat > '$remote/root$notify' && chmod 755 '$remote/root$notify'" < "$out/runtime-notify-test"
    run_case notify 'PASS notify observer=[0-9]+ poster=[0-9]+' \
        "--pid 1 --log trap --only runtime-manager,runtime-notify-test,notifyd $manager --probe-exec $notify"
else
    printf '%s\n' "Native notification test skipped because the shell root has no /usr/sbin/notifyd."
fi
