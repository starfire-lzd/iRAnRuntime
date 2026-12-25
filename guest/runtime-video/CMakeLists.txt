# SPDX-License-Identifier: GPL-3.0-or-later
add_library(video SHARED encoder.m)
set_target_properties(video PROPERTIES OSX_ARCHITECTURES arm64e PREFIX "" OUTPUT_NAME H264H7 SUFFIX ".videoencoder")
target_compile_options(video PRIVATE -fobjc-arc -fvisibility=hidden -Wno-extra)
set_target_properties(video PROPERTIES NO_SONAME YES)
target_link_options(video PRIVATE -Wl,-not_for_dyld_shared_cache -Wl,-install_name,/System/Library/VideoEncoders/H264H7.videoencoder)
target_link_libraries(video PRIVATE "-framework Foundation" "-framework CoreMedia"
    "-framework CoreVideo" "-framework VideoToolbox")
guest_sign(video)
