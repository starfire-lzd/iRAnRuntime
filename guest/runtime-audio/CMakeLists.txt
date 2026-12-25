# SPDX-License-Identifier: GPL-3.0-or-later
set(driver "${GUEST_ASSETS}/RuntimeAudio.driver")
set(headers "${CMAKE_CURRENT_BINARY_DIR}/include")
file(MAKE_DIRECTORY "${headers}")
file(CREATE_LINK "${MAC_SDK}/System/Library/Frameworks/CoreAudio.framework/Headers"
    "${headers}/CoreAudio" SYMBOLIC)
add_library(audio_plugin SHARED plugin.c "${HOSTLINK_DIR}/protocol.c")
set_target_properties(audio_plugin PROPERTIES OSX_ARCHITECTURES arm64e PREFIX "" SUFFIX "" NO_SONAME YES
    OUTPUT_NAME RuntimeAudio LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/unsigned")
target_compile_options(audio_plugin PRIVATE -std=c11 -Wno-unused-parameter)
target_include_directories(audio_plugin PRIVATE "${headers}")
target_link_libraries(audio_plugin PRIVATE "-framework CoreFoundation")
target_link_options(audio_plugin PRIVATE
    -Wl,-install_name,/System/Library/Audio/Plug-Ins/HAL/RuntimeAudio.driver/RuntimeAudio)
set(binary "${driver}/RuntimeAudio")
add_custom_command(OUTPUT "${binary}" "${driver}/Info.plist" "${driver}/_CodeSignature/CodeResources"
    DEPENDS audio_plugin "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${driver}"
    COMMAND "${CMAKE_COMMAND}" -E copy "$<TARGET_FILE:audio_plugin>" "${binary}"
    COMMAND "${CMAKE_COMMAND}" -E copy "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist" "${driver}/Info.plist"
    COMMAND codesign --force --sign - "${driver}"
    COMMAND codesign --verify --strict "${driver}" VERBATIM)
add_custom_target(RuntimeAudio ALL DEPENDS "${binary}")
