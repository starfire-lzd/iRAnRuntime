# SPDX-License-Identifier: GPL-3.0-or-later
cmake_minimum_required(VERSION 3.22)
project(Guest LANGUAGES C OBJC)
set(CMAKE_MACOSX_BUNDLE OFF)
set(CMAKE_C_EXTENSIONS OFF)
set(GUEST_ROOT "${CMAKE_CURRENT_SOURCE_DIR}")
set(HOSTLINK_DIR "${GUEST_ROOT}/../app/src/main/cpp/kernel/hostlink")
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${GUEST_ASSETS}")
set(CMAKE_LIBRARY_OUTPUT_DIRECTORY "${GUEST_ASSETS}")
add_compile_options(-O2 -Wall -Wextra -Werror)

function(guest_sign target)
    set(options)
    if(ARGC GREATER 1)
        set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${ARGV1}")
        list(APPEND options --entitlements "${ARGV1}")
    endif()
    if(ARGC GREATER 2)
        list(APPEND options --generate-entitlement-der)
    endif()
    add_custom_command(TARGET ${target} POST_BUILD
        COMMAND codesign --force --sign - ${options} "$<TARGET_FILE:${target}>"
        COMMAND codesign --verify --strict "$<TARGET_FILE:${target}>" VERBATIM)
endfunction()

add_subdirectory(ipc)
add_subdirectory(xpc)
add_subdirectory(runtime-video)
add_subdirectory(runtime-manager)
add_subdirectory(runtime-services)
add_subdirectory(runtime-scene-host)
add_subdirectory(runtime-ea-consumer)
add_subdirectory(runtime-carplay-touch)
add_subdirectory(runtime-carplay-pairing)
add_subdirectory(runtime-carplay-session)
add_subdirectory(runtime-carplay-service)
add_subdirectory(runtime-carplay-app)
add_subdirectory(runtime-audio)
add_custom_target(guest_main DEPENDS guest_ipc RuntimeManager RuntimeServices runtime-installer
    runtime-scene-host runtime-ea-consumer RuntimeTouch RuntimeCarPlayPairing
    RuntimeCarPlaySession RuntimeCarPlayService RuntimeCarPlayApp RuntimeAudio video)
include(cmake/Diagnostics.cmake)
add_custom_target(guest_diagnostic DEPENDS RuntimeDisplay RuntimeRender runtime-carplay
    NativeLocation NativeMotion)
