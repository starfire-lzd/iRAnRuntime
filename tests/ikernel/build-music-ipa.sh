#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
python3 - "$here" "${1:-$here/../../build/music}" <<'PY'
import math
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import tempfile
import wave
from zipfile import ZipFile, ZIP_DEFLATED

here, output = Path(sys.argv[1]), Path(sys.argv[2])
output.mkdir(parents=True, exist_ok=True)
rate, duration = 44100, 8
# Original sixteen-beat arpeggios, bass lines and soft percussion at 120 BPM.
melodies = [[60,64,67,71,69,67,64,62,65,69,72,76,74,72,69,67],
            [62,65,69,72,70,69,65,64,67,70,74,77,76,74,70,69]]

def wav(path, song):
    samples = bytearray()
    for i in range(rate*duration):
        t = i/rate
        beat = int(t*2)
        local = (t*2-beat)/2
        note = melodies[song][beat % 16]
        frequency = 440*2**((note-69)/12)
        envelope = min(1,local/.012)*math.exp(-5*local)
        melody = .18*envelope*(math.sin(2*math.pi*frequency*local)+.22*math.sin(4*math.pi*frequency*local))
        bass_note = [48,45,53,55][beat//4] + song*2
        bass = .12*math.sin(2*math.pi*440*2**((bass_note-81)/12)*t)*(1-math.exp(-70*local))*math.exp(-3*local)
        kick = .11*math.sin(2*math.pi*(55*local+8*(1-math.exp(-25*local))))*math.exp(-30*local) if beat%2==0 else 0
        hat = .025*(math.sin(2*math.pi*7103*local)+math.sin(2*math.pi*9341*local))*math.exp(-65*local)
        fade = min(1,t/.012,(duration-t)/.012)
        left = max(-.95,min(.95,(melody+bass+kick+hat)*fade))
        right = max(-.95,min(.95,(melody*.94+bass+kick-hat*.7)*fade))
        samples += struct.pack('<hh', round(left*32767), round(right*32767))
    with wave.open(str(path),'wb') as audio:
        audio.setnchannels(2); audio.setsampwidth(2); audio.setframerate(rate); audio.writeframes(samples)

with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    executable = root/'RuntimeMusic'
    subprocess.run(['xcrun','--sdk','iphoneos','clang','-target','arm64-apple-ios16.0','-fobjc-arc',
                    '-Wall','-Wextra','-Werror','-framework','UIKit','-framework','Foundation',
                    '-framework','AVFoundation',str(here/'runtime-music.m'),'-o',str(executable)],check=True)
    for index in range(2): wav(root/('original-'+chr(97+index)+'.wav'),index)
    for name,bundle in [('RuntimeMusic','dev.iosruntime.probe.music'),('RuntimeMusicB','dev.iosruntime.probe.musicb')]:
        app = root/'Payload'/(name+'.app'); app.mkdir(parents=True)
        (app/name).write_bytes(executable.read_bytes()); (app/name).chmod(0o755)
        for index in range(2):
            filename='original-'+chr(97+index)+'.wav'
            (app/filename).write_bytes((root/filename).read_bytes())
        info={'CFBundleIdentifier':bundle,'CFBundleExecutable':name,'CFBundleDisplayName':name,
              'CFBundleName':name,'CFBundlePackageType':'APPL','CFBundleVersion':'2',
              'CFBundleShortVersionString':'1.1','LSRequiresIPhoneOS':True,'UIBackgroundModes':['audio'],
              'UIApplicationSceneManifest':{'UIApplicationSupportsMultipleScenes':False,
                'UISceneConfigurations':{'UIWindowSceneSessionRoleApplication':[
                  {'UISceneConfigurationName':'Music','UISceneDelegateClassName':'MusicScene'}]}}}
        (app/'Info.plist').write_bytes(plistlib.dumps(info))
        subprocess.run(['codesign','--force','--sign','-',str(app)],check=True)
        target=output/(name+'.ipa')
        with ZipFile(target,'w',ZIP_DEFLATED) as archive:
            for path in sorted(app.rglob('*')):
                if path.is_file(): archive.write(path,path.relative_to(root))
        print(target.resolve())
PY
