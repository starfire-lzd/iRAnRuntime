# SPDX-License-Identifier: GPL-3.0-or-later

add_executable(RuntimeDisplay EXCLUDE_FROM_ALL "${GUEST_ROOT}/runtime-display/main.c")
set_target_properties(RuntimeDisplay PROPERTIES
    OSX_ARCHITECTURES arm64
    C_STANDARD 17
    C_STANDARD_REQUIRED YES)
guest_sign(RuntimeDisplay)

add_executable(RuntimeRender EXCLUDE_FROM_ALL "${GUEST_ROOT}/runtime-render/main.m")
target_compile_options(RuntimeRender PRIVATE -fobjc-arc)
target_link_libraries(RuntimeRender PRIVATE
    "-framework Foundation" "-framework CoreGraphics"
    "-framework QuartzCore" "-framework IOSurface")
guest_sign(RuntimeRender "${GUEST_ROOT}/entitlements/runtime-displayable-context.plist" DER)

add_subdirectory(runtime-carplay EXCLUDE_FROM_ALL)

add_executable(NativeLocation EXCLUDE_FROM_ALL "${GUEST_ROOT}/../tests/ikernel/native-location.m")
target_compile_options(NativeLocation PRIVATE -fobjc-arc -O0)
target_link_libraries(NativeLocation PRIVATE runtime_ipc
    "-framework Foundation" "-framework CoreLocation")
guest_sign(NativeLocation)

add_executable(NativeMotion EXCLUDE_FROM_ALL "${GUEST_ROOT}/../tests/ikernel/native-motion.m")
target_compile_options(NativeMotion PRIVATE -fobjc-arc -O0)
target_link_libraries(NativeMotion PRIVATE "-framework Foundation" "-framework CoreMotion")
guest_sign(NativeMotion)

add_executable(RuntimeTrust EXCLUDE_FROM_ALL "${GUEST_ROOT}/runtime-services/trust/main.m")
target_compile_options(RuntimeTrust PRIVATE -fblocks)
target_link_libraries(RuntimeTrust PRIVATE runtime_ipc runtime_xpc "-framework Foundation")
guest_sign(RuntimeTrust)

add_executable(idroid-dns EXCLUDE_FROM_ALL "${GUEST_ROOT}/runtime-services/dns/idroid-dns.c")
target_compile_options(idroid-dns PRIVATE -O1 -fblocks)
target_link_libraries(idroid-dns PRIVATE runtime_xpc
    "-framework CoreFoundation" "-framework SystemConfiguration")
guest_sign(idroid-dns "${GUEST_ROOT}/runtime-services/dns/idroid-dns.entitlements")
