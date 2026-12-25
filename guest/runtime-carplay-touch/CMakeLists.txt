# SPDX-License-Identifier: GPL-3.0-or-later
add_library(RuntimeTouch SHARED main.m "${HOSTLINK_DIR}/protocol.c")
set_target_properties(RuntimeTouch PROPERTIES OSX_ARCHITECTURES arm64e NO_SONAME YES)
target_compile_options(RuntimeTouch PRIVATE -fobjc-arc -O1)
target_link_libraries(RuntimeTouch PRIVATE runtime_ipc_arm64e
    "-framework Foundation" "-framework UIKit" "-framework CoreGraphics"
    "-framework QuartzCore")
target_link_options(RuntimeTouch PRIVATE "-Wl,-install_name,/usr/local/lib/$<TARGET_FILE_NAME:RuntimeTouch>")
guest_sign(RuntimeTouch)
