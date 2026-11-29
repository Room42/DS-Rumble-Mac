#!/usr/bin/env python3
"""Run isolated regression tests and inspect a built launcher; never launch the game.

Usage: python3 verify.py "/private/tmp/DSBuild/Death Stranding Rumble.app"
"""
import json
import os
from pathlib import Path
import plistlib
import select
import subprocess
import sys
import tempfile
import time
from build import COMMON, SOURCE, run


def compile_test(source, binary, frameworks):
    # Tests include complete implementations and intentionally use only some
    # static entry points. Production builds retain the full warning set.
    args = COMMON + ['-fobjc-arc', '-Wno-unused-function']
    for framework in frameworks:
        args += ['-framework', framework]
    run(args + [source, '-o', binary])


def execute(args, *, env=None, expected=0):
    result = subprocess.run([str(x) for x in args], env=env, capture_output=True, text=True, timeout=15)
    if result.returncode != expected:
        raise AssertionError(f'{args}: exit {result.returncode}\n{result.stdout}\n{result.stderr}')
    return result.stdout.strip()


def pipe_test(binary, mode):
    process = subprocess.Popen([str(binary), mode], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    process.stdin.write(json.dumps({'cloudPath': '/private/tmp/unused-test-cloud'}).encode() + b'\n')
    process.stdin.flush()
    states = []
    end = time.monotonic() + 8
    buffer = b''
    try:
        while time.monotonic() < end:
            readable, _, _ = select.select([process.stdout], [], [], .1)
            if readable:
                chunk = os.read(process.stdout.fileno(), 4096)
                if not chunk:
                    break
                buffer += chunk
                while b'\n' in buffer:
                    line, buffer = buffer.split(b'\n', 1)
                    assert line.startswith(b'DS_SAVE_GUARD '), line
                    state = json.loads(line[len(b'DS_SAVE_GUARD '):])
                    states.append(state['state'])
                    if state['state'] == 'prompt':
                        assert state['canCreate'] == (mode == 'fresh'), state
                        command = {'id': state['id'], 'action': 'new' if mode == 'fresh' else 'retry'}
                        # Exercise fragmentation of a command across writes.
                        message = json.dumps(command).encode() + b'\n'
                        process.stdin.write(message[:3]); process.stdin.flush()
                        process.stdin.write(message[3:]); process.stdin.flush()
        code = process.wait(timeout=6)
        assert code == 0 and 'ready' in states, (mode, code, states, process.stderr.read().decode())
        if mode != 'recover':
            assert 'prompt' in states, (mode, states)
        return f'PASS real-pipe {mode}: {states}'
    finally:
        if process.poll() is None:
            process.kill(); process.wait()
        process.stdin.close(); process.stdout.close(); process.stderr.close()


def verify(app):
    contents = app / 'Contents'
    run(['codesign', '--verify', '--deep', '--strict', app])
    info = plistlib.loads((contents / 'Info.plist').read_bytes())
    assert info['LSMinimumSystemVersion'] == '13.3'
    binaries = [contents / 'MacOS/RumbleLauncher', contents / 'Frameworks/libSaveGuard.dylib',
                contents / 'Frameworks/libRumbleHook.dylib']
    assert 'DSOriginalExecutableSHA256' not in info, 'game build must not be locked'
    assert (contents / 'Resources/Settings.plist').exists()
    assert not (contents / 'MacOS/HDRMonitor').exists(), 'diagnostic helper should not ship'
    for binary in binaries:
        version = execute(['xcrun', 'vtool', '-show-build', binary])
        assert 'minos 13.3' in version, version
        assert execute(['lipo', '-archs', binary]) == 'arm64'
        links = execute(['otool', '-L', binary]).splitlines()[1:]
        allowed = ('/System/Library/', '/usr/lib/', '@rpath/')
        assert all(line.strip().startswith(allowed) for line in links), links
        if binary.suffix == '.dylib':
            assert execute(['otool', '-D', binary]).splitlines()[-1] == '@rpath/' + binary.name
    results = ['PASS bundle signature, arm64, macOS 13.3 targets, and system-only dependencies']
    with tempfile.TemporaryDirectory(prefix='DSLauncherTests.', dir='/private/tmp') as folder:
        out = Path(folder)
        guard = out / 'GuardTests'
        pipe = out / 'PipeTests'
        skip = out / 'StartupSkipTests'
        launcher = out / 'LauncherTests'
        rumble = out / 'DSRumbleHookTest'
        unverified = out / 'DeathStranding'
        settings = out / 'SettingsTests'
        runtime = out / 'RuntimeChecksTests'
        compile_test(SOURCE.parent / 'Tests/GuardTests.m', guard, ['Foundation', 'GameKit'])
        compile_test(SOURCE.parent / 'Tests/PipeTests.m', pipe, ['Foundation', 'GameKit'])
        compile_test(SOURCE.parent / 'Tests/StartupSkipTests.m', skip, ['Foundation', 'GameKit'])
        compile_test(SOURCE.parent / 'Tests/LauncherTests.m', launcher, ['AppKit'])
        compile_test(SOURCE.parent / 'Tests/RumbleTests.m', rumble, ['Foundation', 'CoreHaptics'])
        compile_test(SOURCE.parent / 'Tests/RumbleTests.m', unverified, ['Foundation', 'CoreHaptics'])
        compile_test(SOURCE.parent / 'Tests/SettingsTests.m', settings, ['Foundation'])
        compile_test(SOURCE.parent / 'Tests/RuntimeChecksTests.m', runtime, ['Foundation', 'GameKit'])
        results.append(execute([settings, contents / 'Resources/Settings.plist']))
        results.append(execute([runtime]))
        for case in ['discovery', 'history', 'fresh', 'retry', 'knownempty', 'error', 'hang', 'partial', 'loadfail']:
            results.append(execute([guard, case]))
        for mode in ['recover', 'retry', 'fresh', 'error']:
            results.append(pipe_test(pipe, mode))
        for malformed in [b'[]\n', b'{"cloudPath":"/private/tmp/unused"}']:
            p = subprocess.run([str(pipe)], input=malformed, capture_output=True, timeout=5)
            assert p.returncode == 78, (p.returncode, p.stderr)
        results.append('PASS malformed and incomplete initial configuration fails closed')
        results.append(execute([skip]))
        results.append(execute([launcher]))
        clean = dict(os.environ)
        clean.pop('DYLD_INSERT_LIBRARIES', None)
        clean.pop('DS_RUMBLE_HOOK_TEST', None)
        clean.pop('DS_RUMBLE_HOOK_LOG', None)
        clean.pop('DS_RUMBLE_STRENGTH', None)
        clean.pop('DS_RUMBLE_FORCE_GENERIC', None)
        results.append(execute([rumble], env=clean))
        hooked = dict(clean, DYLD_INSERT_LIBRARIES=str(contents / 'Frameworks/libRumbleHook.dylib'), DS_RUMBLE_HOOK_TEST='1')
        results.append(execute([rumble], env=hooked))
        for value in ['0', '0.5', '2', 'nan', '-1', '2.1']:
            execute([rumble], env=dict(hooked, DS_RUMBLE_STRENGTH=value))
        results.append('PASS strength scaling at 0%, 50%, 200%, and invalid-value defaults')
        library = str(contents / 'Frameworks/libRumbleHook.dylib')
        log = out / 'UnknownBuild.log'
        unknown = dict(clean, DYLD_INSERT_LIBRARIES=library, DS_RUMBLE_HOOK_LOG=str(log))
        execute([unverified], env=unknown)
        assert 'RUMBLE unavailable' in log.read_text()
        results.append('PASS unverified executable runs with unmatched rumble hooks disabled')
        execute([unverified], env=dict(unknown, DS_RUMBLE_FORCE_GENERIC='1'))
        assert 'generic-experimental' in log.read_text()
        results.append('PASS experimental generic rumble on an unverified executable')
    for result in results:
        print(result)
    print(f'{len(results)} checks passed. Actual gameplay and older macOS runtime testing are separate.')


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    verify(Path(sys.argv[1]).expanduser().resolve())
