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
mode=app
app_ipa=${IOSRUNTIME_TEST_IPA:-}
probe_program=${IOSRUNTIME_PROBE_PROGRAM:-}
for option in "$@"; do
    case "$option" in
        --network) mode=network; cmm=0; notifyd=1; copy_icu=0 ;;
        --carplay) mode=carplay; cmm=1; notifyd=1; copy_icu=1 ;;
        --carplay-desktop) mode=carplay_desktop; cmm=1; notifyd=1; copy_icu=1 ;;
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
            echo "usage: $0 [--carplay|--network] [--without-cmm] [--with-notifyd] [--with-stock-container] [--with-cmm-agent-persona] [--trace-system-container] [--without-icu] [--external-scene [--native-workspace | --initialize-workspace] | --scene-host-probe] [--capture-panel | --show-panel] [--capture-offscreen | --show-offscreen]" >&2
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
if [[ $mode == carplay && ( $scene_host_mode != none || $workspace_mode != none || -n $app_ipa ) ]]; then
    echo "CarPlay mode cannot be combined with scene, workspace or IPA options." >&2
    exit 2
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

if [[ $show_panel == 1 && $mode != carplay_desktop ]]; then
    exec bash "$repo/scripts/deploy-runtime.sh"
fi

device() { adb -s "$ANDROID_SERIAL" shell -T "$@"; }

output="$repo/build/runtime-render"
mkdir -p "$output"
prefix=backboard
if [[ $mode == carplay ]]; then prefix=carplay; fi
output=$(mktemp -d "$output/$prefix.XXXXXX")
device "test -x '$baseline/ikernel' && test -x '$baseline/root/usr/lib/dyld' &&
    test -x '$baseline/root/usr/sbin/cfprefsd'"
if [[ $mode == network ]]; then
    firmware_root=${firmware_root:-$baseline/root}
    device "test -x '$firmware_root/usr/sbin/wifid'"
elif [[ $mode == carplay ]]; then
    device "test -x '$baseline/root/usr/libexec/carkitd'"
    if [[ -n $firmware_root ]]; then
        device "test -f '$firmware_root/System/Library/xpc/launchd.plist' &&
            test -x '$firmware_root/usr/libexec/carkitd'"
    fi
elif [[ -n $firmware_root ]]; then
    device "test -f '$firmware_root/System/Library/xpc/launchd.plist' &&
        test -x '$firmware_root/usr/libexec/backboardd'"
else
    device "run-as '$source_package' test -f files/root/System/Library/xpc/launchd.plist"
fi
target=$(device 'mktemp -d /data/local/tmp/iosruntime-androidruntime-backboard.XXXXXX')
printf '%s\n' "$target" > "$output/device-root"
echo "Device root: $target"
echo "Logs: $output"

# Guest process names change across exec; the unique scratch argument identifies
# every host process belonging to this isolated invocation.
video_pid=
cleanup_bridges() {
    if [[ -n $video_pid ]]; then
        device "kill $video_pid 2>/dev/null || true"
        video_pid=
    fi
    if [[ $mode == carplay ]]; then
        device "am broadcast -a dev.androidruntime.STOP_CARPLAY_BRIDGES -p dev.androidruntime.ikernel --es bridge_owner '$target'" >/dev/null 2>&1 || true
    fi
}
cleanup() {
    device "ps -A -o PID,NAME,ARGS | awk '{
        for (i = 3; i <= NF; ++i)
            if (\$i == \"$target/scratch\") print \$1
    }' | while read -r pid; do kill -9 \"\$pid\" 2>/dev/null || true; done"
}
cleanup_root() {
    device "rm -rf '$target'" 2>/dev/null || true
}
host_port=
validator_pid=
saved_homes=()
saved_domains=()
cleanup_panel() {
    if [[ $show_panel == 1 || $mode == carplay ]]; then
        device 'am stopservice -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.HostLinkProbeService' >/dev/null 2>&1 || true
    fi
    if [[ -n $validator_pid ]]; then
        kill "$validator_pid" 2>/dev/null || true
        wait "$validator_pid" 2>/dev/null || true
    fi
    if [[ -n $host_port ]]; then
        adb -s "$ANDROID_SERIAL" forward --remove "tcp:$host_port"
    fi
}
cleanup_status_bridge() { :; }
trap 'cleanup_bridges; cleanup; cleanup_status_bridge; cleanup_panel; if [[ -z ${IOSRUNTIME_KEEP_DEVICE_ROOT:-} ]]; then cleanup_root; fi' EXIT

guest_tasks=(:app:buildRuntimeServices)
if [[ -z ${RUNTIME_MANAGER:-} ]]; then guest_tasks+=(:app:buildRuntimeManager); fi
if [[ $mode != network ]]; then
    guest_tasks+=(:app:buildRuntimeTouch :app:buildRuntimeCarPlayApp :app:buildRuntimeCarPlayPairing
        :app:buildRuntimeCarPlayService :app:buildRuntimeCarPlaySession :app:buildRuntimeEaConsumer)
fi
if [[ $scene_host_mode != none || ( -z $probe_program && ( $mode == app || $mode == carplay_desktop ) ) ]]; then
    guest_tasks+=(:app:buildSceneHost)
fi
if [[ $mode == carplay ]]; then guest_tasks+=(:app:buildRuntimeCarplay); fi
(cd "$repo" && ./gradlew "${guest_tasks[@]}")
if [[ -n ${RUNTIME_MANAGER:-} ]]; then
    cp -p "$RUNTIME_MANAGER" "$output/runtime-manager"
else
    cp -p "$repo/app/build/generated/guest/assets/RuntimeManager" "$output/runtime-manager"
fi
cp -p "$repo/app/build/generated/guest/assets/RuntimeServices" "$output/runtime-services"
if [[ $mode != network ]]; then
    cp -p "$repo/app/build/generated/guest/assets/libRuntimeTouch.dylib" "$output/libRuntimeTouch.dylib"
    cp -p "$repo/app/build/generated/guest/assets/libRuntimeCarPlayApp.dylib" "$output/libRuntimeCarPlayApp.dylib"
    cp -p "$repo/app/build/generated/guest/assets/libRuntimeCarPlayPairing.dylib" "$output/libRuntimeCarPlayPairing.dylib"
    cp -p "$repo/app/build/generated/guest/assets/libRuntimeCarPlayService.dylib" "$output/libRuntimeCarPlayService.dylib"
    cp -p "$repo/app/build/generated/guest/assets/libRuntimeCarPlaySession.dylib" "$output/libRuntimeCarPlaySession.dylib"
    cp -p "$repo/app/build/generated/guest/assets/runtime-ea-consumer" "$output/runtime-ea-consumer"
