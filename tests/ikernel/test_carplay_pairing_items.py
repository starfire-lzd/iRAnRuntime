# SPDX-License-Identifier: GPL-3.0-or-later
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class PairingItems(unittest.TestCase):
    def test_wifid_providers(self):
        import plistlib
        import test_runtime_firmware as firmware_tests
        declaration = plistlib.loads((ROOT / 'guest/runtime-manager/providers.plist').read_bytes())
        inspector_type = firmware_tests.RuntimeFirmwareTest
        inspector_type.setUpClass()
        try:
            inspector = inspector_type('test_firmware_fields_and_provider_grouping')
            for has_manager in (False, True):
                with self.subTest(has_manager=has_manager):
                    services = {'wifi.one': {}, 'wifi.two': {}}
                    if has_manager: services['com.apple.wifi.manager'] = {}
                    firmware = {'wifi': {'Label': 'com.apple.wifid', 'Program': '/usr/sbin/wifid',
                                         'MachServices': services}}
                    lines, _ = inspector.inspect(firmware, declaration)
                    names = [line[2] for line in lines if line[:2] == ['NAME', 'com.apple.wifid']]
                    for service in (*services, 'com.apple.wifi.manager'):
                        self.assertEqual(names.count(service), 1)
                    env = [line[2] for line in lines if line[:2] == ['ENV', 'com.apple.wifid']]
                    self.assertIn('RUNTIME_WIFI_ITEMS=1', env)
                    self.assertIn('DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeCarPlayPairing.dylib', env)
        finally:
            inspector_type.tearDownClass()

    def test_real_item_operations(self):
        source = (ROOT / 'guest/runtime-carplay-pairing/main.m').read_text()
        source = source[:source.index('__attribute__((used))')]
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp)
            source = source.replace('/private/var/tmp/runtime-keychain.plist', str(path / 'missing' / 'items.plist'))
            source += r'''
int main(void) {
    @autoreleasepool {
        g_keychain_lock = [NSRecursiveLock new];
        g_wifi_items = YES;
        NSDictionary *item = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: @"wifi", (__bridge id)kSecAttrAccount: @"ssid",
            (__bridge id)kSecValueData: [@"secret" dataUsingEncoding:NSUTF8StringEncoding]};
        NSDictionary *query = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecReturnData: @YES};
        assert(RTKeychainAdd((__bridge CFDictionaryRef)item, NULL) == errSecSuccess);
        assert(RTKeychainAdd((__bridge CFDictionaryRef)item, NULL) == errSecDuplicateItem);
        CFTypeRef result = NULL;
        assert(RTKeychainCopyMatching((__bridge CFDictionaryRef)query, &result) == errSecSuccess);
        assert([(__bridge id)result isEqual:item[(__bridge id)kSecValueData]]);
        CFRelease(result);
        NSDictionary *update = @{(__bridge id)kSecValueData: [@"updated" dataUsingEncoding:NSUTF8StringEncoding]};
        assert(RTKeychainUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)update) == errSecSuccess);
        assert(RTKeychainCopyMatching((__bridge CFDictionaryRef)query, &result) == errSecSuccess);
        assert([(__bridge id)result isEqual:update[(__bridge id)kSecValueData]]);
        CFRelease(result);
        g_wifi_items = NO;
        assert(RTKeychainUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)item) == errSecIO);
        assert(RTKeychainDelete((__bridge CFDictionaryRef)query) == errSecIO);
        g_wifi_items = YES;
        assert(RTKeychainCopyMatching((__bridge CFDictionaryRef)query, &result) == errSecSuccess);
        assert([(__bridge id)result isEqual:update[(__bridge id)kSecValueData]]);
        CFRelease(result);
        assert(RTKeychainDelete((__bridge CFDictionaryRef)query) == errSecSuccess);
        assert(RTKeychainCopyMatching((__bridge CFDictionaryRef)query, NULL) == errSecItemNotFound);
        g_wifi_items = NO;
        assert(RTKeychainAdd((__bridge CFDictionaryRef)item, NULL) == errSecIO);
        assert(RTKeychainCopyMatching((__bridge CFDictionaryRef)query, NULL) == errSecItemNotFound);
    }
}
'''
            (path / 'test.m').write_text(source)
            subprocess.run(['clang', '-fobjc-arc', '-fblocks', '-framework', 'Foundation', '-framework', 'Security', str(path / 'test.m'), '-o', str(path / 'test')], check=True, capture_output=True)
            result = subprocess.run([str(path / 'test')], check=True, capture_output=True, text=True)
            self.assertNotIn('secret', result.stderr)
            self.assertNotIn('ssid', result.stderr)
            self.assertFalse((path / 'missing').exists())
