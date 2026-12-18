#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
: "${ANDROID_SERIAL:?select the Android test device}"
source_package=${IOSRUNTIME_FIRMWARE_PACKAGE:-dev.carplayruntime}
firmware_root=${IOSRUNTIME_FIRMWARE_ROOT:-}
baseline=${IOSRUNTIME_DEVICE_ROOT:-/data/local/tmp/iosruntime-ikernel}
cmm=1
notifyd=0
stock_container=0
cmm_agent_persona=0
trace_system_container=0
copy_icu=1
capture_panel=0
capture_offscreen=0
show_offscreen=0
show_panel=0
test_seconds=${IOSRUNTIME_TEST_SECONDS:-35}
scene_host_mode=none
workspace_mode=none
app_ipa=${IOSRUNTIME_TEST_IPA:-}
for option in "$@"; do
    case "$option" in
        --without-cmm) cmm=0 ;;
        --with-notifyd) notifyd=1 ;;
        --with-stock-container) stock_container=1 ;;
        --with-cmm-agent-persona) cmm_agent_persona=1 ;;
        --trace-system-container) trace_system_container=1 ;;
        --native-workspace | --initialize-workspace) workspace_mode=$option ;;
        --external-scene) scene_host_mode=app; capture_panel=1 ;;
        --scene-host-probe) scene_host_mode=probe ;;
        --show-offscreen) show_offscreen=1 ;;
        --capture-offscreen) capture_offscreen=1 ;;
        --capture-panel) capture_panel=1 ;;
        --show-panel) show_panel=1; capture_panel=1 ;;
        --without-icu) copy_icu=0 ;;
        *)
            echo "usage: $0 [--without-cmm] [--with-notifyd] [--with-stock-container] [--with-cmm-agent-persona] [--trace-system-container] [--without-icu] [--external-scene [--native-workspace | --initialize-workspace] | --scene-host-probe] [--capture-panel | --show-panel] [--capture-offscreen | --show-offscreen]" >&2
            exit 2 ;;
    esac
done
if [[ ! $source_package =~ ^[a-zA-Z0-9_.]+$ ||
      ! $baseline =~ ^/data/local/tmp/iosruntime-[a-zA-Z0-9._-]+$ ]]; then
    echo "Expected an Android package name and an iOSRuntime shell root." >&2
    exit 2
fi
if [[ -n $firmware_root && ! $firmware_root =~ ^/data/local/tmp/iosruntime-[a-zA-Z0-9._-]+/root$ ]]; then
    echo "Expected an optional device firmware root under /data/local/tmp/iosruntime-*." >&2
    exit 2
fi
if [[ $cmm == 0 && ( $stock_container == 1 || $cmm_agent_persona == 1 ) ]]; then
    echo "Stock container metadata and CMM agent persona require CMM." >&2
    exit 2
fi

if [[ $capture_offscreen == 1 && $show_offscreen == 1 ]]; then
    echo "Choose either offscreen file capture or the Android live viewer." >&2
    exit 2
fi

if [[ $scene_host_mode != none && ( $capture_offscreen == 1 || $show_offscreen == 1 ) ]]; then
    echo "External scene experiments use the native display path." >&2
    exit 2
fi

if [[ -n $app_ipa ]]; then
    if [[ $scene_host_mode != app || $workspace_mode != --initialize-workspace ]]; then
        echo "IOSRUNTIME_TEST_IPA requires --external-scene --initialize-workspace." >&2
        exit 2
    fi
    workspace_mode=--default-shell
fi
if [[ $workspace_mode != none && $scene_host_mode != app ]]; then
    echo "Native workspace testing requires the external scene fixture." >&2
    exit 2
fi

if [[ ! $test_seconds =~ ^[1-9][0-9]*$ ]]; then
    echo "IOSRUNTIME_TEST_SECONDS must be positive seconds." >&2
    exit 2
fi
if [[ $show_panel == 1 && $scene_host_mode != app ]]; then
    echo "--show-panel requires --external-scene." >&2
    exit 2
fi
if [[ $show_panel == 1 && -z ${IOSRUNTIME_GPU_SOCKET:-} ]]; then
    echo "--show-panel requires a GPU host started with --display; use --capture-panel for IDFB pixels." >&2
    exit 2
