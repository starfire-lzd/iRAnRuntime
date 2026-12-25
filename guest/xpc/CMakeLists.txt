# SPDX-License-Identifier: GPL-3.0-or-later
add_library(runtime_xpc STATIC bootstrap.c listener.c)
set_target_properties(runtime_xpc PROPERTIES
    ARCHIVE_OUTPUT_DIRECTORY "${ARCHIVE_ROOT}/xpc/iphoneos-arm64e")
target_compile_options(runtime_xpc PRIVATE -std=c17 -fblocks)
