# SPDX-License-Identifier: GPL-3.0-or-later
set(CMAKE_OSX_DEPLOYMENT_TARGET 17.0)
add_executable(runtime-carplay EXCLUDE_FROM_ALL "${GUEST_ROOT}/runtime-carplay/main.m")
target_compile_options(runtime-carplay PRIVATE -fobjc-arc -O1)
target_link_libraries(runtime-carplay PRIVATE "-framework Foundation")
guest_sign(runtime-carplay "${GUEST_ROOT}/runtime-carplay/entitlements.plist" DER)