fi

device() { adb -s "$ANDROID_SERIAL" shell -T "$@"; }

output="$repo/build/runtime-render"
mkdir -p "$output"
output=$(mktemp -d "$output/backboard.XXXXXX")
device "test -x '$baseline/ikernel' && test -x '$baseline/root/usr/lib/dyld' &&
    test -x '$baseline/root/usr/sbin/cfprefsd'"
if [[ -n $firmware_root ]]; then
    device "test -f '$firmware_root/System/Library/xpc/launchd.plist' &&
        test -x '$firmware_root/usr/libexec/backboardd'"
else
    device "run-as '$source_package' test -f files/root/System/Library/xpc/launchd.plist"
fi
target=$(device 'mktemp -d /data/local/tmp/iosruntime-androidruntime-backboard.XXXXXX')
printf '%s\n' "$target" > "$output/device-root"
echo "Device root: $target"
echo "Logs: $output"

# The guest process name is inherited from ikernel across guest exec. Match
# this invocation's unique scratch argument to clean up its isolated group.
cleanup() {
    device "ps -A -o PID,NAME,ARGS | awk '\$2 == \"ikernel\" {
        for (i = 3; i <= NF; ++i)
            if (\$i == \"$target/scratch\") print \$1
    }' | while read -r pid; do kill -9 \"\$pid\" 2>/dev/null || true; done"
}
host_port=
validator_pid=
cleanup_panel() {
    if [[ -n $validator_pid ]]; then
        kill "$validator_pid" 2>/dev/null || true
        wait "$validator_pid" 2>/dev/null || true
    fi
    if [[ -n $host_port ]]; then
        adb -s "$ANDROID_SERIAL" forward --remove "tcp:$host_port"
    fi
}
trap 'cleanup; cleanup_panel' EXIT

if [[ -n ${RUNTIME_MANAGER:-} ]]; then
    cp -p "$RUNTIME_MANAGER" "$output/runtime-manager"
else
    "$repo/guest/runtime-manager/build.sh" "$output/runtime-manager"
fi
"$repo/guest/runtime-trustd/build.sh" "$output/runtime-trustd"
"$repo/guest/runtime-location/build.sh" "$output/libRuntimeLocation.dylib"
if [[ -n $app_ipa ]]; then
    xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O1 -fblocks \
        -framework CoreFoundation -framework SystemConfiguration \
        "$repo/guest/dns/idroid-dns.c" -o "$output/idroid-dns"
    codesign --force --sign - --entitlements "$repo/guest/dns/idroid-dns.entitlements" "$output/idroid-dns"
fi
if [[ $scene_host_mode != none ]]; then
    "$repo/guest/runtime-scene-host/build.sh" "$output/runtime-scene-host"
    if [[ $scene_host_mode == app ]]; then
        "$repo/guest/runtime-board/build.sh" "$output/runtime-board-xpc"
    fi
fi
if [[ $scene_host_mode == none || $scene_host_mode == app ]]; then
    fixture=local-scene
    if [[ $scene_host_mode == app ]]; then
        fixture=scene
    fi
    if [[ -z $app_ipa ]]; then
        "$repo/tests/ikernel/build-uikit-ipa.sh" "$fixture" "$output/UIKitProbe.ipa" >/dev/null
    fi
    mkdir -p "$output/bundle" "$output/data"
    python3 "$repo/tools/ikernel/ipa.py" "$output/bundle" "${app_ipa:-$output/UIKitProbe.ipa}" \
        --data-root "$output/data" > "$output/launch.json"
fi
"$repo/guest/mobilegestalt-helper/build.sh" "$output/MobileGestaltHelper"
# Read the source package's job metadata and copy only system resources.
if [[ -n $firmware_root ]]; then
    adb -s "$ANDROID_SERIAL" exec-out cat \
        "$firmware_root/System/Library/xpc/launchd.plist" > "$output/launchd.plist"
else
    adb -s "$ANDROID_SERIAL" exec-out run-as "$source_package" cat \
        files/root/System/Library/xpc/launchd.plist > "$output/launchd.plist"
