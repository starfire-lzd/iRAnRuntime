# SPDX-License-Identifier: GPL-3.0-or-later
add_library(runtime_ipc STATIC unix.c)
set_target_properties(runtime_ipc PROPERTIES
    ARCHIVE_OUTPUT_DIRECTORY "${ARCHIVE_ROOT}/ipc/iphoneos-arm64e")
