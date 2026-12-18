#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

die() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'USAGE'
Usage: ANDROID_SERIAL=SERIAL deploy-root.sh shell (--root DIR | --ipsw FILE | --from-package PACKAGE)
       ANDROID_SERIAL=SERIAL deploy-root.sh app   (--root DIR | --ipsw FILE | --from-package PACKAGE)

App mode uses the installed dev.androidruntime.ikernel debug package.
--root takes a prepared iDroid root with a patched cache and IOKit registry.
--ipsw takes a local iPhone14,7 iOS 27.2.1 (24B156) restore file.
--from-package copies dyld, the shared cache and ICU data from files/root
    of a debuggable package on the same device. Append --system-resources
    to include UIKit, IOKit, fonts, WebKit and cfprefsd resources.
IKERNEL_BIN and FWPREP_ANDROID
can point to prebuilt Android arm64 binaries.
USAGE
}

if [[ ${1:-} == --help ]]; then
    usage
    exit 0
fi
system_resources=0
if [[ $# == 4 && $2 == --from-package && $4 == --system-resources ]]; then
    system_resources=1
elif [[ $# != 3 ]]; then
    usage >&2
    exit 2
fi
mode=$1
case "$mode" in
    shell)
        destination=${IOSRUNTIME_DEVICE_ROOT:-/data/local/tmp/iosruntime-ikernel}
        [[ $destination =~ ^/data/local/tmp/iosruntime-[a-zA-Z0-9._-]+$ ]] ||
            die "Expected a shell destination under /data/local/tmp/iosruntime-*" ;;

    app)
        package=dev.androidruntime.ikernel
        destination=/data/user/0/$package/files/iosruntime-ikernel ;;
    *) die "Target must be shell or app" ;;
esac

source_path=$3
case "$2" in
    --root)
        [[ -f $source_path/System/Library/Caches/idroid/registry.bin ]] ||
            die "Expected a prepared iDroid root with registry.bin: $source_path"
        cache=System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e
        [[ -f $source_path/private/preboot/Cryptexes/OS/$cache || -f $source_path/System/Cryptexes/OS/$cache ]] ||
            die "Prepared root is missing its arm64e dyld shared cache: $source_path" ;;
    --ipsw) [[ -f $source_path ]] || die "Expected a local IPSW file: $source_path" ;;
    --from-package)
        [[ $source_path =~ ^[a-zA-Z0-9_]+(\.[a-zA-Z0-9_]+)+$ ]] || die "Expected the source package name" ;;
    *) die "Specify --root DIR, --ipsw FILE or --from-package PACKAGE" ;;
esac

: "${ANDROID_SERIAL:?Set ANDROID_SERIAL to the target device serial}"
repo=$(cd "$(dirname "$0")/../.." && pwd)
ikernel=${IKERNEL_BIN:-"$repo/app/build/ikernel/ikernel"}
fwprep=${FWPREP_ANDROID:-"$repo/build/android/fwprep"}
[[ -f $ikernel ]] || die "Build ikernel with ./gradlew :app:buildIkernel or set IKERNEL_BIN"
if [[ $2 != --from-package ]]; then
    if [[ ! -f $fwprep && -z ${FWPREP_ANDROID:-} ]]; then
        "$repo/scripts/build-fwprep.sh" android
    fi
    [[ -f $fwprep ]] || die "Android fwprep binary missing: $fwprep"
fi

remote() {
    if [[ $mode == shell ]]; then
        adb -s "$ANDROID_SERIAL" shell -T "$1"
    else
        adb -s "$ANDROID_SERIAL" shell -T "run-as $package sh -c '$1'"
    fi
}

stage=$destination.staging
remote "test ! -e $destination && mkdir -p ${destination%/*} && mkdir $stage" ||
    die "Cannot create $stage. Check the target and whether a deployment already exists."
cleanup() { remote "rm -rf $stage" || true; }
trap cleanup EXIT
remote "cat > $stage/ikernel && chmod 755 $stage/ikernel" < "$ikernel"
if [[ $2 != --from-package ]]; then
    remote "cat > $stage/fwprep && chmod 755 $stage/fwprep" < "$fwprep"
fi
if [[ $2 == --ipsw ]]; then
    remote "cat > $stage/restore.ipsw" < "$source_path"
    remote "$stage/fwprep install -device iPhone14,7 -local-ipsw -firmware $stage/firmware -root $stage/root -ikernel $stage/ikernel < $stage/restore.ipsw"
    remote "rm -rf $stage/firmware $stage/restore.ipsw"
elif [[ $2 == --from-package ]]; then
    cryptex=private/preboot/Cryptexes/OS
    remote "mkdir -p $stage/root/System/Cryptexes $stage/root/$cryptex/System/Library/Caches $stage/root/private/var/tmp"
    extract=tar
    if [[ $mode == app ]]; then
        extract="run-as $package tar"
    fi
    copy_system() {
        local source_dir=$1 destination_dir=$2
        shift 2
        remote "mkdir -p $destination_dir"
        adb -s "$ANDROID_SERIAL" shell -T "set -o pipefail
            run-as $source_path tar -cf - -C $source_dir $* |
                $extract -xof - -C $destination_dir
        "
    }
    copy_system files/root "$stage/root" usr/lib/dyld usr/share/icu
    cryptex_src=files/root/System/Cryptexes/OS
    cryptex_dst=$stage/root/$cryptex
    copy_system "$cryptex_src/System/Library/Caches" "$cryptex_dst/System/Library/Caches" com.apple.dyld
    if [[ $system_resources == 1 ]]; then
        extensions=(GPUExtension NetworkingExtension WebContentExtension
                    WebContentEnhancedSecurityExtension WebContentCaptivePortalExtension)
        extension_paths=()
        for extension in "${extensions[@]}"; do
            extension_paths+=("System/Library/ExtensionKit/Extensions/$extension.appex")
        done
        copy_system files/root "$stage/root" \
            System/Library/Frameworks/{UIKit,QuartzCore,CoreText,CarPlay,WebKit}.framework \
            System/Library/PrivateFrameworks/{UIKitCore,CoreUI,CoreMaterial,CoreMaterial3D,MaterialKit,CoreEmoji,BackBoardServices,FrontBoardServices,FontServices,WebKitLegacy}.framework \
            System/Library/CoreServices/SystemVersion.plist System/Library/Fonts \
            System/Library/FeatureFlags \
            System/Library/BackBoard/EventProcessorConfiguration.plist \
            System/Library/HIDPlugins/ServicePlugins/IOHIDEventServicePlugin.plugin \
            System/Library/Caches/idroid usr/share/langid usr/sbin/cfprefsd "${extension_paths[@]}"
        copy_system "$cryptex_src" "$cryptex_dst" \
            usr/lib/libobjc-trampolines.dylib \
            System/Library/Frameworks/WebKit.framework \
            System/Library/PrivateFrameworks/WebKitLegacy.framework "${extension_paths[@]}"
    fi
    remote "ln -s ../../$cryptex $stage/root/System/Cryptexes/OS &&
        ln -s private/var $stage/root/var && ln -s private/var/tmp $stage/root/tmp"
else
    remote "mkdir $stage/root"
    COPYFILE_DISABLE=1 tar -cf - -C "$source_path" . |
        remote "tar -xof - -C $stage/root"
    remote "$stage/fwprep data -root $stage/root -ikernel $stage/ikernel"
fi
remote "mv $stage $destination"
trap - EXIT
printf 'Deployed ikernel and root to %s\n' "$destination"