fi
assets=(usr/libexec/backboardd
    System/Library/FeatureFlags
    System/Library/PrivateFrameworks/ProgressUI.framework
    System/Library/PrivateFrameworks/FontServices.framework
    System/Library/PrivateFrameworks/CoreUI.framework
    System/Library/PrivateFrameworks/CoreMaterial.framework
    System/Library/PrivateFrameworks/CoreMaterial3D.framework
    System/Library/PrivateFrameworks/MaterialKit.framework
    System/Library/HIDPlugins/ServicePlugins/IOHIDEventServicePlugin.plugin)
if [[ $notifyd == 1 ]]; then
    assets+=(usr/sbin/notifyd)
fi
if [[ $cmm == 1 ]]; then
    assets+=(usr/libexec/containermanagerd usr/libexec/containermanagerd_system
        usr/libexec/usermanagerd usr/libexec/lsd
        System/Library/PrivateFrameworks/ContainerManagerCommon.framework
        System/Library/PrivateFrameworks/MobileContainerManager.framework)
fi
device "set -eu
mkdir -p '$target/scratch' '$target/root/usr/local/bin' '$target/root/usr/sbin' '$target/root/private/var/tmp'
cp -R '$baseline/root/System' '$target/root/'
if [ -d '$baseline/root/private/preboot/Cryptexes/OS' ]; then
    mkdir -p '$target/root/private/preboot/Cryptexes'
    cp -pR '$baseline/root/private/preboot/Cryptexes/OS' '$target/root/private/preboot/Cryptexes/'
fi
cp -R '$baseline/root/usr/lib' '$target/root/usr/'
if [ '$copy_icu' = 1 ]; then
    mkdir -p '$target/root/usr/share'
    cp -pR '$baseline/root/usr/share/icu' '$target/root/usr/share/'
fi
if [ -d '$baseline/root/usr/share/langid' ]; then
    mkdir -p '$target/root/usr/share'
    cp -pR '$baseline/root/usr/share/langid' '$target/root/usr/share/'
fi
cp -R '$baseline/root/private/etc' '$target/root/private/'
cp -p '$baseline/root/usr/sbin/cfprefsd' '$target/root/usr/sbin/'
cd '$target/root'
ln -s private/etc etc
ln -s private/var var
ln -s private/var/tmp tmp"
if [[ -n ${IKERNEL:-} ]]; then
    adb -s "$ANDROID_SERIAL" push "$IKERNEL" "$target/ikernel" >/dev/null
    device "chmod 755 '$target/ikernel'"
else
    device "cp -p '$baseline/ikernel' '$target/ikernel'"
fi
if [[ -n $firmware_root ]]; then
    existing_assets=()
    for asset in "${assets[@]}"; do
        if device "test -e '$firmware_root/$asset'"; then
            existing_assets+=("$asset")
        fi
    done
    device "set -o pipefail
tar -C '$firmware_root' -cf - ${existing_assets[*]} | tar -C '$target/root' -xf -"
else
    device "set -o pipefail
run-as '$source_package' tar -C files/root -cf - ${assets[*]} | tar -C '$target/root' -xf -"
fi
device "mkdir -p '$target/root/System/Library/BackBoard'"
adb -s "$ANDROID_SERIAL" push "$repo/guest/runtime-render/EventProcessorConfiguration.plist" \
    "$target/root/System/Library/BackBoard/EventProcessorConfiguration.plist" >/dev/null
if [[ $cmm == 1 ]]; then
    device "sh -s -- '$target/root' 1" < "$repo/guest/runtime-webkit/prepare-data.sh"
fi
if [[ $scene_host_mode == none || $scene_host_mode == app ]]; then
    for source in bundle data; do
        COPYFILE_DISABLE=1 tar -C "$output/$source" -cf - . | device "tar -C '$target/root' -xf -"
    done
fi

if [[ $stock_container == 1 ]]; then
    # Import only the stock class-12 metadata, plus empty container directories.
    # No files from Documents, Library or tmp are transferred.
    python3 - "$output" "$ANDROID_SERIAL" "$source_package" "$firmware_root" <<'PY'
