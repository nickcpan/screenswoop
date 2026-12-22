// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import CoreMediaIO
import Foundation

/// Shared by the host and activation helper. Only inspects device and stream metadata.
enum VirtualCameraDevice {
    private static let deviceUIDs = ["xyz.pan1c.remote.camera.device", "2078863D-B2A5-48B1-8B80-5016460C8A94"]

    // Register before the first enumeration. Polling alone can leave a long-lived
    // DAL client with the device list it saw before the extension was activated.
    private static let monitor: OSStatus = {
        var devices = address(kCMIOHardwarePropertyDevices)
        return CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &devices, .main) { _, _ in
            NotificationCenter.default.post(name: VirtualCamera.devicesDidChange, object: nil)
        }
    }()

    static func findSink() -> (CMIODeviceID, CMIOStreamID)? {
        _ = monitor
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var deviceAddress = address(kCMIOHardwarePropertyDevices)
        for device in objectIDs(system, address: &deviceAddress) {
            var uidAddress = address(kCMIODevicePropertyDeviceUID)
            var uid: Unmanaged<CFString>?
            var used: UInt32 = 0
            let status = CMIOObjectGetPropertyData(device, &uidAddress, 0, nil,
                UInt32(MemoryLayout.size(ofValue: uid)), &used, &uid)
            guard status == noErr, let uid else { continue }
            let identifier = uid.takeRetainedValue() as String
            guard deviceUIDs.contains(where: { identifier.caseInsensitiveCompare($0) == .orderedSame }) else { continue }

            var streamAddress = address(kCMIODevicePropertyStreams, scope: kCMIODevicePropertyScopeOutput)
            let outputs = objectIDs(device, address: &streamAddress)
            streamAddress = address(kCMIODevicePropertyStreams)
            let all = objectIDs(device, address: &streamAddress)
            for stream in outputs + all.filter({ !outputs.contains($0) }) {
                var directionAddress = address(kCMIOStreamPropertyDirection)
                var direction: UInt32 = 1
                if CMIOObjectGetPropertyData(stream, &directionAddress, 0, nil,
                    UInt32(MemoryLayout.size(ofValue: direction)), &used, &direction) == noErr,
                   direction == 0 {
                    return (device, stream)
                }
            }
        }
        return nil
    }

    private static func objectIDs(_ object: CMIOObjectID, address: inout CMIOObjectPropertyAddress) -> [CMIOObjectID] {
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<CMIOObjectID>.stride)
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size > 0, size.isMultiple(of: stride) else { return [] }
        var objects = [CMIOObjectID](repeating: 0, count: Int(size / stride))
        var used: UInt32 = 0
        let status = objects.withUnsafeMutableBytes { bytes in
            CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, bytes.baseAddress)
        }
        guard status == noErr, used <= size, used.isMultiple(of: stride) else { return [] }
        return Array(objects.prefix(Int(used / stride)))
    }

    private static func address(_ selector: Int, scope: Int = kCMIOObjectPropertyScopeGlobal) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: UInt32(selector), mScope: UInt32(scope),
                                  mElement: UInt32(kCMIOObjectPropertyElementMain))
    }
}
#endif
