#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Read-only Installer queries and isolated checks of a temporary expansion. Never install.
set -euo pipefail
pkg="${1:?Expected enterprise installer}"
scripts="$(cd "$(dirname "$0")" && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
pkgutil --expand-full "$pkg" "$stage/distribution"
python3 - "$pkg" "$stage" "$scripts" <<'PY'
from pathlib import Path
import os, plistlib, shlex, subprocess, sys
import xml.etree.ElementTree as ET

pkg = Path(sys.argv[1]).resolve()
stage = Path(sys.argv[2])
postinstall = Path(sys.argv[3]) / 'microphone-installer/postinstall'
tree = stage / 'distribution'
def check_refresh(component):
    script = component / 'Scripts/postinstall'
    assert list(script.parent.iterdir()) == [script] and os.access(script, os.X_OK)
    assert script.read_bytes() == postinstall.read_bytes()

def simulate_refresh():
    # Run only a copy of our source with the system paths replaced by fixtures.
    source = postinstall.read_text()
    binary = '/Library/Audio/Plug-Ins/HAL/ScreenSwoopMicrophone.driver/Contents/MacOS/ScreenSwoopMicrophone'
    fixture = stage / 'driver'
    refresh = stage / 'simulate'
    marker = stage / 'signal'
    assert source.count('/usr/bin/pkill') == source.count(binary) == 1
    source = source.replace('/usr/bin/pkill', shlex.quote(str(refresh))).replace(binary, shlex.quote(str(fixture)))
    refresh.write_text('#!/bin/sh\nprintf "%s\\n" "$@" >> "$MARKER"\nexit "$RESULT"\n')
    refresh.chmod(0o700)
    for volume, installed, result in (('/', False, 0), ('/Volumes/Other', True, 0), ('', True, 0),
                                      ('/', True, 0), ('/', True, 1)):
        if installed:
            fixture.touch()
        marker.unlink(missing_ok=True)
        subprocess.run(['/bin/sh', '-s', 'package', 'location', volume], input=source, text=True,
                       env={'MARKER': str(marker), 'RESULT': str(result)}, check=True, capture_output=True)
        if volume == '/' and installed:
            assert marker.read_text().splitlines() == ['-TERM', '-u', '_coreaudiod', '-x', 'coreaudiod']
        else:
            assert not marker.exists()

simulate_refresh()
choices = {'app': 'ScreenSwoop', 'microphone': 'ScreenSwoopMicrophone'}
query = ['/usr/sbin/installer', '-pkg', str(pkg), '-target', '/']
defaults = plistlib.loads(subprocess.check_output(query + ['-showChoicesXML']))[0]['childItems']
assert {row['choiceIdentifier'] for row in defaults} == set(choices)
for row in defaults:
    name = row['choiceIdentifier']
    assert row['choiceIsVisible']
    assert row['choiceIsSelected'] == (name == 'app'), row
    assert row['choiceIsEnabled'] == (name != 'app'), row
    assert row['pathsOfActivePackagesInChoice'][0].endswith('#' + choices[name] + '.pkg')
    component = tree / (choices[name] + '.pkg')
    info = ET.parse(component / 'PackageInfo').getroot()
    assert info.get('postinstall-action') == 'none'
    if name == 'microphone':
        assert info.find('scripts/postinstall').get('file') == './postinstall'
        check_refresh(component)
    else:
        assert info.find('scripts') is None and not (component / 'Scripts').exists()
    assert info.get('relocatable') == 'false'
    assert info.get('install-location') == ('/Library/Audio/Plug-Ins/HAL' if name == 'microphone' else '/Applications')
changes = stage / 'choices.plist'
changes.write_bytes(plistlib.dumps([dict(choiceIdentifier='microphone', choiceAttribute='selected',
                                         attributeSetting=1)]))
effective = plistlib.loads(subprocess.check_output(query + ['-showChoicesAfterApplyingChangesXML', str(changes)]))
selected = {row['choiceIdentifier'] for row in effective
            if row['choiceAttribute'] == 'selected' and row['attributeSetting'] == 1}
assert selected == {'app', 'microphone'}, selected
assert {component.name for component in tree.glob('*.pkg')} == {'ScreenSwoop.pkg', 'ScreenSwoopMicrophone.pkg'}

app = tree / 'ScreenSwoop.pkg/Payload/ScreenSwoop.app'
mic_package = 'ScreenSwoopMicrophone.pkg'
driver = tree / mic_package / 'Payload/ScreenSwoopMicrophone.driver'
embedded = app / 'Contents/Resources' / mic_package
assert embedded.is_file()
subprocess.run(['pkgutil', '--expand-full', str(embedded), str(stage / mic_package)], check=True)
assert (stage / mic_package / 'PackageInfo').read_bytes() == (tree / mic_package / 'PackageInfo').read_bytes()
check_refresh(stage / mic_package)
subprocess.run(['codesign', '--verify', '--deep', '--strict', '--all-architectures', str(driver)], check=True)
print('Verified enterprise installer choices and microphone driver.')
PY
bash "$scripts/test-direct-app.sh" "$stage/distribution/ScreenSwoop.pkg/Payload/ScreenSwoop.app"
