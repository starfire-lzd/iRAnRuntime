# SPDX-License-Identifier: GPL-3.0-or-later
add_library(RuntimeCarPlaySession SHARED main.m
    "${GUEST_ROOT}/runtime-services/carplay-prompt/prompt-protocol.c")
set_target_properties(RuntimeCarPlaySession PROPERTIES OSX_ARCHITECTURES arm64e NO_SONAME YES)
target_compile_options(RuntimeCarPlaySession PRIVATE -fobjc-arc -O1)
target_link_libraries(RuntimeCarPlaySession PRIVATE runtime_ipc_arm64e "-framework Foundation")
target_link_options(RuntimeCarPlaySession PRIVATE "-Wl,-install_name,/usr/local/lib/$<TARGET_FILE_NAME:RuntimeCarPlaySession>")
guest_sign(RuntimeCarPlaySession)
