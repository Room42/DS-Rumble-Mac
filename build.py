#!/usr/bin/env python3
"""Build a standalone launcher with Apple command-line tools; no game writes.

Usage: python3 build.py /private/tmp/DSBuild
Run verify.py separately before installing or sharing the resulting app.
"""
from pathlib import Path
import shutil
import subprocess
import sys

SOURCE = Path(__file__).resolve().parent
APP_NAME = 'Death Stranding Rumble.app'
COMMON = ['xcrun', 'clang', '-arch', 'arm64', '-mmacosx-version-min=13.3',
          '-Wall', '-Wextra', '-Wno-unused-parameter', '-Wno-deprecated-declarations']


def run(args):
    subprocess.run([str(arg) for arg in args], check=True)


def compile_source(source, output, frameworks, *, arc=True, library=False):
    args = COMMON + (['-fobjc-arc'] if arc else [])
    if library:
        args += ['-dynamiclib', '-Wl,-install_name,@rpath/' + output.name]
    for framework in frameworks:
        args += ['-framework', framework]
    run(args + [SOURCE / source, '-o', output])


def build(output):
    app = output / APP_NAME
    if app.exists():
        raise SystemExit(f'Refusing to overwrite an existing app: {app}')
    for name in ['MacOS', 'Frameworks', 'Resources']:
        (app / 'Contents' / name).mkdir(parents=True, exist_ok=True)
    contents = app / 'Contents'
    # Copy bytes only: do not bring extended attributes or AppleDouble files.
    shutil.copyfile(SOURCE / 'Launcher-Info.plist', contents / 'Info.plist')
    shutil.copyfile(SOURCE / 'Assets/AppIcon.icns',
                    contents / 'Resources/AppIcon.icns')
    shutil.copyfile(SOURCE / 'Assets/Settings.plist', contents / 'Resources/Settings.plist')
    compile_source('RumbleLauncher.m', contents / 'MacOS/RumbleLauncher', ['AppKit'])
    compile_source('RumbleHook.m', contents / 'Frameworks/libRumbleHook.dylib',
                   ['Foundation', 'CoreHaptics'], arc=False, library=True)
    compile_source('SaveGuard.m', contents / 'Frameworks/libSaveGuard.dylib',
                   ['Foundation', 'GameKit'], library=True)
    for binary in [contents / 'Frameworks/libRumbleHook.dylib',
                   contents / 'Frameworks/libSaveGuard.dylib']:
        run(['codesign', '--force', '--sign', '-', binary])
    run(['codesign', '--force', '--sign', '-', app])
    run(['codesign', '--verify', '--deep', '--strict', app])
    print(app)
    return app


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    build(Path(sys.argv[1]).expanduser().resolve())
