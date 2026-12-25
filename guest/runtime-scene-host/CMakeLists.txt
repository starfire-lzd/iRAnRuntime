# SPDX-License-Identifier: GPL-3.0-or-later
add_executable(runtime-scene-host main.m control.m remote-alert.m
    "${GUEST_ROOT}/runtime-panel-input/foreground.m"
    "${HOSTLINK_DIR}/protocol.c" control-protocol.c)
target_compile_options(runtime-scene-host PRIVATE "$<$<COMPILE_LANGUAGE:OBJC>:-fobjc-arc>" -O0)
target_link_libraries(runtime-scene-host PRIVATE runtime_ipc
    "-framework Foundation" "-framework CoreGraphics" "-framework QuartzCore")
target_link_options(runtime-scene-host PRIVATE
    "-Wl,-sectcreate,__TEXT,__info_plist,${CMAKE_CURRENT_SOURCE_DIR}/Info.plist")
set_property(TARGET runtime-scene-host APPEND PROPERTY LINK_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist")
guest_sign(runtime-scene-host "${GUEST_ROOT}/entitlements/runtime-displayable-context.plist" DER)
