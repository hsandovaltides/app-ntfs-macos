import FSKit
import os

let log = Logger(subsystem: "com.appntfs.app.fsmodule", category: "fskit")

/// Entry point FSKit talks to: recognises NTFS partitions and hands out volumes.
final class NTFSFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    func probeResource(resource: FSResource, replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void) {
        guard let resource = resource as? FSBlockDeviceResource,
              let serial = try? BootSector.serialNumber(of: resource) else {
            replyHandler(.notRecognized, nil)
            return
        }
        // The label lives in $Volume, not the boot sector, so it takes a
        // read-only mount to show the user the name Windows gave the drive.
        let label = (try? NTFSHandle(device: BlockDevice(resource), readOnly: true)).map { handle in
            defer { _ = handle.unmount() }
            return handle.label
        } ?? ""
        replyHandler(.usable(name: label, containerID: FSContainerIdentifier(uuid: serial)), nil)
    }

    func loadResource(resource: FSResource, options: FSTaskOptions,
                      replyHandler: @escaping (FSVolume?, (any Error)?) -> Void) {
        guard let resource = resource as? FSBlockDeviceResource,
              let serial = try? BootSector.serialNumber(of: resource) else {
            replyHandler(nil, fs_errorForPOSIXError(EINVAL))
            return
        }
        containerStatus = .ready
        replyHandler(NTFSVolume(device: BlockDevice(resource), serial: serial), nil)
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions,
                        replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(nil)
    }
}

/// Just enough of the boot sector to recognise NTFS and name the container.
enum BootSector {
    /// The volume serial number, which Windows also uses to identify the
    /// volume, widened into a UUID.
    static func serialNumber(of device: FSBlockDeviceResource) throws -> UUID {
        var sector = [UInt8](repeating: 0, count: Int(device.blockSize))
        _ = try sector.withUnsafeMutableBytes { buffer in
            try device.read(into: buffer, startingAt: 0, length: buffer.count)
        }
        guard sector.count >= 512, Array(sector[3..<11]) == Array("NTFS    ".utf8) else {
            throw fs_errorForPOSIXError(EINVAL)
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes.replaceSubrange(8..<16, with: sector[0x48..<0x50])
        return bytes.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
    }
}
