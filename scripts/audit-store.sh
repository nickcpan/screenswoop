#!/usr/bin/env bash
# Verifies that ScreenSwoop Store is a sandboxed client and that Mobile has no host dependency.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="${1:-$ROOT/build/store/ScreenSwoop.app}"
FAILURES=0

pass() { echo "  [PASS] $*"; }
fail() { echo "  [FAIL] $*" >&2; FAILURES=$((FAILURES + 1)); }

echo "==> ScreenSwoop Store Compliance Audit"
echo "    Target: $APP_PATH"
echo ""

echo "[1/5] Checking the SwiftPM and XcodeGen client dependency graphs"
if python3 - "$ROOT" <<'PY'
import functools
import json
import pathlib
import subprocess
import sys

root = pathlib.Path(sys.argv[1])


@functools.lru_cache(maxsize=None)
def manifest(path):
    return json.loads(subprocess.check_output(
        ["swift", "package", "--package-path", str(path), "dump-package"],
        text=True,
    ))


def swiftpm_product(path, product, visited):
    product_node = (path, "product", product)
    if product_node in visited:
        return
    visited.add(product_node)
    package = manifest(path)
    products = {entry["name"]: entry["targets"] for entry in package["products"]}
    targets = {entry["name"]: entry for entry in package["targets"]}
    local_packages = {
        entry["identity"].lower(): pathlib.Path(entry["path"]).resolve()
        for dependency in package["dependencies"]
        for entry in dependency.get("fileSystem", [])
    }

    def visit(name):
        node = (path, "target", name)
        if node in visited:
            return
        visited.add(node)
        for dependency in targets[name]["dependencies"]:
            if "product" in dependency:
                child, package_name, *_ = dependency["product"]
                swiftpm_product(local_packages[package_name.lower()], child, visited)
            else:
                key = "target" if "target" in dependency else "byName"
                visit(dependency[key][0])

    for name in products[product]:
        visit(name)


def xcodegen_target(spec_file, target, visited):
    spec = json.loads(subprocess.check_output(
        ["xcodegen", "dump", "--spec", str(spec_file), "--type", "json"],
        text=True,
    ))

    def visit(name):
        node = (spec_file, "target", name)
        if node in visited:
            return
        visited.add(node)
        for dependency in spec["targets"][name].get("dependencies", []):
            if "target" in dependency:
                visit(dependency["target"])
            elif "package" in dependency:
                package_name = dependency["package"]
                path = (spec_file.parent / spec["packages"][package_name]["path"]).resolve()
                swiftpm_product(path, dependency.get("product", package_name), visited)

    visit(target)


def check(label, walk, path, entry):
    visited = set()
    walk(path, entry, visited)
    names = {name for _, _, name in visited}
    forbidden = sorted(name for name in names if name.startswith(
        ("SwiftDeskHost", "ScreenSwoopHost", "ScreenSwoopDirect", "ScreenSwoopUpdates")
    ))
    if forbidden:
        raise ValueError(f"{label} reaches host or Direct-only dependencies: {', '.join(forbidden)}")
    if "SwiftDeskClient" not in names:
        raise ValueError(f"{label} is missing SwiftDeskClient")
    print(f"    {label}: {', '.join(sorted(names))}")


try:
    check("Store SwiftPM", swiftpm_product, root / "app", "ScreenSwoopStore")
    check("Store XcodeGen", xcodegen_target, root / "app/project.yml", "ScreenSwoopStore")
    check("Mobile XcodeGen", xcodegen_target, root / "mobile/client.yml", "ScreenSwoop")
except (KeyError, ValueError, OSError, subprocess.CalledProcessError) as error:
    sys.exit(f"Client dependency graph check failed: {error}")
PY
then
  pass "Store and Mobile dependency graphs exclude host and Direct-only modules"
else
  fail "Dependency graph isolation check failed"
fi

