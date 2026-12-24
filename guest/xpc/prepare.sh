# SPDX-License-Identifier: GPL-3.0-or-later
xpc_library=${RUNTIME_XPC_LIBRARY:-}
if [ -z "$xpc_library" ]; then
    xpc_work=$(mktemp -d "$(dirname "$1")/guest-xpc.XXXXXX")
    trap 'rm -rf "$xpc_work"' EXIT
    xpc_library="$xpc_work/libruntime_xpc.a"
    sh "$2/build.sh" "$xpc_library"
fi