import io
import plistlib
import shlex
import subprocess
import sys
import tarfile
from pathlib import Path, PurePosixPath

out, serial, package, firmware_root = sys.argv[1:]
adb = ["adb", "-s", serial, "shell", "-T"]
if firmware_root:
    script = (f"cd {shlex.quote(firmware_root)}/private/var/containers/Data/System && "
              "find . -name .com.apple.mobile_container_manager.metadata.plist | xargs tar -cf -")
    command = f"sh -c {shlex.quote(script)}"
else:
    script = ("cd files/root/private/var/containers/Data/System && "
              "find . -name .com.apple.mobile_container_manager.metadata.plist | xargs tar -cf -")
    command = f"run-as {package} sh -c {shlex.quote(script)}"
source = subprocess.check_output(adb + [command])
with tarfile.open(fileobj=io.BytesIO(source)) as archive:
    for member in archive:
        payload = archive.extractfile(member).read()
        plist = plistlib.loads(payload)
        if plist.get("MCMMetadataIdentifier") == "com.apple.backboardd" and plist.get("MCMMetadataContentClass") == 12:
            path = PurePosixPath(member.name)
            if len(path.parts) != 2 or not path.parts[0] or path.parts[0] == "..":
                raise SystemExit("Unexpected stock backboardd metadata path")
            dirname = Path(out) / "stock-container" / path.parts[0]
            dirname.mkdir(parents=True)
            for entry in ("Documents", "Library", "tmp"):
                (dirname / entry).mkdir(mode=0o700)
            metadata = dirname / path.name
            metadata.write_bytes(payload)
            metadata.chmod(member.mode)
            break
    else:
        raise SystemExit("No stock class-12 backboardd metadata in the source Data volume")
PY
    COPYFILE_DISABLE=1 tar -C "$output/stock-container" -cf - . |
        device "tar -C '$target/root/private/var/containers/Data/System' -xf -"
fi

