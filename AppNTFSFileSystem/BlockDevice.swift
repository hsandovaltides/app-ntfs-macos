import FSKit

/// Hands the bridge's sector-aligned I/O to FSKit's block device. The backend
/// struct carries an unretained pointer to this object, so the owner keeps it
/// alive for as long as the mounted volume.
final class BlockDevice {
    let resource: FSBlockDeviceResource

    init(_ resource: FSBlockDeviceResource) {
        self.resource = resource
    }

    func makeBackend() -> appntfs_backend {
        appntfs_backend(
            context: Unmanaged.passUnretained(self).toOpaque(),
            block_size: resource.blockSize,
            size: resource.blockSize * resource.blockCount,
            read_blocks: { context, buffer, offset, length in
                let device = Unmanaged<BlockDevice>.fromOpaque(context!).takeUnretainedValue()
                return device.transfer {
                    try device.resource.read(
                        into: UnsafeMutableRawBufferPointer(start: buffer, count: Int(length)),
                        startingAt: off_t(offset), length: Int(length))
                }
            },
            write_blocks: { context, buffer, offset, length in
                let device = Unmanaged<BlockDevice>.fromOpaque(context!).takeUnretainedValue()
                return device.transfer {
                    try device.resource.write(
                        from: UnsafeRawBufferPointer(start: buffer, count: Int(length)),
                        startingAt: off_t(offset), length: Int(length))
                }
            }
        )
    }

    /// 0 or an errno, as the bridge expects. A short transfer is an error: the
    /// bridge only ever asks for whole sectors inside the device.
    private func transfer(_ body: () throws -> Int) -> Int32 {
        do {
            return try body() > 0 ? 0 : EIO
        } catch let error as POSIXError {
            return error.code.rawValue
        } catch {
            return EIO
        }
    }
}

/// A mounted libntfs-3g volume. Every call goes through `queue`: libntfs-3g
/// is not thread-safe, and FSKit calls in from many threads.
final class NTFSHandle: @unchecked Sendable {
    let queue = DispatchQueue(label: "cl.tides.appntfs.app.fsmodule.volume")
    let pointer: OpaquePointer
    let readOnly: Bool
    private let device: BlockDevice

    init(device: BlockDevice, readOnly: Bool) throws {
        var backend = device.makeBackend()
        var error: Int32 = 0
        guard let pointer = appntfs_mount(&backend, readOnly ? 1 : 0, &error) else {
            throw fs_errorForPOSIXError(error)
        }
        self.pointer = pointer
        self.readOnly = readOnly
        self.device = device
    }

    /// Must be the last call made on the handle.
    func unmount() -> Int32 {
        appntfs_unmount(pointer)
    }

    var label: String { String(cString: appntfs_label(pointer)) }
}