fi
if [[ $scene_host_mode != none || ( -z $probe_program && ( $mode == app || $mode == carplay_desktop ) ) ]]; then
    cp -p "$repo/app/build/generated/guest/assets/runtime-scene-host" "$output/runtime-scene-host"
fi
if [[ $mode == carplay ]]; then
    cp -p "$repo/app/build/generated/diagnostic/assets/runtime-carplay" "$output/runtime-carplay"
else
    if [[ $mode == carplay_desktop && ${IOSRUNTIME_WIRELESS_DISPLAY:-0} == 0 ]]; then
        "$repo/guest/runtime-carplay-desktop/build.sh" "$output/libRuntimeCarPlayDesktop.dylib"
    fi
fi
if [[ -z $probe_program && ( $mode == app || $mode == carplay_desktop ) && ( $scene_host_mode == none || $scene_host_mode == app ) ]]; then
    fixture=local-scene
    if [[ $scene_host_mode == app ]]; then
        fixture=scene
    fi
    if [[ $mode == app && -z $app_ipa ]]; then
        "$repo/tests/ikernel/build-uikit-ipa.sh" "$fixture" "$output/UIKitProbe.ipa" >/dev/null
    fi
    mkdir -p "$output/bundle" "$output/data"
    # Keep interactive app data on this device. Only the container identifiers
    # are needed by the IPA staging tool on the build machine.
    app_data=private/var/mobile/Containers/Data/Application
    if [[ $show_panel == 1 && ( -n ${IOSRUNTIME_EXTRA_IPAS_JSON:-} || -n ${IOSRUNTIME_EXTRA_IPAS:-} ) ]]; then
        mkdir -p "$output/data/$app_data"
        device "mkdir -p '$baseline/app-data'"
        if device "ls '$baseline/app-data'/*/.com.apple.mobile_container_manager.metadata.plist >/dev/null 2>&1"; then
            device "cd '$baseline/app-data' && tar -cf - */.com.apple.mobile_container_manager.metadata.plist" |
                tar -C "$output/data/$app_data" -xf -
        fi
    fi
    if [[ $mode == carplay_desktop ]]; then
        mkdir -p "$output/bundle/Applications"
        cp -a "${IOSRUNTIME_CARPLAY_APP:-$repo/local/carplay/CarPlay.app}" "$output/bundle/Applications/CarPlay.app"
        python3 - "$output/launch.json" <<'PYSYSTEM'
import json, sys
with open(sys.argv[1], 'w') as output:
    json.dump({'bundle_id': 'com.apple.CarPlayApp', 'app': '/Applications/CarPlay.app/CarPlay',
               'env': {'HOME': '/private/var/mobile'}}, output)
PYSYSTEM
    else
        python3 "$repo/tools/ikernel/ipa.py" "$output/bundle" "${app_ipa:-$output/UIKitProbe.ipa}" \
            --data-root "$output/data" --allow-arm64e --merge-scene-domains > "$output/launch.json"
    fi
    if [[ ( -n ${IOSRUNTIME_EXTRA_IPAS_JSON:-} || -n ${IOSRUNTIME_EXTRA_IPAS:-} ) ]]; then
        python3 - "$output/extra-ipas" <<'PYIPAS'
import json, os, pathlib, sys
encoded = os.environ.get("IOSRUNTIME_EXTRA_IPAS_JSON")
paths = json.loads(encoded) if encoded else os.environ["IOSRUNTIME_EXTRA_IPAS"].split(":")
pathlib.Path(sys.argv[1]).write_bytes(b"".join(os.fsencode(path) + b"\0" for path in paths if path))
PYIPAS
        extra_index=0
        while IFS= read -r -d '' extra_ipa; do
            [[ -n $extra_ipa ]] || continue
            python3 "$repo/tools/ikernel/ipa.py" "$output/bundle" "$extra_ipa" \
                --data-root "$output/data" --allow-arm64e --merge-scene-domains > "$output/extra-launch-$extra_index.json"
            extra_index=$((extra_index + 1))
        done < "$output/extra-ipas"
    fi
fi
audio_probe_binary=
if [[ ${IOSRUNTIME_AUDIO_PROBE:-0} == 1 ]]; then
    audio_probe_binary="$output/audiomxd"
    "$repo/guest/runtime-carplay-audio-probe/build.sh" "$audio_probe_binary"
fi
if [[ $mode == network ]]; then
    assets=(usr/sbin/wifid usr/libexec/nehelper)
    xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -framework CoreFoundation -framework SystemConfiguration \
        "$repo/tests/ikernel/network-probe.c" "$repo/tests/ikernel/network-data.c" "$repo/tests/ikernel/network-corewifi.m" -framework Foundation -o "$output/network-probe"
    codesign --force --sign - --entitlements "$repo/tests/ikernel/network-probe.entitlements" "$output/network-probe"
else
    assets=(usr/libexec/backboardd
        System/Library/FeatureFlags
        System/Library/LocationBundles
        System/Library/PrivateFrameworks/ProgressUI.framework
        System/Library/PrivateFrameworks/FontServices.framework
        System/Library/PrivateFrameworks/CoreUI.framework
        System/Library/PrivateFrameworks/CoreMaterial.framework
        System/Library/PrivateFrameworks/CoreMaterial3D.framework
        System/Library/PrivateFrameworks/MaterialKit.framework
        System/Library/HIDPlugins/ServicePlugins/IOHIDEventServicePlugin.plugin)
    if [[ $mode == carplay_desktop || $mode == carplay ]]; then
        assets+=(usr/libexec/carkitd)
    fi
fi
if [[ $notifyd == 1 ]]; then
    assets+=(usr/sbin/notifyd)
    if [[ $mode != network && -n $firmware_root ]]; then
        assets+=(usr/libexec/keybagd)
    fi