if [[ -n $app_ipa ]]; then
    phone_languages=$(device 'settings get system system_locales' | tr -d '\r')
    if [[ -z $phone_languages || $phone_languages == null ]]; then
        phone_languages=$(device 'getprop persist.sys.locale' | tr -d '\r')
    fi
    phone_locale=${phone_languages%%,*}
    phone_locale=${phone_locale//-/_}
    fwprep=${FWPREP:-$repo/build/android/fwprep}
    adb -s "$ANDROID_SERIAL" push "$fwprep" "$target/fwprep" >/dev/null
    device "chmod 755 '$target/fwprep'; '$target/fwprep' locale --root '$target/root' \
        --languages '$phone_languages' --locale '$phone_locale'"
    printf 'languages=%s locale=%s\n' "$phone_languages" "$phone_locale" > "$output/locale"
fi

if [[ -n ${IOSRUNTIME_SYSTEM_RESOURCES:-} ]]; then
    COPYFILE_DISABLE=1 tar -C "$IOSRUNTIME_SYSTEM_RESOURCES" -cf - \
        System/Library/PrivateFrameworks/FontServices.framework usr/share/langid |
        device "tar -C '$target/root' -xf -"
fi

# Copy the stock launchd argv and service reset semantics into a guest launcher.
# ikernel's direct command line passes at most 63 arguments; execve preserves
# the complete service catalog and keeps RuntimeManager at guest PID 1.
python3 - "$output" "$cmm" "$notifyd" "$cmm_agent_persona" "$scene_host_mode" "$workspace_mode" <<'PY'
import json
import plistlib
import sys
from pathlib import Path

out = Path(sys.argv[1])
use_cmm = sys.argv[2] == "1"
use_notifyd = sys.argv[3] == "1"
use_cmm_agent_persona = sys.argv[4] == "1"
scene_host_mode = sys.argv[5]
workspace_mode = sys.argv[6]
app = json.loads((out / "launch.json").read_text()) if scene_host_mode in ("none", "app") else None
jobs = {}

def collect(node):
    if isinstance(node, dict):
        label = node.get("Label")
        if isinstance(label, str) and "MachServices" in node:
            jobs[label] = node
        for value in node.values():
            collect(value)
    elif isinstance(node, list):
        for value in node:
            collect(value)

collect(plistlib.loads((out / "launchd.plist").read_bytes()))
manager = "/usr/local/bin/runtime-manager"
args = [manager, "--provider-no-args", "com.apple.trustd", "/usr/local/bin/runtime-trustd"]
if (out / "idroid-dns").is_file():
    args += ["--provider-no-args", "com.apple.dnssd.service", "/usr/local/bin/idroid-dns"]
if use_cmm:
    args += ["--init-user"]
if app:
    args += ["--home", app["env"]["HOME"], "--app-env",
             "DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeLocation.dylib"]
if app and workspace_mode == "--default-shell":
    domains = {"RuntimeSceneHost": {
        "MachName": "com.apple.frontboard.systemappservices",
        "Start": "Automatic", "Multiplexing": "Default",
        "Services": {name: {} for name in (
            "com.apple.frontboard.workspace-service",
            "com.apple.frontboard.system-service",
            "com.apple.uis.applicationSupportService")}}}
    args += ["--app-env", "BSServiceDomains=" + json.dumps(domains, separators=(",", ":"))]
stock_labels = ["com.apple.backboardd", "com.apple.cfprefsd.xpc.daemon", "com.apple.mobilegestalt.xpc"]
if use_cmm:
    stock_labels += ["com.apple.containermanagerd.system", "com.apple.containermanagerd",
                     "com.apple.mobile.usermanagerd", "com.apple.lsd"]
if use_notifyd:
    stock_labels += ["com.apple.notifyd"]
for label in stock_labels:
    job = jobs[label]
    executable, *program_args = job.get("ProgramArguments", [job.get("Program")])
    for service, config in job["MachServices"].items():
        if label == "com.apple.lsd" and service != "com.apple.lsd.mapdb":
            continue
        args += ["--provider-no-args", service, executable]
        if isinstance(config, dict) and config.get("ResetAtClose"):
            args += ["--reset-at-close"]
        if label == "com.apple.containermanagerd" and use_cmm_agent_persona:
            args += ["--provider-persona", "1000", "0", "0"]
        elif job.get("UserName") == "mobile" or label == "com.apple.mobilegestalt.xpc":
            args += ["--provider-persona", "1000", "501", "501"]
        for argument in program_args:
            args += ["--provider-arg", argument]
scene_host = "/usr/local/bin/runtime-scene-host"
if scene_host_mode == "app":
    args += ["--provider-no-args", "com.apple.runningboard", "/usr/local/bin/runtime-board-xpc"]
    args += ["--provider-no-args", "dev.iosruntime.scene-host", scene_host,
             "--provider-persona", "1000", "501", "501"]
    if workspace_mode != "none":
        args += ["--provider-arg", workspace_mode]
        if workspace_mode in ("--initialize-workspace", "--default-shell"):
            args += ["--provider-arg", app["bundle_id"]]
        if workspace_mode == "--default-shell":
            args += ["--provider-no-args", "com.apple.frontboard.systemappservices", scene_host,
                     "--provider-persona", "1000", "501", "501",
                     "--provider-arg", workspace_mode, "--provider-arg", app["bundle_id"]]
args += ["--app-persona", "mobile", "--app"]
if scene_host_mode == "probe":
    args += [scene_host, "--probe"]
    if __import__("os").environ.get("IOSRUNTIME_DISMISS_BOOTUI") == "1":
        args += ["--dismiss-bootui"]
else:
    args += [app["app"]]
literals = "".join("        " + json.dumps(arg) + ",\n" for arg in args)
(out / "launch.c").write_text(
    "// SPDX-License-Identifier: GPL-3.0-or-later\n"
    "#include <stdio.h>\n#include <unistd.h>\n\nextern char **environ;\n\n"
    "int main(void) {\n    char *args[] = {\n" + literals +
    "        NULL\n    };\n    execve(args[0], args, environ);\n"
    "    perror(args[0]);\n    return 1;\n}\n"
)
PY
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -Wall -Wextra -Werror \
    "$output/launch.c" -o "$output/launch-backboard"
codesign --force --sign - "$output/launch-backboard"
adb -s "$ANDROID_SERIAL" push "$output/MobileGestaltHelper" "$target/root/usr/libexec/MobileGestaltHelper" >/dev/null
device "mkdir -p '$target/root/usr/local/lib'"
adb -s "$ANDROID_SERIAL" push "$output/libRuntimeLocation.dylib" "$target/root/usr/local/lib/" >/dev/null
guest_binaries=("$output/runtime-manager" "$output/launch-backboard" "$output/runtime-trustd")
if [[ -n $app_ipa ]]; then
    guest_binaries+=("$output/idroid-dns")
fi
if [[ $scene_host_mode != none ]]; then
    guest_binaries+=("$output/runtime-scene-host")
    if [[ $scene_host_mode == app ]]; then
        guest_binaries+=("$output/runtime-board-xpc")
    fi
fi
adb -s "$ANDROID_SERIAL" push "${guest_binaries[@]}" "$target/root/usr/local/bin/" >/dev/null

logging=trap,missing,load
scope=runtime-trustd,idroid-dns,runtime-manager,backboardd,UIKitProbe,cfprefsd,containermanagerd,containermanagerd_system,usermanagerd,notifyd,MobileGestaltHelper
if [[ -n $app_ipa ]]; then
    logging=missing,load
    app_executable=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["app"].rsplit("/", 1)[-1])' "$output/launch.json")
    scope=$scope,$app_executable
