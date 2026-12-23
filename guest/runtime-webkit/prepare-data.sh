#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

set -eu
root=$1
init=$2
var="$root/private/var"
etc="$root/private/etc"
if [ "$init" = 1 ] && [ -d "$var" ] &&
    [ -n "$(find "$var" -mindepth 1 ! -path "$var/tmp" -print -quit)" ]; then
    echo "--init-new-data requires a fresh guest Data directory" >&2
    exit 1
fi
# The probe uses the same system container parents and preferences directories as
# fwprep prepareData. The guest creates the containers and their metadata.
mkdir -p "$etc" "$var/tmp" "$var/keybags" "$var/containers/Shared/SystemGroup" \
    "$var/containers/Data/System" "$var/containers/Bundle/Application" \
    "$var/mobile/Library/Preferences" "$var/mobile/Library/Caches" \
    "$var/root/Library/Preferences" "$var/root/Library/Caches" \
    "$var/mobile/Containers/Temp" "$var/mobile/Containers/Data/PluginKitPlugin"
chmod 1777 "$var/tmp"
if [ ! -e "$root/etc" ]; then
    ln -s private/etc "$root/etc"
fi

# Initial system identities used by the firmware's ContainerManagerCommon configuration.
account() {
    name=$1 uid=$2 gid=$3 home=$4 login_shell=$5
    if ! grep -qs "^$name:" "$etc/master.passwd"; then
        printf '%s:*:%s:%s::0:0:%s:%s:%s\n' \
            "$name" "$uid" "$gid" "$name" "$home" "$login_shell" >> "$etc/master.passwd"
    fi
    if ! grep -qs "^$name:" "$etc/passwd"; then
        printf '%s:*:%s:%s:%s:%s:%s\n' \
            "$name" "$uid" "$gid" "$name" "$home" "$login_shell" >> "$etc/passwd"
    fi
}
group() {
    if ! grep -qs "^$1:" "$etc/group"; then
        printf '%s:*:%s:%s\n' "$1" "$2" "$3" >> "$etc/group"
    fi
}
account root 0 0 /var/root /bin/sh
account mobile 501 501 /var/mobile /bin/sh
account _installd 33 33 /var/installd /usr/bin/false
account _iconservices 276 276 /var/db/iconservices /usr/bin/false
account nobody -2 -2 /var/empty /usr/bin/false
group wheel 0 root
group mobile 501 mobile
group _installd 33 _installd
group _iconservices 276 _iconservices
group nobody -2 nobody

# Empty first-boot persona manifest as initialized by iDroid tools/fwprep/data.go.
if [ ! -e "$var/keybags/persona.kb" ]; then
    chmod 700 "$var/keybags"
    (
        umask 077
        cat > "$var/keybags/persona.kb" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>UsePersonaManifestVersion</key><integer>1</integer>
<key>UsePersonaGenerationID</key><integer>1</integer>
<key>UserPersonaDictionary</key><dict/>
</dict></plist>
PLIST
    )
fi