fi
if [[ $mode == carplay || $mode == carplay_desktop ]]; then
    assets+=(usr/sbin/wifid usr/libexec/nehelper usr/sbin/mDNSResponder usr/sbin/mDNSResponderHelper usr/libexec/hostapd usr/libexec/airplayd usr/libexec/audiomxd usr/libexec/rapportd usr/libexec/securityd)
    assets+=(System/Library/PrivateFrameworks/MediaExperience.framework System/Library/Frameworks/Security.framework)
    assets+=(System/Library/PrivateFrameworks/MediaRemote.framework usr/libexec/mediaplaybackd)
    assets+=(System/Library/Frameworks/IOKit.framework System/Library/Frameworks/ExtensionFoundation.framework)
fi
if [[ $cmm == 1 ]]; then
    assets+=(usr/libexec/containermanagerd usr/libexec/containermanagerd_system
        usr/libexec/usermanagerd usr/libexec/lsd
        System/Library/PrivateFrameworks/ContainerManagerCommon.framework
        System/Library/PrivateFrameworks/MobileContainerManager.framework)
fi
device "set -eu
mkdir -p '$target/scratch/.ikernel-shm' '$target/root/usr/local/bin' '$target/root/usr/sbin' '$target/root/usr/libexec' '$target/root/private/var/tmp'
chmod 0777 '$target/scratch' '$target/scratch/.ikernel-shm'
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
cp -p '$baseline/root/usr/sbin/cfprefsd' '$target/root/usr/sbin/'"
if [[ -n $firmware_root ]]; then
    device "cp -p '$firmware_root/System/Library/xpc/launchd.plist' '$target/root/System/Library/xpc/launchd.plist'"
else
    adb -s "$ANDROID_SERIAL" exec-out run-as "$source_package" cat files/root/System/Library/xpc/launchd.plist |
        device "cat > '$target/root/System/Library/xpc/launchd.plist'"
fi
if [[ $cmm == 1 ]]; then
    device "sh -s -- '$target/root' 1" < "$repo/guest/runtime-webkit/prepare-data.sh"
fi
device "set -eu
cd '$target/root'
mkdir -p Library private/var/Keychains private/var/keybags private/var/db
chmod 700 private/var/Keychains private/var/keybags
ln -s ../private/var/Keychains Library/Keychains
test -e etc || ln -s private/etc etc
ln -s private/var var
ln -s private/var/tmp tmp"
if [[ $cmm == 1 ]] && device "test -f '$target/root/System/Library/CoreServices/iconservicesagent'"; then
    device "mkdir -p '$target/root/private/var/db/iconservices/Library/Preferences' '$target/root/private/var/db/iconservices/Library/Caches'"
    touch "$output/iconservicesagent"
fi
if [[ $mode == carplay ]]; then
    device "mkdir -p '$target/root/private/var/mobile/Library/Preferences'         '$target/root/private/var/mobile/Library/Caches' '$target/root/private/var/mobile/tmp'"
fi
if [[ -n ${IKERNEL:-} ]]; then
    adb -s "$ANDROID_SERIAL" push "$IKERNEL" "$target/ikernel" >/dev/null
    device "chmod 755 '$target/ikernel'"
else
    device "cp -p '$baseline/ikernel' '$target/ikernel'"
fi
if [[ -n $firmware_root ]]; then
    if [[ $cmm == 1 ]] && device "test -x '$firmware_root/usr/libexec/installd'"; then
        assets+=(usr/libexec/installd Applications)
        device "mkdir -p '$target/root/private/var/installd/Library/Caches' '$target/root/Applications'"
        touch "$output/installd"
    fi
    existing_assets=()
    for asset in "${assets[@]}"; do
        if device "test -e '$firmware_root/$asset'"; then
            existing_assets+=("$asset")
            if [[ $asset == usr/libexec/keybagd ]]; then export IOSRUNTIME_KEYBAGD=1; fi
        fi
    done
    device "set -o pipefail
tar -C '$firmware_root' -cf - ${existing_assets[*]} | tar -C '$target/root' -xf -"
else
    device "set -o pipefail
run-as '$source_package' tar -C files/root -cf - ${assets[*]} | tar -C '$target/root' -xf -"
fi
if [[ -n $audio_probe_binary ]]; then
    device "mkdir -p '$target/root/usr/libexec'"
    adb -s "$ANDROID_SERIAL" push "$audio_probe_binary" "$target/root/usr/libexec/audiomxd" >/dev/null
    device "chmod 755 '$target/root/usr/libexec/audiomxd'"

fi
if [[ -n ${IOSRUNTIME_CARPLAY_RESOURCES:-} ]]; then
    device "test -d '$IOSRUNTIME_CARPLAY_RESOURCES/System'"
    device "set -o pipefail
tar -C '$IOSRUNTIME_CARPLAY_RESOURCES' -cf - System | tar -C '$target/root' -xf -"
fi
if [[ $mode == network || $mode == carplay || $mode == carplay_desktop ]]; then
    resources=(System/Library/FeatureFlags)
    if [[ $mode != network ]]; then
        resources+=(System/Library/Audio/Plug-Ins/HAL)
    fi
    for resource in "${resources[@]}"; do
        if ! device "test -d '$target/root/$resource'"; then
            parent=$(dirname "$resource")
            device "mkdir -p '$target/root/$parent'"
            adb -s "$ANDROID_SERIAL" push "$repo/local/firmware/root/$resource" "$target/root/$parent/"
        fi
    done
    if ! device "test -x '$target/root/usr/libexec/configd'"; then
        adb -s "$ANDROID_SERIAL" push "$repo/local/carplay/configd" "$target/root/usr/libexec/"
    fi
    if ! device "test -d '$target/root/System/Library/SystemConfiguration'"; then
        adb -s "$ANDROID_SERIAL" push "$repo/local/carplay/SystemConfiguration" "$target/root/System/Library/"
    fi
    powerd=System/Library/CoreServices/powerd.bundle
    if ! device "test -x '$target/root/$powerd/powerd'"; then
        adb -s "$ANDROID_SERIAL" push "$repo/local/carplay/powerd.bundle" "$target/root/System/Library/CoreServices/"
    fi
