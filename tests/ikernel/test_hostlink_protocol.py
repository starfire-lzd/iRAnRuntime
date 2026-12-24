# SPDX-License-Identifier: GPL-3.0-or-later
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
HEADER = REPO / 'app/src/main/cpp/kernel/hostlink/protocol.h'
GENERATOR = REPO / 'scripts/generate-protocol.py'
SCHEMAS = sorted((REPO / 'scripts').glob('hostlink-*.json'))
CONTROL_SCHEMA = REPO / 'scripts/runtime-control.json'
spec = importlib.util.spec_from_file_location('hostlink_protocol', GENERATOR)
protocol = importlib.util.module_from_spec(spec)
spec.loader.exec_module(protocol)


class HostLinkProtocolTest(unittest.TestCase):
    def test_generated_files_match_schema(self):
        constants, messages = protocol.load_schema(SCHEMAS)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            header = root / 'protocol.h'
            java = root / 'HostLinkProtocol.java'
            command = [sys.executable, GENERATOR]
            for schema in SCHEMAS:
                command += ['--schema', schema]
            subprocess.run(command + ['--header', header, '--java', java], check=True)
            self.assertEqual(header.read_text(), HEADER.read_text())
            self.assertEqual(header.with_suffix('.c').read_text(), HEADER.with_suffix('.c').read_text())
            self.assertNotIn('static inline', header.read_text())
            self.assertNotIn('return ', header.read_text())
            self.assertIn('extern "C"', header.read_text())
            self.assertIn('uint64_t hl_get_uint(', header.read_text())
            actual = {name: int(value, 16) for name, value in re.findall(
                r'public static final int ([A-Z0-9_]+) = (0x[0-9a-f]+);', java.read_text())}
            self.assertEqual(actual, {key[3:]: value for key, value in constants.items()})
            for message in messages:
                self.assertIn(f'hl_read_{message["name"]}', header.read_text())
                self.assertIn(f'read{message["name"]}', java.read_text())
            mtime = java.stat().st_mtime_ns
            protocol.generate(SCHEMAS, header, java)
            self.assertEqual(java.stat().st_mtime_ns, mtime)

    def test_control_and_packet_sizes(self):
        values, _ = protocol.load_schema(SCHEMAS)
        for name, value in {'PANEL_INPUT_BYTES': 20, 'PANEL_OUTPUT_BYTES': 16,
                            'AUDIO_HEADER_BYTES': 16, 'AUDIO_PORT_OFFSET': 1,
                            'WIFI_PORT_OFFSET': 2, 'IAP2_PORT_OFFSET': 3}.items():
            self.assertEqual(values['HL_' + name], value, name)
        control, _ = protocol.load_schema([CONTROL_SCHEMA], 'RC')
        for name, value in {'CONTROL_MAGIC': 0x54434449, 'CONTROL_HEADER_BYTES': 16,
                            'CONTROL_LAUNCH': 1, 'CONTROL_TERMINATE': 2,
                            'CONTROL_RESULT': 3, 'CONTROL_SNAPSHOT': 4,
                            'CONTROL_MAX_BYTES': 1048576}.items():
            self.assertEqual(control['RC_' + name], value, name)
        self.assertNotEqual(control['RC_CONTROL_MAGIC'], values['HL_LOCATION_MAGIC'])
        self.assertNotIn('HL_CONTROL_MAGIC', values)
        for prefix, schema, header, java_class in (
                ('RC', CONTROL_SCHEMA, REPO / 'guest/runtime-scene-host/control-protocol.h', 'RuntimeControlProtocol'),
                ('CP', REPO / 'scripts/carplay-prompt.json',
                 REPO / 'guest/runtime-services/carplay-prompt/prompt-protocol.h', 'CarPlayPromptProtocol')):
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                protocol.generate([schema], root / header.name, root / (java_class + '.java'), prefix, java_class)
                self.assertEqual((root / header.name).read_text(), header.read_text())
                self.assertEqual((root / header.with_suffix('.c').name).read_text(), header.with_suffix('.c').read_text())
                self.assertIn(f'public final class {java_class}', (root / (java_class + '.java')).read_text())
                self.assertNotIn('HL_', (root / header.name).read_text())

    def test_motion_packet_layout_and_native_decode(self):
        constants, messages = protocol.load_schema(SCHEMAS)
        self.assertIn('#define HL_PANEL_MOTION_VECTOR_MIN_BYTES 0x00000014', HEADER.read_text())
        self.assertIn('#define HL_PANEL_DEVICE_MOTION_MIN_BYTES 0x00000030', HEADER.read_text())
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            protocol.generate(SCHEMAS, root / 'protocol.h', None)
            (root / 'motion.c').write_text(r'''#include "protocol.h"
#include <assert.h>
int main(void) {
    unsigned char bytes[48];
    HL_PanelMotionVector v = {HL_SENSOR_MAGIC, 2, 1.25f, -2.5f, 3.75f}, copy;
    assert(hl_write_PanelMotionVector(bytes, 20, &v));
    assert(hl_read_PanelMotionVector(bytes, 20, &copy));
    assert(copy.sensor == 2 && copy.x == 1.25f && copy.y == -2.5f && copy.z == 3.75f);
    assert(!hl_read_PanelMotionVector(bytes, 19, &copy));
    HL_PanelDeviceMotion d = {HL_DEVICE_MOTION_MAGIC, 1,2,3,4,5,6,7,8,9,10,0}, decoded;
    assert(hl_write_PanelDeviceMotion(bytes, 48, &d));
    assert(bytes[44] == 0 && bytes[47] == 0);
    assert(hl_read_PanelDeviceMotion(bytes, 48, &decoded));
    assert(decoded.w == 4 && decoded.rz == 7 && decoded.az == 10);
    assert(!hl_read_PanelDeviceMotion(bytes, 47, &decoded));
    return 0;
}
''')
            subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror',
                            'motion.c', 'protocol.c', '-o', 'motion'], cwd=root, check=True)
            subprocess.run([root / 'motion'], check=True)

    def test_rejects_ambiguous_schema(self):
        with tempfile.TemporaryDirectory() as directory:
            schema = Path(directory) / 'test.json'
            for document in ({'constants': {'HL_ONE_MAGIC': 1, 'HL_TWO_MAGIC': 1}},
                             {'messages': [{'name': 'Test', 'fields': [
                                 {'name': 'bytes', 'type': 'bytes', 'lengthField': 'missing'}]}]}):
                schema.write_text(json.dumps(document))
                with self.subTest(document=document), self.assertRaises(ValueError):
                    protocol.load_schema([schema])
            schema.write_text(json.dumps({'constants': {'HL_ONE': 1}}))
            with self.assertRaises(ValueError):
                protocol.load_schema([schema, schema])

    def test_c_and_java_round_trip(self):
        fields = [{'name': name, 'type': kind} for name, kind in
                  [('tiny', 'u8'), ('small', 'u16'), ('signedSmall', 'i16'),
                   ('word', 'u32'), ('signedWord', 'i32'), ('wide', 'u64'),
                   ('single', 'f32'), ('doubleValue', 'f64')]]
        fields += [{'name': 'fixed', 'type': 'bytes', 'count': 3},
                   {'name': 'length', 'type': 'u32', 'max': 16},
                   {'name': 'payload', 'type': 'bytes', 'lengthField': 'length', 'maxLength': 16}]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            schema = root / 'types.json'
            schema.write_text(json.dumps({'messages': [{'name': 'TestFields', 'fields': fields}]}))
            protocol.generate(SCHEMAS + [schema], root / 'protocol.h', root / 'HostLinkProtocol.java')
            protocol.generate([CONTROL_SCHEMA], root / 'control.h', root / 'RuntimeControlProtocol.java', 'RC', 'RuntimeControlProtocol')
            (root / 'roundtrip.c').write_text(C_ROUNDTRIP)
            (root / 'RoundTrip.java').write_text(JAVA_ROUNDTRIP)
            subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror',
                            'roundtrip.c', 'protocol.c', 'control.c', '-o', 'roundtrip'], cwd=root, check=True)
            subprocess.run(['javac', '-d', '.', 'HostLinkProtocol.java', 'RuntimeControlProtocol.java', 'RoundTrip.java'], cwd=root, check=True)
            (root / 'linkcheck.cpp').write_text(
                '#include "protocol.h"\n#include "control.h"\n'
                'int main() { unsigned char data[4]; hl_put_uint(data, 7, 4); '
                'RC_ControlResult value = {-4}; return hl_get_uint(data, 4) != 7 || '
                'rc_write_ControlResult(data, sizeof data, &value) != 4; }\n')
            subprocess.run(['cc', '-std=c11', '-c', 'protocol.c', 'control.c'], cwd=root, check=True)
            subprocess.run(['c++', '-std=c++17', 'linkcheck.cpp', 'protocol.o', 'control.o',
                            '-o', 'linkcheck'], cwd=root, check=True)
            subprocess.run([root / 'linkcheck'], check=True)
            native = subprocess.check_output([root / 'roundtrip'])
            java = subprocess.check_output(['java', '-cp', str(root), 'RoundTrip'])
            self.assertEqual(native, java)
            self.assertEqual(subprocess.check_output([root / 'roundtrip', 'read'], input=java), java)
            self.assertEqual(subprocess.check_output(['java', '-cp', str(root), 'RoundTrip', 'read'], input=native), native)


