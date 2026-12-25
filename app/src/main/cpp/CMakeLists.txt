# SPDX-License-Identifier: GPL-3.0-or-later

cmake_minimum_required(VERSION 3.22)
project(idroid LANGUAGES C CXX ASM)

# Android arm64 only: configure with the NDK toolchain (scripts/build.sh).
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_compile_options(-Wall -Wextra -Wno-unused-parameter -fno-exceptions -fno-rtti
                    -fno-stack-protector -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0)

# Guest callbacks execute host text with the guest's TLS and reserved x18.
# Atomic operations must not call host runtime dispatch helpers either.
set_source_files_properties(kernel/avc.cpp PROPERTIES COMPILE_OPTIONS "-ffixed-x18;-mno-outline-atomics")

add_library(runtime_ipc STATIC ipc/unix.c ipc/descriptor.c ipc/transport.cpp)
set_target_properties(runtime_ipc PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_include_directories(runtime_ipc PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})

add_executable(ikernel
  kernel/main.cpp
  kernel/avc.cpp
  kernel/log.cpp
  kernel/darwin.cpp
  kernel/diskimage.cpp
  kernel/cred.cpp
  kernel/vm.cpp
  kernel/loader.cpp
  kernel/pacga.cpp
  kernel/commpage.cpp
  kernel/counter.cpp
  kernel/path.cpp
  kernel/device_id.cpp
  kernel/identity.cpp
  kernel/signals.cpp
  kernel/isa_compat.cpp
  kernel/entry.S
  kernel/trap.cpp
  kernel/bsd.cpp
  kernel/bsd_aio.cpp
  kernel/bsd_lock.cpp
  kernel/bsd_fd.cpp
  kernel/bsd_sysctl.cpp
  kernel/bsd_proc.cpp
  kernel/bsd_fs.cpp
  kernel/bsd_net.cpp
  kernel/bsd_if.cpp
  kernel/bsd_misc.cpp
  kernel/fileport.cpp
  kernel/codesign.cpp
  kernel/mach.cpp
  kernel/mig.cpp
  kernel/ipc.cpp
  kernel/iosurface.cpp
  kernel/scaler.cpp
  kernel/gpu.cpp
  kernel/shm.cpp
  kernel/sandbox.cpp
  kernel/sem.cpp
  kernel/proc.cpp
  kernel/memobj.cpp
  kernel/iokit.cpp
  kernel/battery.cpp
  kernel/sensors.cpp
  kernel/torch.cpp
  kernel/wifi.cpp
  kernel/hostlink/protocol.c
  kernel/hostlink/tcp.cpp
  kernel/hostlink/panel.cpp
  kernel/hostlink/battery.cpp
  kernel/hostlink/wifi.cpp
  kernel/hostlink/torch.cpp
  kernel/hostlink/audio.cpp
  kernel/hostlink/bluetooth.cpp
  kernel/threads.cpp
  kernel/kevent.cpp
)
target_include_directories(ikernel PRIVATE kernel ${CMAKE_CURRENT_SOURCE_DIR})
target_link_options(ikernel PRIVATE -static)
target_link_libraries(ikernel PRIVATE runtime_ipc)

add_library(runtime_display SHARED display/display.c video/video.c network/socket-binding.c)
target_include_directories(runtime_display PRIVATE kernel)
target_link_libraries(runtime_display PRIVATE runtime_ipc android log dl)

# Package the relay as an executable in the APK's extracted native library directory.
add_executable(displayrelay display/display-relay.c)
set_target_properties(displayrelay PROPERTIES OUTPUT_NAME libdisplayrelay.so)
target_include_directories(displayrelay PRIVATE kernel)
target_link_libraries(displayrelay PRIVATE runtime_ipc)