fi
# Match the configured mobile user created by tools/fwprep/data.go.
if [[ $mode != network ]]; then
    managed="$target/root/private/var/Managed Preferences/mobile"
    device "mkdir -p '$managed'"
    if ! device "test -f '$managed/com.apple.springboard.plist'"; then
        adb -s "$ANDROID_SERIAL" push "$here/com.apple.springboard.plist" "$managed/" >/dev/null
    fi
    prefs="$target/root/private/var/mobile/Library/Preferences"
    for domain in com.apple.purplebuddy com.apple.assistant.support; do
        if ! device "test -f '$prefs/$domain.plist'"; then
            adb -s "$ANDROID_SERIAL" push "$here/$domain.plist" "$prefs/" >/dev/null
        fi
    done
fi
device "mkdir -p '$target/root/System/Library/BackBoard'"
adb -s "$ANDROID_SERIAL" push "$repo/guest/runtime-render/EventProcessorConfiguration.plist" \
    "$target/root/System/Library/BackBoard/EventProcessorConfiguration.plist" >/dev/null
if [[ $mode == carplay || $mode == carplay_desktop ]]; then
    for pref in mobile/Library/Preferences/com.apple.audiomxd.plist preferences/com.apple.audiomxd.plist; do
        if device "test -f '$baseline/root/private/var/$pref'"; then
            device "mkdir -p '$(dirname "$target/root/private/var/$pref")' && cp -p '$baseline/root/private/var/$pref' '$target/root/private/var/$pref'"
        fi
    done
fi
device "mkdir -p '$target/root/private/var/run'"
if [[ -z $probe_program && ( $mode == app || $mode == carplay_desktop ) && ( $scene_host_mode == none || $scene_host_mode == app ) ]]; then
    for source in bundle data; do
        COPYFILE_DISABLE=1 tar -C "$output/$source" -cf - . | device "tar -C '$target/root' -xf -"
    done
    if [[ $show_panel == 1 && ( -n ${IOSRUNTIME_EXTRA_IPAS_JSON:-} || -n ${IOSRUNTIME_EXTRA_IPAS:-} ) ]]; then
        for extra in "$output"/extra-launch-*.json; do
            home=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["env"]["HOME"])' "$extra")
            [[ $home == /$app_data/* ]] || continue
            saved="$baseline/app-data/${home##*/}"
            device "if [ -d '$saved' ]; then cp -a '$saved/.' '$target/root$home/'; fi"
            # cfprefsd stores the application domain outside the data container.
            domain=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["bundle_id"])' "$extra")
            prefs=private/var/mobile/Library/Preferences
            device "mkdir -p '$target/root/$prefs' '$baseline/app-preferences'
                if [ -f '$baseline/app-preferences/$domain.plist' ]; then
                    cp -p '$baseline/app-preferences/$domain.plist' '$target/root/$prefs/'
                fi"
            saved_domains+=("$domain")
            saved_homes+=("$home")
        done
    fi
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

if [[ -n $app_ipa || $mode == network || $mode == carplay || $mode == carplay_desktop ]]; then
    fwprep=${FWPREP:-$repo/build/android/fwprep}
    if [[ ! -x $fwprep ]]; then "$repo/scripts/build-fwprep.sh" android; fi
    adb -s "$ANDROID_SERIAL" push "$fwprep" "$target/fwprep" >/dev/null
    device "chmod 755 '$target/fwprep'"
    device "set -e
        '$target/fwprep' wifi -root '$target/root'
        cd '$target/root'
        mkdir -p Library/Preferences
        ln -s ../../private/var/preferences/SystemConfiguration Library/Preferences/SystemConfiguration"
fi

