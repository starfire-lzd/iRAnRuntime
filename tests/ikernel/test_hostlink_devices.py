# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class HostLinkDevicesTest(unittest.TestCase):
    def test_known_device_reports_preserve_kernel_values_and_wire_bytes(self):
        source = (KERNEL / 'hostlink/battery.cpp').read_text()
        mapping = source[source.index('bool valid_battery_report('):source.index("// The fuel gauge's readings")]
        battery = struct.pack('<I9i', 0x54424449, 73, 3, 0, 1, 275, 4200, -120, 2100, 12)
        location = struct.pack('<IddfffffQ', 0x434c4449, 31.25, -121.5, 12.5, 4.25, -1, 2.5, 180, 9876543210123)
        harness = r'''
#include "protocol.h"
#include "battery.h"
#include "sensors.h"
#include "torch-test.h"
#include <cassert>
#include <cstring>
namespace battery = idroid::battery;
namespace sensors = idroid::sensors;
namespace torch = idroid::torch;
constexpr uint32_t kBatteryMagic=HL_BATTERY_MAGIC;
namespace idroid::battery {
Report last{}; int count;
void report(const Report& value) { last=value; ++count; }
}
namespace idroid::sensors {
Report last{};
void report_location(const Report& value) { last=value; }
}
'''
        checks = r'''
int main() {
    const uint8_t battery_bytes[]={BATTERY_BYTES};
    assert(sizeof battery_bytes==HL_BATTERY_REPORT_MIN_BYTES);
    assert(apply_battery_record(battery_bytes,sizeof battery_bytes));
    assert(battery::count==1 && battery::last.percent==73 && battery::last.status==3);
    assert(battery::last.temperature==275 && battery::last.voltage==4200 && battery::last.current==-120);
    assert(battery::last.charge==2100 && battery::last.cycles==12);
    assert(!apply_battery_record(battery_bytes,sizeof battery_bytes-1));
    const uint8_t location_bytes[]={LOCATION_BYTES};
    assert(sizeof location_bytes==HL_LOCATION_REPORT_MIN_BYTES);
    assert(apply_battery_record(location_bytes,sizeof location_bytes));
    assert(sensors::last.fix.latitude==31.25 && sensors::last.fix.longitude==-121.5);
    assert(sensors::last.fix.altitude==12.5f && sensors::last.fix.vertical_accuracy==-1);
    assert(sensors::last.fix.speed==2.5f && sensors::last.fix.course==180);
    assert(sensors::last.boottime_ns==9876543210123LL);
    const uint8_t status_bytes[]={0x49,0x44,0x54,0x53,3,0,0,0,5,0,0,0,0,0,0,0x3f};
    HL_TorchStatus status{};
    assert(hl_read_TorchStatus(status_bytes,sizeof status_bytes,&status)==sizeof status_bytes);
    torch::Status device{status.magic,status.flags,status.maxStrength,status.level};
    assert(device.magic==torch::kStatusMagic && device.flags==3 && device.max_strength==5 && device.level==0.5f);
    HL_TorchRequest request{torch::kRequestMagic,2,0.0f};
    uint8_t request_bytes[HL_TORCH_REQUEST_MIN_BYTES];
    assert(hl_write_TorchRequest(request_bytes,sizeof request_bytes,&request)==sizeof request_bytes);
    const uint8_t expected_request[]={0x49,0x44,0x54,0x52,2,0,0,0,0,0,0,0};
    assert(!memcmp(request_bytes,expected_request,sizeof expected_request));
    const uint8_t volume_bytes[]={0x49,0x44,0x56,0x4c,0,0,0x40,0x3f};
    HL_Volume volume{};
    assert(hl_read_Volume(volume_bytes,sizeof volume_bytes,&volume)==sizeof volume_bytes && volume.level==0.75f);
    HL_VolumeReplay replay{HL_VOLUME_REPLAY_MAGIC,volume.level};
    uint8_t replay_bytes[HL_VOLUME_REPLAY_MIN_BYTES];
    assert(hl_write_VolumeReplay(replay_bytes,sizeof replay_bytes,&replay)==sizeof replay_bytes);
    const uint8_t expected_replay[]={0x49,0x44,0x56,0x52,0,0,0x40,0x3f};
    assert(!memcmp(replay_bytes,expected_replay,sizeof expected_replay));
    return 0;
}
'''.replace('BATTERY_BYTES', ','.join(str(value) for value in battery)).replace(
            'LOCATION_BYTES', ','.join(str(value) for value in location))
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            subprocess.run(['python3', str(ROOT / 'scripts/generate-protocol.py'),
                            '--schema', str(ROOT / 'scripts/hostlink-protocol.json'),
                            '--schema', str(ROOT / 'scripts/hostlink-devices.json'),
                            '--header', str(work / 'protocol.h')], check=True)
            (work / 'torch-test.h').write_text((KERNEL / 'torch.h').read_text().replace(
                '#include "hostlink/protocol.h"', '#include "protocol.h"'))
            (work / 'check.cpp').write_text(harness + mapping + checks)
            subprocess.run(['cc', '-std=c11', '-c', str(work / 'protocol.c'),
                            '-o', str(work / 'protocol.o')], check=True)
            result = subprocess.run(['c++', '-std=c++17', '-Wall', '-Wextra', '-Werror',
                                     '-I', str(KERNEL), str(work / 'check.cpp'), str(work / 'protocol.o'), '-o', str(work / 'check')],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(work / 'check')], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
