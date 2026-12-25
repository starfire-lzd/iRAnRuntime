# SPDX-License-Identifier: GPL-3.0-or-later
add_library(RuntimeCarPlayPairing SHARED main.m)
set_target_properties(RuntimeCarPlayPairing PROPERTIES OSX_ARCHITECTURES arm64e NO_SONAME YES)
target_compile_options(RuntimeCarPlayPairing PRIVATE
    -fobjc-arc -O1 -Wno-deprecated-declarations)
target_link_libraries(RuntimeCarPlayPairing PRIVATE
    "-framework Foundation" "-framework Security")
target_link_options(RuntimeCarPlayPairing PRIVATE "-Wl,-install_name,/usr/local/lib/$<TARGET_FILE_NAME:RuntimeCarPlayPairing>")
guest_sign(RuntimeCarPlayPairing)