if [[ -n $app_ipa ]]; then
    phone_languages=$(device 'settings get system system_locales' | tr -d '\r')
    if [[ -z $phone_languages || $phone_languages == null ]]; then
        phone_languages=$(device 'getprop persist.sys.locale' | tr -d '\r')
    fi
    phone_locale=${phone_languages%%,*}
    phone_locale=${phone_locale//-/_}
    device "'$target/fwprep' locale --root '$target/root' \
        --languages '$phone_languages' --locale '$phone_locale'"
    if [[ -f "$output/iconservicesagent" ]]; then
        device "cd '$target/root/private/var' && cp mobile/Library/Preferences/.GlobalPreferences.plist db/iconservices/Library/Preferences/"
    fi
    printf 'languages=%s locale=%s\n' "$phone_languages" "$phone_locale" > "$output/locale"
fi

if [[ -n ${IOSRUNTIME_SYSTEM_RESOURCES:-} ]]; then
    COPYFILE_DISABLE=1 tar -C "$IOSRUNTIME_SYSTEM_RESOURCES" -cf - \
        System/Library/PrivateFrameworks/FontServices.framework usr/share/langid |
        device "tar -C '$target/root' -xf -"
fi

if device "test -x '$target/root/usr/libexec/airplayd'"; then
    (cd "$repo" && ./gradlew :app:buildH264H7Videoencoder)
    cp -p "$repo/app/build/generated/guest/assets/H264H7.videoencoder" "$output/H264H7.videoencoder"
    "$repo/guest/runtime-video/build-host.sh" "$output"
    device "mkdir -p '$target/root/System/Library/VideoEncoders'"
    adb -s "$ANDROID_SERIAL" push "$output/H264H7.videoencoder" "$target/root/System/Library/VideoEncoders/" >/dev/null
    adb -s "$ANDROID_SERIAL" push "$output/video-host.jar" "$target/" >/dev/null
    video_pid=$(device "cd '$target' && chmod 444 video-host.jar
        CLASSPATH='$target/video-host.jar' nohup app_process / dev.iosruntime.ikernel.VideoEncoderHost '$target/root' >video-host.log 2>&1 </dev/null & echo \$!")
fi
# Share the same firmware and supplemental providers as the installed runtime.
device "mkdir -p '$target/root/usr/local/share/runtime'"
adb -s "$ANDROID_SERIAL" push "${IOSRUNTIME_PROVIDERS_PLIST:-$repo/guest/runtime-manager/providers.plist}" \
    "$target/root/usr/local/share/runtime/providers.plist" >/dev/null
python3 "$repo/scripts/prepare-probe-catalog.py" "$output" "$output/runtime-users.json"
adb -s "$ANDROID_SERIAL" push "$output/runtime-users.json" \
    "$target/root/private/var/tmp/runtime-users.json" >/dev/null
if [[ $mode != network ]]; then
    device "mkdir -p '$target/root/usr/local/lib'"
    adb -s "$ANDROID_SERIAL" push "$output/libRuntimeTouch.dylib" "$target/root/usr/local/lib/" >/dev/null
    adb -s "$ANDROID_SERIAL" push "$output/libRuntimeCarPlayApp.dylib" "$target/root/usr/local/lib/" >/dev/null
    adb -s "$ANDROID_SERIAL" push "$output/libRuntimeCarPlayPairing.dylib" "$target/root/usr/local/lib/" >/dev/null
    adb -s "$ANDROID_SERIAL" push "$output/libRuntimeCarPlayService.dylib" "$target/root/usr/local/lib/" >/dev/null
    adb -s "$ANDROID_SERIAL" push "$output/libRuntimeCarPlaySession.dylib" "$target/root/usr/local/lib/" >/dev/null
    device "mkdir -p '$target/root/usr/local/libexec/runtime-ea-consumer.app'"
    adb -s "$ANDROID_SERIAL" push "$output/runtime-ea-consumer" "$target/root/usr/local/libexec/runtime-ea-consumer.app/runtime-ea-consumer" >/dev/null
    adb -s "$ANDROID_SERIAL" push "$repo/guest/runtime-ea-consumer/Info.plist" "$target/root/usr/local/libexec/runtime-ea-consumer.app/Info.plist" >/dev/null
    if [[ $mode == carplay_desktop && ${IOSRUNTIME_WIRELESS_DISPLAY:-0} == 0 ]]; then
        adb -s "$ANDROID_SERIAL" push "$output/libRuntimeCarPlayDesktop.dylib" "$target/root/usr/local/lib/" >/dev/null
    fi
fi
if [[ -n $probe_program ]]; then
    cp -p "$probe_program" "$output/$(basename "$probe_program")"
fi
guest_binaries=("$output/runtime-manager" "$output/runtime-services")
if [[ -n $probe_program ]]; then guest_binaries+=("$output/$(basename "$probe_program")"); fi
if [[ -s "$output/runtime-users.json" ]]; then
    (cd "$repo" && ./gradlew :app:buildRuntimeInstaller)
    cp -p "$repo/app/build/generated/guest/assets/runtime-installer" "$output/runtime-installer"
    guest_binaries+=("$output/runtime-installer")
fi
if [[ $mode == network ]]; then guest_binaries+=("$output/network-probe"); fi
if [[ $scene_host_mode != none || ( -z $probe_program && ( $mode == app || $mode == carplay_desktop ) ) ]]; then
    guest_binaries+=("$output/runtime-scene-host")
fi
if [[ $mode == carplay ]]; then
    guest_binaries+=("$output/runtime-carplay")
fi
adb -s "$ANDROID_SERIAL" push "${guest_binaries[@]}" "$target/root/usr/local/bin/" >/dev/null

logging=trap,missing,load
scope=runtime-services,runtime-manager,backboardd,UIKitProbe,cfprefsd,containermanagerd,containermanagerd_system,usermanagerd,notifyd
if [[ -f "$output/launch.json" ]]; then
    logging=missing,load,trap
    app_executable=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["app"].rsplit("/", 1)[-1])' "$output/launch.json")
    scope=$scope,$app_executable
fi
if [[ $trace_system_container == 1 ]]; then
    logging=$logging,path
    scope=backboardd
fi

if [[ $scene_host_mode != none || ( -z $probe_program && ( $mode == app || $mode == carplay_desktop ) ) ]]; then
    scope=$scope,runtime-scene-host
fi
if [[ $mode == carplay || $mode == carplay_desktop ]]; then
    if [[ ${IOSRUNTIME_WIRELESS_DISPLAY:-0} == 1 ]]; then
        scope=runtime-services,runtime-installer,iconservicesagent,lsd,$app_executable,airplayd,carkitd,keybagd
    else
        scope=$scope,configd,powerd,wifid,nehelper,carkitd,accessoryd,airplayd,audiomxd,rapportd,runtime-carplay
    fi
fi
if [[ $mode == carplay || $mode == carplay_desktop ]]; then
    logging=$logging,wifi
fi
if [[ $mode == network ]]; then
    scope=$scope,configd,wifid,nehelper,network-probe
    logging=$logging,wifi
fi
panel_port=0
if [[ $capture_panel == 1 ]]; then
    logging=$logging,frames
    panel_port=$(python3 -c 'import secrets; print(37000 + secrets.randbelow(2000))')
fi
if [[ $mode == carplay ]]; then
    if [[ $panel_port == 0 ]]; then
        panel_port=$(python3 -c 'import secrets; print(37000 + secrets.randbelow(2000))')
    fi
    device "am start -W -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.HostLinkProbeActivity --ei tcp_port '$panel_port' --ez carplay_viewer true --ez carplay_bridges_only true --es bridge_owner '$target'" \
        > "$output/android-bridges.log"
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
if [[ $mode == carplay_desktop ]]; then
    fixture_env+=" --system-env IOSRUNTIME_EXTERNAL_DISPLAY=1"
fi
if [[ $show_panel == 1 ]]; then
    viewer_extra=
    if [[ $mode == carplay_desktop ]]; then viewer_extra="--ez carplay_viewer true --ez panel_control true"; fi
    device "am start -W -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.HostLinkProbeActivity --ei tcp_port '$panel_port' $viewer_extra" \
        > "$output/live-activity.log"
    if [[ -n ${IOSRUNTIME_GPU_SOCKET:-} ]]; then
        for ((attempt = 0; attempt < 50; attempt++)); do
            if adb -s "$ANDROID_SERIAL" shell "grep -q 'the display: the app shows it' '$baseline/gpu-host.log' 2>/dev/null"; then
                break
            fi
            sleep 0.2
        done
    fi
fi
gpu_args=
if [[ -n ${IOSRUNTIME_GPU_SOCKET:-} ]]; then
    device "mkdir -p '$target/root/System/Library/PrivateFrameworks/HDRProcessing.framework'"
    gpu_args="--gpu '$IOSRUNTIME_GPU_SOCKET' --gpu-only '${app_executable:-UIKitProbe}' --gpu-only backboardd --system-env CA_DISABLE_PRECOMPILED_PIPELINES=1 --system-env CA_DISABLE_COMPRESSED_CG_IMAGES=1 --system-env RB_DISABLE_GPU=1 --system-env CA_FORCE_FP16_FRAMEBUFFER=1"
    if [[ $scene_host_mode == app ]]; then gpu_args="$gpu_args --gpu-only runtime-scene-host"; fi
    for extra_json in "$output"/extra-launch-*.json; do
        [[ -f $extra_json ]] || continue
        alt_executable=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["app"].rsplit("/", 1)[-1])' "$extra_json")
        scope=$scope,$alt_executable
        gpu_args="$gpu_args --gpu-only '$alt_executable'"
    done
