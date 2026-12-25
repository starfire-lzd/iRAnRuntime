# SPDX-License-Identifier: GPL-3.0-or-later
set(service_arc_sources
    text-input/service.m
    board/service.m
    mobilegestalt/service.m
    permissions/service.m
    carplay-prompt/main.m
    carplay-prompt/sharing.m
    carplay-prompt/remote-alert.m
    acc-transport/main.m
    motion/source.m
    location/service.m
    location/source.m
    location/synchronous.m)
add_executable(RuntimeServices
    dns/idroid-dns.c
    device.c
    main.m
    builtins.m
    trust/main.m
    carplay-prompt/prompt-protocol.c
    motion/service.c
    "${HOSTLINK_DIR}/protocol.c"
    board/execution.c
    ${service_arc_sources})
set_target_properties(RuntimeServices PROPERTIES C_STANDARD 17 C_STANDARD_REQUIRED YES)
target_compile_options(RuntimeServices PRIVATE -fblocks)
target_compile_definitions(RuntimeServices PRIVATE RUNTIME_BUILTIN_SERVICE)
set_source_files_properties(${service_arc_sources} PROPERTIES COMPILE_OPTIONS -fobjc-arc)
set_source_files_properties(carplay-prompt/main.m PROPERTIES
    COMPILE_DEFINITIONS RUNTIME_PROMPT_EMBEDDED)
target_link_libraries(RuntimeServices PRIVATE runtime_xpc runtime_ipc
    "-framework Foundation" "-framework CoreFoundation"
    "-framework SystemConfiguration" "-framework CoreLocation")
guest_sign(RuntimeServices "${CMAKE_CURRENT_SOURCE_DIR}/entitlements.plist")
