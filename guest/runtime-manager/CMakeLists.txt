# SPDX-License-Identifier: GPL-3.0-or-later
add_executable(RuntimeManager main.c running-board.c firmware.c catalog.m)
set_target_properties(RuntimeManager PROPERTIES C_STANDARD 17 C_STANDARD_REQUIRED YES)
target_compile_options(RuntimeManager PRIVATE -fblocks)
target_link_libraries(RuntimeManager PRIVATE runtime_xpc
    "-framework Foundation" "-framework CoreFoundation")
guest_sign(RuntimeManager)

add_executable(runtime-installer register-applications.m)
target_compile_options(runtime-installer PRIVATE -fobjc-arc -O0)
target_link_libraries(runtime-installer PRIVATE "-framework Foundation")
guest_sign(runtime-installer "${GUEST_ROOT}/entitlements/runtime-installer.plist" DER)