fi
for carplay_var in $(compgen -e | grep '^RUNTIME_CARPLAY_' || true); do
    fixture_env="$fixture_env --system-env $carplay_var=${!carplay_var}"
done
panel_args=
if [[ $mode == carplay_desktop && -z ${IOSRUNTIME_NO_PANEL_ARGS:-} ]]; then panel_args=${IOSRUNTIME_PANEL_ARGS:---panel 1280x720 --panel-scale 2}; fi
status_bridge_pid=
cleanup_status_bridge() {
    if [[ -n $status_bridge_pid ]]; then
        kill "$status_bridge_pid" 2>/dev/null || true
        wait "$status_bridge_pid" 2>/dev/null || true
        status_bridge_pid=
    fi
}
if [[ $mode == carplay_desktop || $mode == carplay ]]; then
    device "mkdir -p '$target/root/private/var/tmp'"
    device "umask 077; settings get secure bluetooth_address > '$target/scratch/bluetooth-address' 2>/dev/null || true"
    status_bridge() {
        while true; do
            raw=$(device 'echo @@BAT; dumpsys battery 2>/dev/null; echo @@WIFI; cmd wifi status 2>/dev/null; echo @@TEL; dumpsys telephony.registry 2>/dev/null | grep -m1 mSignalStrength; echo @@BT; settings get global bluetooth_on 2>/dev/null; echo @@BTM; dumpsys bluetooth_manager 2>/dev/null | grep -E "^  (enabled|state|name):|^  Bonded devices:|^    [0-9A-FXx:]{17} "' 2>/dev/null || true)
            bat=${raw%%@@WIFI*}
            wifi=${raw#*@@WIFI}; wifi=${wifi%%@@TEL*}
            tel=${raw#*@@TEL}; tel=${tel%%@@BT*}
            rest=${raw#*@@BT}; bt=${rest%%@@BTM*}
            btm=${raw#*@@BTM}
            level=$(printf '%s\n' "$bat" | awk '/ level:/{print $2; exit}')
            bstatus=$(printf '%s\n' "$bat" | awk '/ status:/{print $2; exit}')
            ac=$(printf '%s\n' "$bat" | awk '/AC powered:/{print $3; exit}')
            usb=$(printf '%s\n' "$bat" | awk '/USB powered:/{print $3; exit}')
            wireless=$(printf '%s\n' "$bat" | awk '/Wireless powered:/{print $3; exit}')
            charging=0
            if [[ $bstatus == 5 ]]; then charging=2
            elif [[ $bstatus == 2 ]]; then charging=1
            elif [[ $ac == true || $usb == true || $wireless == true ]]; then charging=1; fi
            wifi_enabled=0; grep -q 'Wifi is enabled' <<<"$wifi" && wifi_enabled=1
            wifi_connected=0; grep -q 'Wifi is connected' <<<"$wifi" && wifi_connected=1
            rssi=$(grep -o 'RSSI: -\?[0-9]*' <<<"$wifi" | head -1 | awk '{print $2}')
            [[ $rssi =~ ^-?[0-9]+$ ]] || rssi=0
            cellular_available=0; cellular_level=0
            if [[ $tel == *CellSignalStrength* ]]; then
                cellular_available=1
                if [[ $tel =~ "mWcdma=.* level=([0-9]+)" ]]; then cellular_level=${BASH_REMATCH[1]}
                elif [[ $tel =~ "mLte=.* level=([0-9]+)" ]]; then cellular_level=${BASH_REMATCH[1]}
                elif [[ $tel =~ "mGsm=.* level=([0-9]+)" ]]; then cellular_level=${BASH_REMATCH[1]}
                elif [[ $tel =~ "level=([0-9]+)" ]]; then cellular_level=${BASH_REMATCH[1]}; fi
            fi
            bt_enabled=0; [[ $bt == *1* ]] && bt_enabled=1
            bt_state=$(printf '%s\n' "$btm" | awk -F': ' '/^  state:/{print $2; exit}')
            bt_name=$(printf '%s\n' "$btm" | awk -F': ' '/^  name:/{print $2; exit}')
            bt_bonded=$(printf '%s\n' "$btm" | awk '/^  Bonded devices:/{f=1;next} f&&/^    [0-9A-FXx:]{17} /{n++} f&&/^  [^ ]/&&!/^  Bonded devices:/{exit} END{print n+0}')
            [[ -n $bt_state ]] || bt_state=unknown
            [[ -n $bt_bonded ]] || bt_bonded=0
            bt_name=${bt_name//$'\n'/ }
            [[ -n $level ]] || level=0
            device "mkdir -p '$target/root/private/var/tmp'"
            device "cat > '$target/root/private/var/tmp/runtime-host-capabilities.tmp'" <<EOF
phase=compat
wifi_available=1
wifi_enabled=$wifi_enabled
wifi_connected=$wifi_connected
wifi_rssi=$rssi
bluetooth_available=1
bluetooth_enabled=$bt_enabled
bluetooth_state=$bt_state
bluetooth_name=$bt_name
bluetooth_bonded=$bt_bonded
EOF
            device "mv -f '$target/root/private/var/tmp/runtime-host-capabilities.tmp' '$target/root/private/var/tmp/runtime-host-capabilities'" 2>/dev/null || true
            device "cat > '$target/root/private/var/tmp/runtime-host-status.tmp'" <<EOF
updated_epoch=$(date +%s)
battery_percent=$level
battery_charging=$charging
wifi_enabled=$wifi_enabled
wifi_connected=$wifi_connected
wifi_rssi=$rssi
cellular_available=$cellular_available
cellular_level=$cellular_level
display_width=1280
display_height=720
display_scale=2
EOF
            device "mv -f '$target/root/private/var/tmp/runtime-host-status.tmp' '$target/root/private/var/tmp/runtime-host-status'" 2>/dev/null || true
            sleep 2
        done
    }
    status_bridge &
    status_bridge_pid=$!
fi
wifi_args=()
profile_input=
profile_args=
if [[ $mode == network && ${IOSRUNTIME_NETWORK_CONTROL:-0} == 1 ]]; then
    logging=missing,wifi
    if [[ ${IOSRUNTIME_NETWORK_HOLD:-0} == 1 ]]; then
        fixture_env="$fixture_env --system-env NETWORK_PROBE_HOLD=1"
    fi
    device "umask 077; tee '$target/wifi-profile' > '$target/root/private/var/tmp/network-join'" <&3
    profile_input="3<wifi-profile"
    profile_args="--wifi-profile-fd 3"
    fixture_env="$fixture_env --system-env NETWORK_PROBE_CONTROL=1"
fi
if [[ $mode == network && -n ${IOSRUNTIME_NETWORK_ECHO:-} ]]; then
    [[ $IOSRUNTIME_NETWORK_ECHO =~ ^[0-9.]+$ ]] || exit 2
    fixture_env="$fixture_env --system-env NETWORK_PROBE_ECHO=$IOSRUNTIME_NETWORK_ECHO"
fi
if [[ $mode == network && -n ${IOSRUNTIME_WIFI_PORT:-} && ${IOSRUNTIME_NETWORK_CYCLE:-0} == 1 ]]; then
    fixture_env="$fixture_env --system-env NETWORK_PROBE_CYCLE=1"
fi
if [[ $mode == network && -z ${IOSRUNTIME_WIFI_PORT:-} ]]; then
    IOSRUNTIME_WIFI_PORT=$(python3 -c 'import secrets; print(40000 + secrets.randbelow(10000))')
    python3 "$repo/tools/ikernel/wifi-bridge.py" --serial "$ANDROID_SERIAL" --port "$IOSRUNTIME_WIFI_PORT" \
        --cycle --interval 0.5 --seconds "$test_seconds" >"$output/wifi.log" &
    wifi_pid=$!
    fixture_env="$fixture_env --system-env NETWORK_PROBE_CYCLE=1"
fi
if [[ -n ${IOSRUNTIME_WIFI_PORT:-} ]]; then
    wifi_args=(--wifi-socket "tcp:$IOSRUNTIME_WIFI_PORT")
elif [[ $mode == carplay || ( $mode == carplay_desktop && $show_panel == 1 && $panel_port -gt 0 ) ]]; then
    wifi_args=(--wifi-socket "tcp:$((panel_port + 2))")
fi
probe_arguments=
if [[ -n $probe_program ]]; then
    scope=$scope,$(basename "$probe_program")
    probe_arguments=$(python3 - "$probe_program" <<'PYCUSTOM'
import json, os, pathlib, shlex, sys
program = '/usr/local/bin/' + pathlib.Path(sys.argv[1]).name
print(shlex.join(['--probe-exec', program, *json.loads(os.environ.get('IOSRUNTIME_PROBE_ARGS_JSON', '[]'))]))
PYCUSTOM
)
else
case "$mode" in
    network) probe_arguments="--probe-exec /usr/local/bin/network-probe" ;;
    carplay) probe_arguments="--probe-exec /usr/local/bin/runtime-carplay" ;;
    *)
        if [[ $scene_host_mode == probe ]]; then
            probe_arguments="--probe-exec /usr/local/bin/runtime-scene-host --probe"
            if [[ ${IOSRUNTIME_DISMISS_BOOTUI:-0} == 1 ]]; then probe_arguments+=" --dismiss-bootui"; fi
        else
            bundle=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["bundle_id"])' "$output/launch.json")
            probe_arguments="--probe-app '$bundle'"
            if [[ $mode == carplay_desktop && ${IOSRUNTIME_WIRELESS_DISPLAY:-0} == 0 ]]; then
                probe_arguments+=" /usr/local/lib/libRuntimeCarPlayDesktop.dylib"
            fi
        fi ;;
esac
fi
status=0
device "cd '$target' && timeout -k 4 $test_seconds ./ikernel $profile_args --pid 1 --root '$target/root' \
    --scratch '$target/scratch' --panel-port '$panel_port' $panel_args --log '$logging' \
    --only '$scope' $gpu_args ${wifi_args[*]:-} \
    --guest-env OS_ACTIVITY_DT_MODE=1 $fixture_env /usr/local/bin/runtime-manager $probe_arguments $profile_input >guest.log 2>&1" || status=$?
printf '%s\n' "$status" > "$output/status"
cleanup
for domain in "${saved_domains[@]:-}"; do
    [[ -n $domain ]] || continue
    device "if [ -f '$target/root/$prefs/$domain.plist' ]; then
        cp -p '$target/root/$prefs/$domain.plist' '$baseline/app-preferences/'
    fi"
done
for home in "${saved_homes[@]:-}"; do
    [[ -n $home ]] || continue
    saved="$baseline/app-data/${home##*/}"
    device "set -e; cp -a '$target/root$home' '$target/saved-home'
        rm -rf '$target/saved-home/tmp'; mkdir '$target/saved-home/tmp'
        if [ -d '$saved' ]; then mv '$saved' '$target/previous-${home##*/}'; fi
        mv '$target/saved-home' '$saved'"
done
if [[ -n $video_pid ]]; then
    device "cat '$target/video-host.log'" > "$output/video-host.log"
fi
adb -s "$ANDROID_SERIAL" exec-out cat "$target/guest.log" > "$output/guest.log"
if [[ -n $profile_args ]]; then
    adb -s "$ANDROID_SERIAL" exec-out cat "$target/root/private/var/tmp/network-results" >> "$output/guest.log"
fi
if [[ $scene_host_mode != none ]]; then
    grep -aE 'posix_spawn .* -> pid ' "$output/guest.log" > "$output/guest-processes.log" || true
    device "if [ -f '$target/root/private/var/tmp/runtime-scene-host.log' ]; then cat '$target/root/private/var/tmp/runtime-scene-host.log'; fi" \
        | tee "$output/scene-host.log"
fi
if [[ -z $probe_program && $mode == app && -z $app_ipa && ( $scene_host_mode == none || $scene_host_mode == app ) ]]; then
    home=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["env"]["HOME"])' "$output/launch.json")
    adb -s "$ANDROID_SERIAL" exec-out cat "$target/root$home/UIKitProbe.log" > "$output/UIKitProbe.log" || true
    cat "$output/UIKitProbe.log"
