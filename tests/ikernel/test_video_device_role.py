# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class VideoDeviceRoleTest(unittest.TestCase):
    def test_device_role_and_host_admission(self):
        source = (KERNEL / 'bsd.cpp').read_text()
        start = source.index('  if (unsigned codec = (avc::requested || avc::runtime_video)')
        end = source.index('  if (!strcmp(host_path, "/dev/idroid-video-encoder"))', start)
        harness = r'''
#include "avc.h"
#include <cassert>
#include <fcntl.h>
using namespace idroid;
namespace d { constexpr int EACCES_ = 13; }
struct Sys { int error; unsigned required;
  static Sys fail(int error) { return {error, 0}; }
};
const char* g_exe_path;
uint8_t reply = 0x83;
Sys open_bridge(int, const char*, int, unsigned required) {
  return {avc::admitted(reply, required) ? 0 : 16, required};
}
Sys open_device(const char* host_path, int lflags) {
'''
        checks = r'''
  return {2, 0};
}
int main() {
  const char* video[] = {avc::kRuntimeService, "--video"};
  const char* base[] = {avc::kRuntimeService};
  const char* extra[] = {avc::kRuntimeService, "--video", "unknown"};
  assert(avc::is_runtime_video(avc::kRuntimeService, 2, video));
  assert(!avc::is_runtime_video(avc::kRuntimeService, 1, base));
  assert(!avc::is_runtime_video(avc::kRuntimeService, 3, extra));
  assert(!avc::is_runtime_video("/other/runtime-services", 2, video));
  g_exe_path = avc::kRuntimeService;
  avc::runtime_video = avc::is_runtime_video(g_exe_path, 2, video);
  assert(open_device(avc::kDevice, O_RDWR).error == 0);
  assert(open_device(avc::kHevcDevice, O_RDWR).error == 0);
  assert(open_device(avc::kDevice, O_RDONLY).error == 13);
  assert(open_device(avc::kVp9Device, O_RDWR).error == 13);
  reply = 0x81;
  assert(open_device(avc::kHevcDevice, O_RDWR).error == 16);
  reply = 1;
  assert(open_device(avc::kDevice, O_RDWR).error == 16);
  avc::runtime_video = avc::is_runtime_video(g_exe_path, 1, base);
  assert(!avc::runtime_video);
  avc::requested = avc::kVideo;
  avc::registered = avc::kVideo;
  assert(open_device(avc::kDevice, O_RDWR).error == 13);
  g_exe_path = avc::kService;
  reply = 0x83;
  assert(open_device(avc::kDevice, O_RDWR).error == 0);
  avc::registered = 0;
  assert(open_device(avc::kDevice, O_RDWR).error == 13);
  avc::registered = avc::kVideo;
  g_exe_path = avc::kMacAerial;
  avc::active.mac = true;
  avc::active.aerial = true;
  reply = 0xc7;
  auto mac = open_device(avc::kHevcDevice, O_RDWR);
  assert(mac.error == 0 && mac.required == (avc::kHevc | avc::kAerial | avc::kSurfaces));
}
'''
        work = ROOT / 'build/video/kernel'
        work.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=work) as temporary:
            cpp = Path(temporary) / 'video-device.cpp'
            binary = Path(temporary) / 'video-device'
            cpp.write_text(harness + source[start:end] + checks)
            subprocess.run(['c++', '-std=c++20', '-Wall', '-Wextra', '-Werror',
                            '-I', str(KERNEL), str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_exec_replaces_video_role(self):
        source = (KERNEL / 'proc.cpp').read_text()
        start = source.index('  record_exec_image(path_buf, resolved, sizeof resolved);')
        end = source.index('  // Opt-in rootless', start)
        self.assertIn('avc::runtime_video = identity::phone() && avc::is_runtime_video(resolved, argc, argv);',
                      source[start:end])


if __name__ == '__main__':
    unittest.main()
