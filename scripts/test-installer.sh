#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Read-only Installer queries and isolated checks of a temporary expansion. Never install.
set -euo pipefail
pkg="${1:?Expected Direct installer}"
scripts="$(cd "$(dirname "$0")" && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
pkgutil --expand-full "$pkg" "$stage/distribution"
python3 - "$pkg" "$stage" "$scripts" "${2:-}" <<'PY'
from pathlib import Path
import os, plistlib, shlex, subprocess, sys
import xml.etree.ElementTree as ET

pkg = Path(sys.argv[1]).resolve()
stage = Path(sys.argv[2])
postinstall = Path(sys.argv[3]) / 'microphone-installer/postinstall'
assert sys.argv[4] in ('', '--require-notarized-camera')
require_notarized_camera = sys.argv[4] == '--require-notarized-camera'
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
choices = {'app': 'ScreenSwoop', 'microphone': 'ScreenSwoopMicrophone', 'camera': 'ScreenSwoopCamera'}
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
for selection in (['microphone'], ['camera'], ['microphone', 'camera']):
    changes = stage / 'choices.plist'
    changes.write_bytes(plistlib.dumps([dict(choiceIdentifier=k, choiceAttribute='selected',
                                             attributeSetting=1) for k in selection]))
    effective = plistlib.loads(subprocess.check_output(query + ['-showChoicesAfterApplyingChangesXML', str(changes)]))
    selected = {row['choiceIdentifier'] for row in effective
                if row['choiceAttribute'] == 'selected' and row['attributeSetting'] == 1}
    assert selected == {'app', *selection}, selected

app = tree / 'ScreenSwoop.pkg/Payload/ScreenSwoop.app'
manager = tree / 'ScreenSwoopCamera.pkg/Payload/ScreenSwoop Camera.app'
extension = manager / 'Contents/Library/SystemExtensions/xyz.pan1c.remote.camera.extension.systemextension'
driver = tree / 'ScreenSwoopMicrophone.pkg/Payload/ScreenSwoopMicrophone.driver'
assert not list(app.rglob('*.systemextension')) and not list(app.rglob('*.driver'))
for name in ('ScreenSwoopMicrophone.pkg', 'ScreenSwoopCamera.pkg'):
    embedded = app / 'Contents/Resources' / name
    assert embedded.is_file()
    subprocess.run(['pkgutil', '--expand-full', str(embedded), str(stage / name)], check=True)
    assert (stage / name / 'PackageInfo').read_bytes() == (tree / name / 'PackageInfo').read_bytes()
check_refresh(stage / 'ScreenSwoopMicrophone.pkg')
if require_notarized_camera:
    for helper in (manager, stage / 'ScreenSwoopCamera.pkg/Payload/ScreenSwoop Camera.app'):
        subprocess.run(['xcrun', 'stapler', 'validate', str(helper)], check=True)
        subprocess.run(['spctl', '--assess', '--type', 'execute', '-vv', str(helper)], check=True)
        subprocess.run(['codesign', '--verify', '--strict', '--all-architectures', '--check-notarization',
                        str(helper / extension.relative_to(manager))], check=True)
for bundle in (app, manager, extension, driver):
    subprocess.run(['codesign', '--verify', '--deep', '--strict', '--all-architectures', str(bundle)], check=True)
def entitlements(bundle):
    return plistlib.loads(subprocess.check_output(['codesign', '-d', '--entitlements', '-', '--xml', str(bundle)],
                                                  stderr=subprocess.DEVNULL))
with (manager / 'Contents/Info.plist').open('rb') as fp:
    helper_info = plistlib.load(fp)
assert helper_info['LSBackgroundOnly'] is True and helper_info['ScreenSwoopCameraIPCVersion'] == 1
assert helper_info['ScreenSwoopCameraReportsReaders'] is True
assert helper_info['CFBundleExecutable'] == 'ScreenSwoopCamera'
privilege = 'com.apple.developer.system-extension.install'
assert privilege not in entitlements(app) and entitlements(manager)[privilege] is True
assert entitlements(extension)['com.apple.security.app-sandbox'] is True
groups = entitlements(extension)['com.apple.security.application-groups']
assert groups == entitlements(manager)['com.apple.security.application-groups']
with (extension / 'Contents/Info.plist').open('rb') as fp:
    extension_info = plistlib.load(fp)
assert extension_info['CMIOExtension']['CMIOExtensionMachServiceName'] in groups
with (Path(sys.argv[3]).parent / 'driver/camera/Info.plist').open('rb') as fp:
    version_info = plistlib.load(fp)
for key in ('CFBundleVersion', 'CFBundleShortVersionString'):
    assert extension_info[key] == version_info[key], 'Camera extension version must be independent of the helper'
print('Verified app-only default, individual and combined selections, bundled installers and signed components.')
PY
