# SPDX-License-Identifier: GPL-3.0-or-later
add_library(RuntimeCarPlayService SHARED main.m)
set_target_properties(RuntimeCarPlayService PROPERTIES OSX_ARCHITECTURES arm64e NO_SONAME YES)
target_compile_options(RuntimeCarPlayService PRIVATE -fobjc-arc -O1)
target_link_libraries(RuntimeCarPlayService PRIVATE "-framework Foundation")
target_link_options(RuntimeCarPlayService PRIVATE "-Wl,-install_name,/usr/local/lib/$<TARGET_FILE_NAME:RuntimeCarPlayService>")
guest_sign(RuntimeCarPlayService)
