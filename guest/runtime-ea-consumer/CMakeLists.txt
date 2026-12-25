# SPDX-License-Identifier: GPL-3.0-or-later
set(CMAKE_OSX_DEPLOYMENT_TARGET 17.0)
add_executable(runtime-ea-consumer main.m)
target_compile_options(runtime-ea-consumer PRIVATE -fobjc-arc -O1)
target_link_libraries(runtime-ea-consumer PRIVATE
    "-framework Foundation" "-framework ExternalAccessory")
guest_sign(runtime-ea-consumer)
