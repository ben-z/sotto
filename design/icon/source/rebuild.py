#!/usr/bin/env python3
"""Rebuild approved icon assets offline, or check that committed exports are current."""
import argparse
import pathlib
import shutil
import subprocess
import tempfile

DESIGN = pathlib.Path(__file__).resolve().parents[1]
REPO = DESIGN.parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--check', action='store_true', help='Compare regenerated assets without changing the checkout')
args = parser.parse_args()

with tempfile.TemporaryDirectory(prefix='sotto-artwork-') as temporary:
    work = pathlib.Path(temporary)
    exports = work / 'exports'
    subprocess.run(['swift', DESIGN / 'source/build.swift'], cwd=work, check=True)
    subprocess.run(['iconutil', '-c', 'icns', 'Sotto.iconset', '-o', exports / 'Resources/Sotto.icns'], cwd=work, check=True)
    # Compile the validator with the same template image loader the menu bar uses.
    shutil.copyfile(DESIGN / 'source/validate.swift', work / 'main.swift')
    subprocess.run(['swiftc', '-swift-version', '6', 'main.swift', REPO / 'Sources/sotto/SottoStatusArtwork.swift',
                    '-o', 'validate'], cwd=work, check=True)
    subprocess.run([work / 'validate'], cwd=work, check=True)

    files = sorted(path.relative_to(exports) for path in exports.rglob('*') if path.is_file())
    outdated = []
    for path in files:
        source, target = exports / path, REPO / path
        if args.check:
            if not target.is_file() or source.read_bytes() != target.read_bytes():
                outdated.append(str(path))
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, target)
    if outdated:
        raise SystemExit('Missing or outdated generated artwork:\n' + '\n'.join(outdated))
    print(f'{"Checked" if args.check else "Updated"} {len(files)} production artwork files.')