fi
if [[ $trace_system_container == 1 ]]; then
    logging=$logging,path
    scope=backboardd
fi

if [[ $scene_host_mode != none ]]; then
    scope=$scope,runtime-scene-host,runtime-board-xpc
fi
panel_port=0
if [[ $capture_panel == 1 ]]; then
    logging=$logging,frames
    panel_port=$(python3 -c 'import secrets; print(37000 + secrets.randbelow(2000))')
fi
if [[ $capture_panel == 1 && $show_panel == 0 ]]; then
    host_port=$(adb -s "$ANDROID_SERIAL" forward tcp:0 "tcp:$panel_port")
    printf 'device=%s host=%s\n' "$panel_port" "$host_port" > "$output/panel-ports"
    capture_args=(--first-frame "$output/native-panel-first.png")
    if [[ -n $app_ipa ]]; then
        capture_args+=(--observe "$output/native-panel-last.png")
    fi
    (
        for ((attempt = 0; attempt < 50; attempt++)); do
            if device "grep -q 'panel link on 127.0.0.1:$panel_port' '$target/guest.log' 2>/dev/null"; then
                break
            fi
            sleep 0.1
        done
        exec python3 "$repo/tools/ikernel/verify-panel.py" --port "$host_port" --timeout "$test_seconds" --report "$output/native-panel.json" "${capture_args[@]}"
    ) > "$output/native-panel.log" 2>&1 &
    validator_pid=$!
fi
fixture_env=
if [[ $capture_offscreen == 1 ]]; then
    fixture_env='--system-env IOSRUNTIME_OFFSCREEN_CAPTURE=1'
elif [[ $show_offscreen == 1 ]]; then
    device 'am start -W -n dev.iosruntime.ikernel/.LiveSurfaceActivity --ei iosruntime_surface_port 39443' \
        > "$output/live-activity.log"
    fixture_env='--system-env IOSRUNTIME_OFFSCREEN_CAPTURE=1 --system-env IOSRUNTIME_OFFSCREEN_PORT=39443'
elif [[ $scene_host_mode == app ]]; then
    fixture_env='--system-env IOSRUNTIME_EXTERNAL_SCENE_HOST=1'
fi
if [[ $show_panel == 1 ]]; then
    device "am start -W -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.NativePanelActivity --ei panel_port '$panel_port'" \
        > "$output/live-activity.log"
fi
gpu_args=
if [[ -n ${IOSRUNTIME_GPU_SOCKET:-} ]]; then
    device "mkdir -p '$target/root/System/Library/PrivateFrameworks/HDRProcessing.framework'"
    gpu_args="--gpu '$IOSRUNTIME_GPU_SOCKET' --gpu-only '${app_executable:-UIKitProbe}' --gpu-only backboardd --system-env CA_DISABLE_PRECOMPILED_PIPELINES=1 --system-env CA_DISABLE_COMPRESSED_CG_IMAGES=1 --system-env RB_DISABLE_GPU=1 --system-env CA_FORCE_FP16_FRAMEBUFFER=1"