fi
panel_status=0
if [[ -n $validator_pid ]]; then
    wait "$validator_pid" || panel_status=$?
    validator_pid=
    cat "$output/native-panel.log"
fi
cleanup_panel
cleanup_status_bridge
if [[ -z ${IOSRUNTIME_KEEP_DEVICE_ROOT:-} ]]; then cleanup_root; fi
cleanup_bridges
trap - EXIT
if [[ -n $probe_program ]]; then
    exit "$status"
fi
if [[ $mode == network ]]; then
    if [[ -n ${wifi_pid:-} ]]; then
        wait "$wifi_pid"
    fi
    if [[ -n ${wifi_pid:-} || ${IOSRUNTIME_NETWORK_CYCLE:-0} == 1 ]]; then
        grep -a 'NetworkProbe withdrawn' "$output/guest.log"
        grep -a 'NetworkProbe restored' "$output/guest.log"
    fi
    [[ $status == 0 ]] || exit "$status"
    grep -a 'NetworkProbe CoreWiFi en0=1 power=1 scan=1' "$output/guest.log"
    if [[ -n $profile_args ]]; then
        grep -a 'NetworkProbe associated step=2 address=1' "$output/guest.log"
        grep -a 'NetworkProbe disconnected step=2' "$output/guest.log"
    fi
    grep -a 'NetworkProbe online' "$output/guest.log"
    grep -a 'NetworkProbe controls=1' "$output/guest.log"
    if [[ -n ${IOSRUNTIME_NETWORK_ECHO:-} ]]; then grep -a 'NetworkProbe echo=1' "$output/guest.log"; fi
    if [[ -z $profile_args ]]; then grep -a 'posix_spawn /usr/sbin/wifid -> pid' "$output/guest.log"; fi
    grep -a 'NetworkProbe setup=1 en0=1 ipv4=1 match=1 dns=1' "$output/guest.log"
    exit 0
