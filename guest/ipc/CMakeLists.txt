# SPDX-License-Identifier: GPL-3.0-or-later
add_library(runtime_ipc STATIC unix.c)
set_target_properties(runtime_ipc PROPERTIES
    ARCHIVE_OUTPUT_DIRECTORY "${ARCHIVE_ROOT}/ipc/iphoneos-arm64")
add_library(runtime_ipc_arm64e STATIC unix.c)
set_target_properties(runtime_ipc_arm64e PROPERTIES
    OSX_ARCHITECTURES arm64e
    OUTPUT_NAME runtime_ipc
    ARCHIVE_OUTPUT_DIRECTORY "${ARCHIVE_ROOT}/ipc/iphoneos-arm64e")
add_custom_target(guest_ipc DEPENDS runtime_ipc runtime_ipc_arm64e)
