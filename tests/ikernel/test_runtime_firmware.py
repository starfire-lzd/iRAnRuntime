"""RuntimeManager 直接读取固件声明并合并统一提供方目录。"""
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
MANAGER = ROOT / 'guest/runtime-manager'


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('clang'), '需要 macOS CoreFoundation')
class RuntimeFirmwareTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        cls.directory = pathlib.Path(cls.temporary.name)
        source = cls.directory / 'inspect.c'
        source.write_text(r'''
#include "firmware.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static const char *text(const char *value) { return value ? value : "-"; }
int main(int argc, char **argv) {
    if (argc != 4) return 2;
    FirmwareCatalog catalog;
    int error = firmware_load(argv[1], argv[2], &catalog);
    if (error) {
        if (catalog.count || catalog.jobs) return 3;
        printf("ERROR\t%d\n", error);
        return 0;
    }
    for (size_t i = 0; i < catalog.count; ++i) {
        FirmwareJob *job = &catalog.jobs[i];
        printf("JOB\t%s\t%s\t%d\t%u\t%u\t%u\t%d\t%d\t%s\t%s\t%d\n", job->label,
            text(job->program), job->supervised, job->persona.id, job->persona.uid,
            job->persona.gid, job->autostart, job->on_device, text(job->user_name), text(job->group_name), job->requires_device);
        for (size_t j = 0; j < job->argument_count; ++j) printf("ARG\t%s\t%s\n", job->label, job->arguments[j]);
        for (size_t j = 0; j < job->environment_count; ++j) printf("ENV\t%s\t%s\n", job->label, job->environment[j]);
        for (size_t j = 0; j < job->dependency_count; ++j) printf("DEP\t%s\t%s\n", job->label, job->dependencies[j]);
        for (size_t j = 0; j < job->service_count; ++j) printf("NAME\t%s\t%s\t%d\n", job->label,
            job->services[j].name, job->services[j].reset_at_close);
        CFDataRef data = CFPropertyListCreateData(NULL, job->declaration, kCFPropertyListXMLFormat_v1_0, 0, NULL);
        char path[4096];
        snprintf(path, sizeof path, "%s/%s.plist", argv[3], job->label);
        FILE *output = fopen(path, "wb");
        if (!data || !output) return 4;
        fwrite(CFDataGetBytePtr(data), 1, (size_t)CFDataGetLength(data), output);
        fclose(output);
        CFRelease(data);
    }
    firmware_free(&catalog);
    if (catalog.count || catalog.jobs) return 5;
    return 0;
}
''')
        cls.executable = cls.directory / 'inspect'
        subprocess.run(['clang', '-std=c17', '-Wall', '-Wextra', '-Werror', '-I', str(MANAGER),
                        str(source), str(MANAGER / 'firmware.c'), '-framework', 'CoreFoundation',
                        '-o', str(cls.executable)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def inspect(self, firmware, providers, fmt=plistlib.FMT_XML):
        with tempfile.TemporaryDirectory(dir=self.directory) as temporary:
            directory = pathlib.Path(temporary)
            launchd = directory / 'launchd.plist'
            declaration = directory / 'providers.plist'
            launchd.write_bytes(plistlib.dumps(firmware, fmt=fmt))
            declaration.write_bytes(plistlib.dumps(providers))
            result = subprocess.run([str(self.executable), str(launchd), str(declaration), str(directory)],
                                    check=True, text=True, capture_output=True)
            lines = [line.split('\t') for line in result.stdout.splitlines()]
            raw = {path.stem: plistlib.loads(path.read_bytes()) for path in directory.glob('*.plist')
                   if path not in (launchd, declaration)}
            return lines, raw

    def test_firmware_fields_and_provider_grouping(self):
        firmware = {'container': [{'Label': 'native.test', 'Program': '/usr/libexec/real',
            'ProgramArguments': ['custom-argv0', '--mode', 'value'],
            'UserName': 'mobile', 'GroupName': 'staff', 'EnvironmentVariables': {'A': 'old', 'B': 'kept'},
            'MachServices': {'native.one': True, 'native.two': {'ResetAtClose': True}},
            'RunAtLoad': True, 'KeepAlive': {'SuccessfulExit': False}}]}
        providers = {'FirmwareJobs': ['native.test', 'optional.absent'], 'Overrides': {
            'native.test': {'EnvironmentVariables': {'A': 'new', 'C': 'added'},
                'RuntimeArgumentsAppend': ['--mode', '-d'], 'RuntimeOnDevice': True, 'RuntimeRequiresDevice': True,
                'RuntimeDependencies': ['services'], 'RuntimeAddMachServices': {'native.alias': True}}},
            'Providers': [{'Label': 'services', 'Program': '/usr/local/bin/runtime-services',
                           'RuntimeSupervised': True, 'RuntimeAutostart': True,
                           'MachServices': {'com.apple.dnssd.service': {'ResetAtClose': True},
                                            'com.apple.trustd': {'ResetAtClose': True}}}]}
        for fmt in (plistlib.FMT_XML, plistlib.FMT_BINARY):
            with self.subTest(format=fmt):
                lines, raw = self.inspect(firmware, providers, fmt)
                jobs = {line[1]: line[2:] for line in lines if line[0] == 'JOB'}
                self.assertEqual(len(jobs), 2)
                self.assertEqual(jobs['native.test'], ['/usr/libexec/real', '0', '1000', '501', '501', '0', '1', 'mobile', 'staff', '1'])
                self.assertEqual(jobs['services'][0:2], ['/usr/local/bin/runtime-services', '1'])
                self.assertEqual(jobs['services'][5:7], ['1', '0'])
                self.assertEqual({tuple(line[2:]) for line in lines if line[:2] == ['NAME', 'services']},
                                 {('com.apple.dnssd.service', '1'), ('com.apple.trustd', '1')})
                self.assertEqual([line[2] for line in lines if line[:2] == ['ARG', 'services']],
                                 ['/usr/local/bin/runtime-services'])
                self.assertEqual([line[2] for line in lines if line[:2] == ['DEP', 'native.test']], ['services'])
                self.assertEqual([line[2] for line in lines if line[:2] == ['ARG', 'native.test']],
                                 ['custom-argv0', '--mode', 'value', '-d'])
                self.assertEqual({line[2] for line in lines if line[:2] == ['ENV', 'native.test']},
                                 {'A=new', 'B=kept', 'C=added'})
                self.assertEqual({tuple(line[2:]) for line in lines if line[:2] == ['NAME', 'native.test']},
                                 {('native.one', '0'), ('native.two', '1'), ('native.alias', '0')})
                self.assertEqual(raw['native.test']['KeepAlive'], {'SuccessfulExit': False})
                self.assertTrue(raw['native.test']['RunAtLoad'])

    def test_video_probe_provider(self):
        job = plistlib.loads((ROOT / 'tests/video/provider.plist').read_bytes())
        providers = plistlib.loads((MANAGER / 'providers.plist').read_bytes())
        providers['Providers'].append(job)
        firmware = [{'Label': name, 'Program': '/usr/libexec/' + name}
                    for name in providers['FirmwareJobs']]
        lines, _ = self.inspect(firmware, providers)
        label = 'dev.iosruntime.video'
        args = [line[2] for line in lines if line[:2] == ['ARG', label]]
        self.assertEqual(args, ['/usr/local/bin/runtime-services', '--video'])
        record, = [line for line in lines if line[:2] == ['JOB', label]]
        self.assertEqual(record[2:4], [args[0], '0'])
        self.assertEqual(record[7:9], ['0', '0'])
        self.assertEqual(record[-1], '0')
        names = [line[2:] for line in lines if line[:2] == ['NAME', label]]
        self.assertCountEqual(names, [['com.apple.coremedia.videocodecd.' + suffix, '1']
                                      for suffix in ('compressionsession', 'decompressionsession.xpc',
                                                     'decompressionsession')])

    def test_official_declaration_is_mode_independent(self):
        providers = plistlib.loads((MANAGER / 'providers.plist').read_bytes())
        firmware = [{'Label': label, 'ProgramArguments': ['/usr/libexec/' + label],
                     'MachServices': {label: {'ResetAtClose': True}}} for label in providers['FirmwareJobs']]
        lines, raw = self.inspect(firmware, providers)
        jobs = {line[1]: line[2:] for line in lines if line[0] == 'JOB'}
        self.assertEqual(jobs['com.apple.CarPlayApp'][0], '-')
        self.assertFalse(any(line[:2] == ['ARG', 'com.apple.CarPlayApp'] for line in lines))
        self.assertEqual(jobs['dev.iosruntime.scene-host'][5:7], ['1', '0'])
        for label in ('com.apple.configd', 'com.apple.wifid', 'com.apple.airplayd', 'com.apple.audiomxd'):
            self.assertEqual(jobs[label][5:7], ['0', '1'])
        self.assertEqual(jobs['dev.iosruntime.services'][0:2], ['/usr/local/bin/runtime-services', '1'])
        self.assertEqual(jobs['dev.iosruntime.services'][5:7], ['1', '0'])
        self.assertNotIn('com.apple.dnssd.service', jobs)
        self.assertNotIn('com.apple.trustd', jobs)
        names = {line[2]: (line[1], line[3]) for line in lines if line[0] == 'NAME'}
        self.assertEqual(names['com.apple.dnssd.service'], ('dev.iosruntime.services', '1'))
        self.assertEqual(names['com.apple.trustd'], ('dev.iosruntime.services', '1'))
        self.assertNotIn('dev.iosruntime.motion', names)
        self.assertNotIn('dev.iosruntime.motion', jobs)
        for label in ('com.apple.audiomxd', 'com.apple.mediaremoted', 'com.apple.mediaplaybackd'):
            self.assertEqual(jobs[label][9], '0', label)
        self.assertEqual(raw['com.apple.pluginkit.pkd']['RuntimePersona'], [1000, 501, 501])
        self.assertFalse(raw['com.apple.extensionkitservice'].get('RuntimeRequiresDevice', False))
        self.assertEqual(jobs['com.apple.configd'][9], '1')
        self.assertEqual(jobs['dev.iosruntime.services'][9], '0')
        for name in ('com.apple.runningboard', 'com.apple.mobilegestalt.xpc',
                     'com.apple.tccd',
                     'com.apple.remote-text-editing-legacy'):
            self.assertNotIn(name, jobs)
            self.assertEqual(names[name], ('dev.iosruntime.services', '1'))
        for name in ('com.apple.locationd.registration', 'com.apple.locationd.synchronous'):
            self.assertNotIn(name, jobs)
            self.assertEqual(names[name], ('dev.iosruntime.services', '0'))
        for label in ('com.apple.nehelper', 'com.apple.rapportd', 'com.apple.securityd',
                      'com.apple.powerd', 'com.apple.carkitd', 'com.apple.accessoryd',
                      'com.apple.extensionkitservice', 'com.apple.coreaccessories.ACCCarPlayService'):
            self.assertEqual(jobs[label][5:7], ['0', '0'])
        self.assertFalse(any(line[0] == 'DEP' for line in lines))
        self.assertEqual(raw['com.apple.containermanagerd']['RuntimePersona'], [1000, 0, 0])
        self.assertIn('-d', [line[2] for line in lines if line[:2] == ['ARG', 'com.apple.configd']])

    def test_invalid_job_does_not_leave_partial_catalog(self):
        providers = {'FirmwareJobs': [], 'Overrides': {}, 'Providers': [
            {'Label': 'good', 'Program': '/usr/local/bin/runtime-services', 'MachServices': {'good': True}},
            {'Label': 'bad', 'MachServices': {'bad': True}}]}
        lines, raw = self.inspect([], providers)
        self.assertEqual(lines[0][0], 'ERROR')
        self.assertEqual(raw, {})

    def test_program_only_and_explicit_persona(self):
        providers = {'FirmwareJobs': ['one'], 'Overrides': {'one': {'RuntimePersona': [1000, 33, 33]}}, 'Providers': []}
        lines, _ = self.inspect([{'Label': 'one', 'Program': '/usr/bin/one', 'MachServices': {'one': True}}], providers)
        job = next(line for line in lines if line[0] == 'JOB')
        self.assertEqual(job[4:7], ['1000', '33', '33'])
        self.assertIn(['ARG', 'one', '/usr/bin/one'], lines)

    def test_mach_names_have_one_provider(self):
        firmware = [{'Label': 'first', 'Program': '/usr/bin/first', 'MachServices': {'shared': True, 'kept': True}},
                    {'Label': 'second', 'Program': '/usr/bin/second', 'MachServices': {'shared': True, 'override': True}},
                    {'Label': 'removed', 'Program': '/usr/bin/removed', 'MachServices': {'override': True}}]
        providers = {'FirmwareJobs': ['first', 'second', 'removed'], 'Overrides': {}, 'Providers': [
            {'Label': 'services', 'Program': '/usr/local/bin/runtime-services', 'MachServices': {'override': True}}]}
        lines, _ = self.inspect(firmware, providers)
        names = {line[2]: line[1] for line in lines if line[0] == 'NAME'}
        self.assertEqual(names, {'shared': 'first', 'kept': 'first', 'override': 'services'})
        self.assertEqual({line[1] for line in lines if line[0] == 'JOB'}, {'first', 'services'})
        providers['Providers'].append({'Label': 'conflict', 'Program': '/usr/local/bin/conflict', 'MachServices': {'override': True}})
        lines, _ = self.inspect(firmware, providers)
        self.assertEqual(lines[0][0], 'ERROR')
