#!/usr/bin/env python3
"""While Balatro is open: ssh root@HANDHELD 'python3 -uB -' < tools/gamepad-diagnose.py
At the prompt tap only the four D-pad directions. No grabs, writes or save access.
"""
import hashlib
import os
from pathlib import Path
import select
import struct
import time
import zipfile

APP = Path('/data/store/apps/balatrobanana')


def fingerprint(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()[:16] if path.is_file() else 'missing'


for path in (Path('/proc/device-tree/model'), Path('/etc/banana/version'),
             Path('/etc/banana/build'), APP / 'VERSION'):
    print(path, path.read_text().strip('\0\n') if path.is_file() else 'missing')
print('kernel', os.uname().release, 'diagnostic override present', Path('/tmp/balatro-diag.env').exists())
for path in (Path('/usr/lib/libSDL2-2.0.so.0'), APP / 'launch.sh', APP / 'bin/love-banana',
             APP / 'compat/banana/dual.lua'):
    print(path.name, fingerprint(path))
try:
    with zipfile.ZipFile(APP / 'balatro-banana.love') as archive:
        with archive.open('banana/dual.lua') as member:
            print('embedded dual.lua', hashlib.sha256(member.read(1024 * 1024)).hexdigest()[:16])
except (OSError, KeyError, zipfile.BadZipFile) as error:
    print('archive unavailable:', error)

pads = []
for device in Path('/sys/class/input').glob('event*/device'):
    if (device / 'name').read_text().strip() == 'retrogame_joypad':
        node = Path('/dev/input') / device.parent.name
        pads.append(node)
        print(node, oct(node.stat().st_mode & 0o777), *(p.read_text().strip() for p in
              (device / 'id' / k for k in ('bustype', 'vendor', 'product', 'version'))))
if not pads:
    raise SystemExit('retrogame_joypad not found')
for proc in Path('/proc').glob('[0-9]*'):
    try:
        if os.readlink(proc / 'exe') != str(APP / 'bin/love-banana'):
            continue
        env = dict(item.split(b'=', 1) for item in (proc / 'environ').read_bytes().split(b'\0') if b'=' in item)
        for key in (b'SDL_VIDEODRIVER', b'SDL_BANANA_PANELS', b'SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS'):
            print(key.decode(), env.get(key, b'unset').decode(errors='replace'))
        mapping = env.get(b'SDL_GAMECONTROLLERCONFIG')
        if mapping and mapping in (APP / 'launch.sh').read_bytes():
            print('launcher mapping:', 'two sticks' if b'rightx:' in mapping else 'one stick')
        else:
            print('mapping:', 'custom' if mapping else 'unset')
        opened = set()
        for fd in (proc / 'fd').iterdir():
            try:
                opened.add(Path(os.readlink(fd)))
            except FileNotFoundError:
                continue  # e.g. a game asset closed while listing descriptors
        active = [node for node in pads if node in opened]
        print('open pads', [str(node) for node in active])
        break
    except (FileNotFoundError, ProcessLookupError):
        continue
    except PermissionError as error:
        raise SystemExit('Cannot inspect game process; run as root: %s' % error)
else:
    raise SystemExit('Launch Store Balatro and run again while it is open')

if len(active or pads) != 1:
    raise SystemExit('Multiple built-in pads; cannot attribute presses to one device')
node = (active or pads)[0]
event = struct.Struct('@llHHi')
with node.open('rb', buffering=0) as pad:
    print('Tap each D-pad direction now (8 seconds). Report whether focus moves.', node, flush=True)
    end = time.monotonic() + 8
    presses = 0
    while select.select([pad], [], [], max(0, end - time.monotonic()))[0]:
        data = pad.read(64 * event.size)
        if not data:
            raise SystemExit('Pad disconnected during capture')
        for _, _, kind, code, value in event.iter_unpack(data):
            if kind == 1 and 544 <= code <= 547 and value == 1:
                presses += 1
        if time.monotonic() >= end:
            break
    print('kernel D-pad presses', presses, '(not proof of in-game response)')
