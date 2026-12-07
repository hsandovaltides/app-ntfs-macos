import FSKit
import os

let log = Logger(subsystem: "cl.tides.appntfs.app.fsmodule", category: "fskit")

/// Entry point FSKit talks to: recognises NTFS partitions and hands out volumes.
final class NTFSFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations,
                            FSManageableResourceMaintenanceOperations {
    /// The device FSKit loaded. `startCheck` is handed no resource of its own.
    private var device: BlockDevice?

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
        let device = BlockDevice(resource)
        self.device = device
        containerStatus = .ready
        replyHandler(NTFSVolume(device: device, serial: serial), nil)
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions,
                        replyHandler: @escaping ((any Error)?) -> Void) {
        device = nil
        replyHandler(nil)
    }

    // MARK: - Maintenance

    /// fsck. DiskArbitration mounts a third-party module automatically only
    /// after this succeeds, running it with `-q`; that, `-n` and `-p` answer
    /// without writing whether a read-write mount would be accepted. `-y`
    /// (the app's "Reparar", or Disk Utility's First Aid) also releases a
    /// fast-startup cache, as `ntfsfix -d` did. A hibernated Windows fails
    /// either way: only shutting it down releases the volume.
    func startCheck(task: FSTask, options: FSTaskOptions) throws -> Progress {
        let repair = options.taskOptions.contains("-y")
        log.info("check \(options.taskOptions.joined(separator: " "), privacy: .public)")
        guard let device else { throw fs_errorForPOSIXError(ENODEV) }
        let progress = Progress(totalUnitCount: 1)
        // shortcut: no cancellation handler — the check is a read-only mount
        // that takes well under a second; add one if it ever does real work.
        nonisolated(unsafe) let report = (task, progress)
        DispatchQueue.global().async {
            var backend = device.makeBackend()
            let result = repair ? appntfs_repair(&backend) : appntfs_check(&backend)
            if result == EPERM {
                report.0.logMessage(repair
                    ? "Windows is hibernated. Start it and shut it down fully, then connect the drive again."
                    : "Windows is hibernated or kept this volume cached (fast startup). Repair it, or shut Windows down fully.")
            }
            report.1.completedUnitCount = 1
            report.0.didComplete(error: result == 0 ? nil : fs_errorForPOSIXError(result))
        }
        return progress
    }

    /// Formatting NTFS is out of scope.
    func startFormat(task: FSTask, options: FSTaskOptions) throws -> Progress {
        throw fs_errorForPOSIXError(ENOTSUP)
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
