#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
set -euo pipefail
app="${1:?Expected ScreenSwoop.app}"
scripts="$(cd "$(dirname "$0")" && pwd)"
python3 - "$app" "$scripts/../driver/camera/Info.plist" <<'PY'
from pathlib import Path
import plistlib
import subprocess
import sys


def info(bundle):
    return plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())


def entitlements(bundle):
    data = subprocess.check_output(['codesign', '-d', '--entitlements', '-', '--xml', str(bundle)],
                                   stderr=subprocess.DEVNULL)
    return plistlib.loads(data)


app = Path(sys.argv[1])
extension_id = info(app)['CFBundleIdentifier'] + '.camera.extension'
extension = app / 'Contents/Library/SystemExtensions' / (extension_id + '.systemextension')
assert list(app.rglob('*.systemextension')) == [extension]
assert not list(app.rglob('ScreenSwoop Camera.app'))
assert {path.relative_to(app).as_posix() for path in app.rglob('*.pkg')} == {
    'Contents/Resources/ScreenSwoopMicrophone.pkg'
}
assert not list(app.rglob('*.driver'))
for bundle in (app, extension):
    subprocess.run(['codesign', '--verify', '--deep', '--strict', '--all-architectures', str(bundle)], check=True)

host_entitlements = entitlements(app)
extension_entitlements = entitlements(extension)
assert host_entitlements['com.apple.developer.system-extension.install'] is True
assert extension_entitlements['com.apple.security.app-sandbox'] is True
extension_info = info(extension)
assert extension_info['CFBundleIdentifier'] == extension_info['CFBundleExecutable'] == extension_id
service = extension_info['CMIOExtension']['CMIOExtensionMachServiceName']
for permissions in (host_entitlements, extension_entitlements):
    assert service in permissions['com.apple.security.application-groups']
version_info = plistlib.loads(Path(sys.argv[2]).read_bytes())
for key in ('CFBundleVersion', 'CFBundleShortVersionString'):
    assert extension_info[key] == version_info[key], 'The camera extension has its own version.'
PY
