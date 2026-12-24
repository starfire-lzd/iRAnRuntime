# SPDX-License-Identifier: GPL-3.0-or-later
# Source with the component output path and IPC source directory.
ipc_library=${RUNTIME_IPC_LIBRARY:-}
if [ -z "$ipc_library" ]; then
    ipc_work=$(mktemp -d "$(dirname -- "$1")/runtime-ipc.XXXXXX")
    trap 'rm -rf "$ipc_work"' EXIT HUP INT TERM
    ipc_library="$ipc_work/libruntime-ipc.a"
    sh "$2/build.sh" "$ipc_library"
fi
