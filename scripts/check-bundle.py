#!/usr/bin/env python3
"""Verify a packaged app offline, including its --help command."""
import argparse
import plistlib
import re
import subprocess
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(f'Bundle check failed: {message}')


parser = argparse.ArgumentParser()
parser.add_argument('app', type=Path)
parser.add_argument('--universal', action='store_true')
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
with (args.app / 'Contents/Info.plist').open('rb') as source:
    info = plistlib.load(source)
require(info['CFBundleShortVersionString'] == (root / 'VERSION').read_text().strip(), 'VERSION mismatch')
require(re.fullmatch(r'[0-9a-f]{12,40}(-dirty)?', info['SottoGitRevision']), 'Invalid git revision')
require(info['CFBundleIdentifier'] == 'dev.sotto.app', 'Wrong bundle identifier')
require(info['CFBundleExecutable'] == 'sotto', 'Wrong executable name')
require(info['NSMicrophoneUsageDescription'], 'Missing microphone usage description')
resources = args.app / 'Contents/Resources'
require(info['CFBundleIconFile'] == 'Sotto.icns', 'Wrong app icon')
glyphs = sorted((resources / 'SottoStatus').iterdir())
require([p.name for p in glyphs] == [
    'SottoGlyphTemplate.png', 'SottoGlyphTemplate@2x.png'], 'Unexpected status artwork')
for path in [resources / 'Sotto.icns', *glyphs]:
    original = root / 'Resources' / path.relative_to(resources)
    require(path.read_bytes() == original.read_bytes(), f'{path.name} differs from source artwork')
require(not any(args.app.rglob('*.swift')), 'Design or source files must not ship')
binary = args.app / 'Contents/MacOS' / info['CFBundleExecutable']
subprocess.run(['codesign', '--verify', '--strict', str(args.app)], check=True)
if args.universal:
    arches = subprocess.check_output(['lipo', '-archs', str(binary)], text=True).split()
    require(set(arches) == {'arm64', 'x86_64'}, f'Unexpected architectures: {arches}')
subprocess.run([str(binary), '--help'], check=True, stdout=subprocess.DEVNULL)
print('Packaged app checks passed')
