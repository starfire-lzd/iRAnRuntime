# SPDX-License-Identifier: GPL-3.0-or-later
"""Read the main application in an IPA and name its Android host."""
import plistlib
import re
import struct
import sys
import xml.etree.ElementTree as ET
from zipfile import ZipFile


def application(archive):
    for name in archive.namelist():
        if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', name):
            info = plistlib.loads(archive.read(name))
            return name[:-len('Info.plist')], info
    raise SystemExit('Expected Payload/<application>.app/Info.plist in the IPA')


def host_id(info):
    identifier = info.get('CFBundleIdentifier', '')
    if not re.fullmatch(r'[a-zA-Z0-9.-]+', identifier):
        raise SystemExit('Missing or invalid CFBundleIdentifier')
    # Bundle identifiers are case-insensitive. Preserve separators so apps
    # with different identifiers do not share Documents or preferences.
    return 'ipa_' + identifier.lower().replace('-', '_h').replace('.', '_d')


def manifest(info):
    android = 'http://schemas.android.com/apk/res/android'
    ET.register_namespace('android', android)
    root = ET.parse('tools/legacy-android/AndroidManifest.xml').getroot()
    root.set('package', 'dev.iosruntime.' + host_id(info))
    app = root.find('application')
    label = info.get('CFBundleDisplayName') or info.get('CFBundleName') or info['CFBundleExecutable']
    app.set(f'{{{android}}}label', 'iOSRuntime ' + label.replace("'", "\\'"))
    app.find('activity').set(f'{{{android}}}name', 'dev.iosruntime.counter.Main')
    return ET.tostring(root, encoding='unicode')


def arm64(data, name, allow_arm64e=False):
    """Read the arm64 slice described by mach-o/fat.h and mach-o/loader.h."""
    if data[:4] in (b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
        count, = struct.unpack_from('>I', data, 4)
        arch = struct.Struct('>IIQQII' if data[3] == 0xbf else '>IIIII')
        for i in range(count):
            cpu, subtype, offset, length, *_ = arch.unpack_from(data, 8 + i * arch.size)
            if cpu == 0x100000c and (subtype & 0xffffff) != 2:
                data = data[offset:offset+length]
                break
    if len(data) < 32 or struct.unpack_from('<II', data) != (0xfeedfacf, 0x100000c):
        raise SystemExit(f'{name}: expected an arm64 Mach-O for iOS')
    if (struct.unpack_from('<I', data, 8)[0] & 0xffffff) == 2 and not allow_arm64e:
        raise SystemExit(f'{name}: arm64e-only images are not supported')
    pos = 32
    for _ in range(struct.unpack_from('<I', data, 16)[0]):
        cmd, length = struct.unpack_from('<II', data, pos)
        if cmd in (0x21, 0x2c) and struct.unpack_from('<I', data, pos+16)[0]:
            raise SystemExit(f'{name}: encrypted Mach-O, supply an unencrypted iOS build')
        if cmd == 0x32 and struct.unpack_from('<I', data, pos+8)[0] != 2:
            raise SystemExit(f'{name}: expected an iOS device build')
        pos += length
    return data


if __name__ == '__main__':
    with ZipFile(sys.argv[1]) as archive:
        _, info = application(archive)
        print(manifest(info) if '--manifest' in sys.argv else host_id(info))