echo "[2/5] Checking the Store bundle and Info.plist"
if [[ ! -d "$APP_PATH" ]]; then
  fail "Store app bundle not found at $APP_PATH (run 'make build-store' first)"
  exit 1
fi
APP_PATH="$(cd "$APP_PATH" && pwd -P)"

INFO_PLIST="$APP_PATH/Contents/Info.plist"
if ! plutil -lint "$INFO_PLIST"; then
  fail "Info.plist failed plutil lint"
  exit 1
fi

if [[ -z "$(plutil -extract LSApplicationCategoryType raw -o - "$INFO_PLIST" 2>/dev/null || true)" ]]; then
  fail "LSApplicationCategoryType missing from Store Info.plist"
fi

if [[ -z "$(plutil -extract NSMicrophoneUsageDescription raw -o - "$INFO_PLIST" 2>/dev/null || true)" ]]; then
  fail "NSMicrophoneUsageDescription missing from Store Info.plist"
fi

if [[ -z "$(plutil -extract NSCameraUsageDescription raw -o - "$INFO_PLIST" 2>/dev/null || true)" ]]; then
  fail "NSCameraUsageDescription missing from Store Info.plist"
fi

for key in NSSystemExtensionUsageDescription NSScreenCaptureUsageDescription NSAccessibilityUsageDescription NSInputMonitoringUsageDescription; do
  if plutil -extract "$key" raw -o /dev/null "$INFO_PLIST" 2>/dev/null; then
    fail "Store Info.plist contains a local permission description: $key"
  fi
done

UPDATE_RESOURCES="$(find "$APP_PATH/Contents" \( -iname '*ScreenSwoopUpdates*' -o \
  -iname 'ScreenSwoop-update.json' -o -iname 'Updates.strings' \))"
if [[ -n "$UPDATE_RESOURCES" ]]; then
  fail "Direct-only update resources found in Store bundle: $UPDATE_RESOURCES"
fi

echo "[3/5] Checking code signing and App Sandbox entitlements"
if codesign --verify --deep --strict "$APP_PATH"; then
  pass "codesign --verify --deep --strict succeeded"
else
  fail "codesign verification failed"
fi

if ENTITLEMENTS_XML="$(codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null)" &&
   python3 -c '
import plistlib
import sys

try:
    entitlements = plistlib.load(sys.stdin.buffer)
except plistlib.InvalidFileException:
    sys.exit("Signature does not contain a readable entitlement plist")
required = ("com.apple.security.app-sandbox", "com.apple.security.network.client", "com.apple.security.device.audio-input", "com.apple.security.device.camera")
forbidden = {
    "com.apple.developer.system-extension.install",
    "com.apple.security.network.server",
    "com.apple.security.cs.disable-library-validation",
    "com.apple.security.cs.allow-unsigned-executable-memory",
    "com.apple.security.cs.allow-dyld-environment-variables",
}
errors = [f"Missing or disabled: {name}" for name in required if entitlements.get(name) is not True]
errors += [
    f"Unexpected entitlement: {name}" for name in entitlements
    if name in forbidden or name.startswith("com.apple.security.temporary-exception")
]
if errors:
    sys.exit("\n".join(errors))
' <<< "$ENTITLEMENTS_XML"; then
  pass "App Sandbox and client networking enabled with no server entitlement"
else
  fail "Store entitlement check failed"
fi

echo "[4/5] Inspecting Mach-O binaries for private APIs, host code and permission requests"
FORBIDDEN_PATTERNS=(
  "CGVirtualDisplay"
  "CGSConfigureDisplayEnabled"
  "SACLockScreenImmediate"
  "SwiftDeskHost"
  "ScreenSwoopDirect"
  "ScreenSwoopHost"
  "ScreenSwoopUpdates"
  "ScreenSwoop-update.json"
  "FullHostRuntime"
  "QUICServerListener"
  "NWListener"
  "EphemeralTLSIdentity"
  "MockHost"
  "MockLoopback"
  "mockLoopback"
  "VirtualDisplayManager"
  "WindowRelocator"
  "LockScreenController"
  "LockScreenKeyboard"
  "InputInjector"
  "WindowMover"
  "CGRequestScreenCaptureAccess"
  "CGRequestListenEventAccess"
  "CGRequestPostEventAccess"
  "AXIsProcessTrustedWithOptions"
  "SCShareableContent"
  "screenswoop-reopen"
  "/bin/sh"
)