C_ROUNDTRIP = r'''
#include "protocol.h"
#include "control.h"
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    (void)argv;
    uint8_t data[256];
    const uint8_t fixed[] = {1, 2, 3}, payload[] = {'m', 'a', 'p', 0};
    HL_TestFields value = {250, 65000, -1234, 0xffffffff, -5,
        UINT64_C(0xfedcba9876543210), 1.25f, -123.5, fixed, 4, payload};
    if (argc > 1) {
        size_t length = fread(data, 1, sizeof data, stdin);
        size_t consumed = hl_read_TestFields(data, length, &value);
        RC_ControlFrame inputFrame;
        RC_ProcessRecord inputRecord;
        RC_ControlResult inputResult;
        if (!consumed || rc_read_ControlFrame(data + consumed, length - consumed, &inputFrame) != 20 ||
            inputFrame.requestId != 7 || memcmp(inputFrame.payload, "map", 4) ||
            rc_read_ProcessRecord(data + consumed + 20, length - consumed - 20, &inputRecord) != 20 ||
            inputRecord.pid != 23 || memcmp(inputRecord.bundle, "map", 4) ||
            rc_read_ControlResult(data + consumed + 40, length - consumed - 40, &inputResult) != 4 ||
            inputResult.error != -6) return 7;
        if (value.tiny != 250 ||
            value.small != 65000 || value.signedSmall != -1234 ||
            value.word != 0xffffffff || value.signedWord != -5 ||
            value.wide != UINT64_C(0xfedcba9876543210) || value.single != 1.25f ||
            value.doubleValue != -123.5 || value.fixed[2] != 3 ||
            value.length != 4 || memcmp(value.payload, "map", 4)) return 1;
    }
    uint8_t frameData[32];
    RC_ControlFrame frame = {RC_CONTROL_MAGIC, RC_CONTROL_LAUNCH, 7, 4, payload}, readFrame;
    if (rc_write_ControlFrame(frameData, sizeof frameData, &frame) != 20 ||
        rc_read_ControlFrame(frameData, 20, &readFrame) != 20 ||
        readFrame.requestId != 7 || memcmp(readFrame.payload, payload, 4) ||
        rc_read_ControlFrame(frameData, 19, &readFrame) != 0) return 2;
    frame.op = 0;
    if (rc_write_ControlFrame(frameData, sizeof frameData, &frame) != 0) return 3;
    RC_ProcessRecord record = {23, 9, 2, 4, payload}, readRecord;
    if (rc_write_ProcessRecord(frameData, sizeof frameData, &record) != 20 ||
        rc_read_ProcessRecord(frameData, 20, &readRecord) != 20 || readRecord.pid != 23 ||
        memcmp(readRecord.bundle, payload, 4)) return 4;
    RC_ControlResult result = {-6}, readResult;
    if (rc_write_ControlResult(frameData, sizeof frameData, &result) != 4 ||
        rc_read_ControlResult(frameData, 4, &readResult) != 4 || readResult.error != -6) return 5;
    uint8_t output[256];
    size_t size = hl_write_TestFields(output, sizeof output, &value);
    if (!size) return 6;
    fwrite(output, 1, size, stdout);
    frame.op = RC_CONTROL_LAUNCH;
    size = rc_write_ControlFrame(output, sizeof output, &frame);
    fwrite(output, 1, size, stdout);
    size = rc_write_ProcessRecord(output, sizeof output, &record);
    fwrite(output, 1, size, stdout);
    size = rc_write_ControlResult(output, sizeof output, &result);
    fwrite(output, 1, size, stdout);
    return 0;
}
'''

