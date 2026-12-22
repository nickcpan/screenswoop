// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation

/// Direct only. The privileged operation accepts no path, argument, or executable
/// supplied by the caller. macOS presents its own authorization dialog.
enum MicrophoneRemoval {
    static let script = #"""
    do shell script "set -eu
    cd -P /Library/Audio/Plug-Ins/HAL
    [ \"$PWD\" = /Library/Audio/Plug-Ins/HAL ] || exit 1
    driver=ScreenSwoopMicrophone.driver
    [ ! -L $driver ] && [ -d $driver ] || exit 1
    [ ! -L $driver/Contents ] && [ ! -L $driver/Contents/Info.plist ] || exit 1
    [ \"$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - $driver/Contents/Info.plist)\" = xyz.pan1c.remote.microphone.driver ] || exit 1
    /bin/rm -R ./ScreenSwoopMicrophone.driver
    /usr/sbin/pkgutil --forget xyz.pan1c.remote.microphone.pkg >/dev/null 2>&1 || true
    /usr/bin/pkill -TERM -u _coreaudiod -x coreaudiod || [ $? = 1 ]" with administrator privileges
    """#

    static func run() async -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            task.terminationHandler = { process in
                continuation.resume(returning: process.terminationReason == .exit && process.terminationStatus == 0)
            }
            do { try task.run() }
            catch { continuation.resume(returning: false) }
        }
    }
}