fi
if [[ $mode == carplay_desktop ]]; then
    # carplay-desktop-verdict:begin
    carplay_desktop_verdict() {
        local output=$1 status=$2 panel_status=$3
        local guest_log="$output/guest.log"
        grep -aE 'posix_spawn .* -> pid |DashBoard|CarPlay|RuntimeSceneHost|runtime-scene-host|CarPlayApp' "$guest_log" | tail -200 || true
        if [[ -f "$output/UIKitProbe.log" ]]; then cat "$output/UIKitProbe.log"; fi
        echo "CarPlay desktop guest status=$status logs=$output"
        if [[ $status != 0 && $status != 124 ]]; then
            tail -40 "$guest_log" >&2 || true
            return "$status"
        fi
        if [[ $panel_status != 0 ]]; then
            echo "CarPlay desktop panel validator failed status=$panel_status" >&2
            return "$panel_status"
        fi
        if grep -aEq 'guest breakpoint .*CarPlay\.app/CarPlay|\[CarPlayDesktop\] raw\.exception|dashboard\.launch\.(exception|failed)' "$guest_log"; then
            echo "CarPlay desktop main process crashed" >&2
            return 1
        fi
        if grep -aEq 'ikernel: pid [0-9]+ \(.*CarPlay\.app/CarPlay\) exits, status 0x[0-9a-fA-F]*[1-9a-fA-F][0-9a-fA-F]*' "$guest_log"; then
            echo "CarPlay desktop main process exited abnormally" >&2
            return 1
        fi
        if [[ ${IOSRUNTIME_WIRELESS_DISPLAY:-0} == 1 ]]; then
            grep -aFq 'com.apple.backboardd.virtualframebuffer|lookup-handle=' "$guest_log" || {
                echo "Wireless run missing virtual framebuffer request" >&2
                return 1
            }
            echo "Wireless run ended. Confirm received frames on the external display."
            return 0
        fi
        grep -a -q '\[CarPlayDesktop\]\[main\] desktop\.ready' "$guest_log" || { echo "CarPlay desktop missing desktop.ready evidence" >&2; return 1; }
        grep -a -q 'RuntimeSceneHost native attach pid=[0-9][0-9]* .*acknowledged=1 rendered=1' "$guest_log" || { echo "CarPlay desktop missing native attach rendered evidence" >&2; return 1; }
        grep -a -q '\[CarPlayDesktop\]\[main\] home\.loaded view=yes frame=' "$guest_log" || { echo "CarPlay desktop missing home.loaded evidence" >&2; return 1; }
        grep -a -q '\[CarPlayDesktop\]\[main\] desktop\.attached' "$guest_log" || { echo "CarPlay desktop missing desktop.attached evidence" >&2; return 1; }
        grep -a -q 'SwapEnd state:' "$guest_log" || { echo "CarPlay desktop missing SwapEnd evidence" >&2; return 1; }
        return 0
    }
    # carplay-desktop-verdict:end
    carplay_desktop_verdict "$output" "$status" "$panel_status" || exit $?
    exit 0
fi
if [[ $mode == carplay ]]; then
    grep -a '\[CarPlay\]' "$output/guest.log" || true
    if [[ $status != 0 && $status != 124 ]]; then
        tail -40 "$output/guest.log" >&2
        exit "$status"
    fi
    # carplay-bridge-verdict:begin
    if grep -a -E 'ACCTransport.*open /dev/idroid-bt failed|wifi link: cannot listen' "$output/guest.log" >&2; then
        echo 'CarPlay host bridge startup failed' >&2
        exit 1
    fi
    # carplay-bridge-verdict:end
    grep -a -q '\[CarPlay\] framework.loaded' "$output/guest.log"
    grep -a -q '\[CarPlay\] service.registered service=com.apple.carkit.service' "$output/guest.log"
    grep -a -q '\[CarPlay\] carkitd.started service=com.apple.carkit.service' "$output/guest.log"
    grep -a -q '\[CarPlay\] xpc.connected' "$output/guest.log"
    grep -a -q '\[CarPlay\] vehicle.query.completed count=' "$output/guest.log"
    grep -a -q '\[CarPlay\] service.ready' "$output/guest.log"
    completions=$(grep -a -c '\[CarPlay\] vehicle.query.completed count=' "$output/guest.log")
    [[ $completions -ge 2 ]] || { echo "CarPlay probe completed only $completions vehicle queries" >&2; exit 1; }
    echo "CarPlay probe completed $completions successful vehicle queries"
    exit 0
fi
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