JAVA_ROUNDTRIP = r'''
import dev.iosruntime.ikernel.HostLinkProtocol;
import dev.iosruntime.ikernel.RuntimeControlProtocol;
public class RoundTrip {
    public static void main(String[] args) throws Exception {
        HostLinkProtocol.TestFields value = new HostLinkProtocol.TestFields();
        value.tiny=250; value.small=65000; value.signedSmall=-1234;
        value.word=-1; value.signedWord=-5; value.wide=0xfedcba9876543210L;
        value.single=1.25f; value.doubleValue=-123.5;
        value.fixed=new byte[]{1,2,3}; value.length=4; value.payload=new byte[]{'m','a','p',0};
        if (args.length > 0) {
            byte[] data=System.in.readAllBytes();
            value=HostLinkProtocol.readTestFields(data,0,data.length);
            int consumed=HostLinkProtocol.sizeTestFields(value);
            RuntimeControlProtocol.ControlFrame inputFrame=RuntimeControlProtocol.readControlFrame(data,consumed,data.length-consumed);
            RuntimeControlProtocol.ProcessRecord inputRecord=RuntimeControlProtocol.readProcessRecord(data,consumed+20,data.length-consumed-20);
            RuntimeControlProtocol.ControlResult inputResult=RuntimeControlProtocol.readControlResult(data,consumed+40,data.length-consumed-40);
            if(inputFrame.requestId!=7 || inputFrame.payload[2]!='p' || inputRecord.pid!=23 ||
                inputRecord.bundle[2]!='p' || inputResult.error!=-6) throw new AssertionError();
            if(value.tiny!=250 || value.small!=65000 || value.signedSmall!=-1234 ||
                value.word!=-1 || value.signedWord!=-5 || value.wide!=0xfedcba9876543210L ||
                value.single!=1.25f || value.doubleValue!=-123.5 || value.fixed[2]!=3 ||
                value.length!=4 || value.payload[2]!='p') throw new AssertionError();
        }
        HostLinkProtocol.PanelFrame frame=new HostLinkProtocol.PanelFrame();
        frame.magic=HostLinkProtocol.FRAME_MAGIC; frame.width=3; frame.height=2;
        if(HostLinkProtocol.sizePanelFrame(frame)!=40) throw new AssertionError();
        try { HostLinkProtocol.writePanelFrame(frame); throw new AssertionError(); }
        catch(IllegalArgumentException expected) {}
        frame.width=-1;
        try { HostLinkProtocol.sizePanelFrame(frame); throw new AssertionError(); }
        catch(IllegalArgumentException expected) {}
        System.out.write(HostLinkProtocol.writeTestFields(value));
        RuntimeControlProtocol.ControlFrame control=new RuntimeControlProtocol.ControlFrame();
        control.magic=RuntimeControlProtocol.CONTROL_MAGIC; control.op=RuntimeControlProtocol.CONTROL_LAUNCH;
        control.requestId=7; control.length=4; control.payload=new byte[]{'m','a','p',0};
        System.out.write(RuntimeControlProtocol.writeControlFrame(control));
        RuntimeControlProtocol.ProcessRecord record=new RuntimeControlProtocol.ProcessRecord();
        record.pid=23; record.generation=9; record.state=2; record.bundleLength=4;
        record.bundle=new byte[]{'m','a','p',0};
        System.out.write(RuntimeControlProtocol.writeProcessRecord(record));
        RuntimeControlProtocol.ControlResult result=new RuntimeControlProtocol.ControlResult(); result.error=-6;
        System.out.write(RuntimeControlProtocol.writeControlResult(result));
    }
}
'''