EXECUTABLE_NAME="$(plutil -extract CFBundleExecutable raw -o - "$INFO_PLIST")"
MAIN_BINARY="$APP_PATH/Contents/MacOS/$EXECUTABLE_NAME"
FOUND_MAIN=false
while IFS= read -r -d '' bin; do
  DESCRIPTION="$(file -b "$bin")"
  if [[ "$DESCRIPTION" != *Mach-O* ]]; then
    continue
  fi

  rel="${bin#"$APP_PATH"/}"
  echo "    Inspecting: $rel"
  if [[ "$bin" == "$MAIN_BINARY" ]]; then
    FOUND_MAIN=true
  elif grep -Eq 'Mach-O.*executable' <<< "$DESCRIPTION"; then
    fail "Unexpected executable in Store bundle: $rel"
  fi

  OTOOL_OUT="$(otool -L "$bin")"
  if grep -iE "PrivateFrameworks|SkyLight|login\.framework" <<< "$OTOOL_OUT" >&2; then
    fail "Private framework linked in $rel"
  fi

  NM_OUT="$(nm "$bin")"
  STR_OUT="$(strings -a "$bin")"
  for pat in "${FORBIDDEN_PATTERNS[@]}"; do
    if grep -Fq "$pat" <<< "$NM_OUT" || grep -Fq "$pat" <<< "$STR_OUT"; then
      fail "Forbidden symbol or string '$pat' found in $rel"
    fi
  done

  if grep -Eq '[[:space:]]_(dlopen|NSClassFromString|NSSelectorFromString)$' <<< "$NM_OUT"; then
    fail "Dynamic lookup symbol referenced in $rel"
  fi
done < <(find "$APP_PATH" -type f -print0)
if [[ "$FOUND_MAIN" == false ]]; then
  fail "Store bundle is missing its declared Mach-O executable: $MAIN_BINARY"
fi

# Swift runtime shims can import _dlsym. Check the Store source for calls instead.
STORE_SOURCE_DIRS=(
  "$ROOT/Packages/SwiftDeskKit/Sources/SwiftDeskCore"
  "$ROOT/Packages/SwiftDeskKit/Sources/SwiftDeskClient"
  "$ROOT/app/Sources/ScreenSwoopCommon"
  "$ROOT/app/Sources/SwiftDesk"
  "$ROOT/app/Sources/ScreenSwoopStore"
)
if grep -rnE --include='*.swift' '(^|[^[:alnum:]_])dlsym[[:space:]]*\(' "${STORE_SOURCE_DIRS[@]}"; then
  fail "Store source contains a dlsym call"
fi

echo "[5/5] Checking for nested apps, services or plugins"
EXTRA_BUNDLES="$(find "$APP_PATH/Contents" -mindepth 1 \( -name "*.app" -o -name "*.xpc" -o -name "*.plugin" -o -name "*.systemextension" -o -name "*.driver" -o -name "*.pkg" \))"
if [[ -n "$EXTRA_BUNDLES" ]]; then
  fail "Unexpected nested executable bundles found: $EXTRA_BUNDLES"
else
  pass "Store bundle contains no nested apps, services or plugins"
fi

echo ""
if [[ "$FAILURES" -gt 0 ]]; then
  echo "==> AUDIT FAILED with $FAILURES failure(s)." >&2
  exit 1
fi
echo "==> AUDIT PASSED (0 failures)."