fi
status=0
device "cd '$target' && timeout -k 4 $test_seconds ./ikernel --pid 1 --root '$target/root' \
    --scratch '$target/scratch' --panel-port '$panel_port' --log '$logging' \
    --only '$scope' $gpu_args \
    --guest-env OS_ACTIVITY_DT_MODE=1 $fixture_env /usr/local/bin/launch-backboard >guest.log 2>&1" || status=$?
printf '%s\n' "$status" > "$output/status"
cleanup
adb -s "$ANDROID_SERIAL" exec-out cat "$target/guest.log" > "$output/guest.log"
if [[ $scene_host_mode != none ]]; then
    grep -aE 'posix_spawn .* -> pid ' "$output/guest.log" > "$output/guest-processes.log" || true
    device "if [ -f '$target/root/private/var/tmp/runtime-scene-host.log' ]; then cat '$target/root/private/var/tmp/runtime-scene-host.log'; fi" \
        | tee "$output/scene-host.log"
fi
if [[ -z $app_ipa && ( $scene_host_mode == none || $scene_host_mode == app ) ]]; then
    home=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["env"]["HOME"])' "$output/launch.json")
    adb -s "$ANDROID_SERIAL" exec-out cat "$target/root$home/UIKitProbe.log" > "$output/UIKitProbe.log" || true
    cat "$output/UIKitProbe.log"
fi
panel_status=0
if [[ -n $validator_pid ]]; then
    wait "$validator_pid" || panel_status=$?
    validator_pid=
    cleanup_panel
    cat "$output/native-panel.log"
fi
trap - EXIT
if [[ -n $app_ipa ]]; then
    if [[ $status != 0 && $status != 124 ]]; then
        exit "$status"
    fi
    grep -Eq '^RuntimeSceneHost native scene layer pid=[1-9][0-9]* context=[1-9][0-9]* result=0$' "$output/scene-host.log"
    grep -a -q 'SwapEnd state:' "$output/guest.log"
    exit "$panel_status"
fi
if [[ $scene_host_mode == app && $show_panel == 0 ]]; then
    python3 "$repo/tools/ikernel/verify-native-app.py" "$output" | tee "$output/native-app-evidence.json"
fi
if [[ $status != 0 ]]; then
    exit "$status"
fi
if [[ $scene_host_mode == probe ]]; then
    exit "$panel_status"
fi
if [[ $scene_host_mode == app ]]; then
    grep -q '^UIKitProbe external scene window context id=' "$output/UIKitProbe.log"
    grep -q '^UIKitProbe external scene host accepted context id=' "$output/UIKitProbe.log"
fi
grep -q '^UIKitProbe scene connected class=UIWindowScene' "$output/UIKitProbe.log"
grep -q '^UIKitProbe window visible key=1 hidden=0' "$output/UIKitProbe.log"
grep -q '^UIKitProbe PASS native window and red green blue red draw sequence' "$output/UIKitProbe.log"
if [[ $capture_offscreen == 1 ]]; then
    grep -q '^UIKitProbe PASS offscreen IOSurface red green blue red pixels' "$output/UIKitProbe.log"
    for frame in 0 1 2 3; do
        name=UIKitOffscreen-$frame.ppm
        adb -s "$ANDROID_SERIAL" pull "$target/root$home/$name" "$output/$name"
    done
    python3 "$repo/tools/ikernel/verify-offscreen.py" "$output" 2>&1 | tee "$output/offscreen-pixels.log"
fi
if [[ $show_offscreen == 1 ]]; then
    grep -q '^UIKitProbe PASS live bridge red green blue red pixels' "$output/UIKitProbe.log"
    adb -s "$ANDROID_SERIAL" exec-out screencap -p > "$output/live-screen.png"
fi
if [[ $capture_panel == 1 ]]; then
    if [[ $panel_status != 0 ]]; then
        exit "$panel_status"
    fi
    grep -a -q 'SwapEnd' "$output/guest.log"
fi
