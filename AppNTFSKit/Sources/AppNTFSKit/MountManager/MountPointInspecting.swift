import Foundation

/// Reads what's currently mounted at a path. Used to make the remount
/// pipeline idempotent: if the app restarts (or is relaunched at login)
/// while an NTFS volume is still mounted read-write by the module, the
/// pipeline should recognise that and do nothing rather than tear down a
/// working mount and rebuild it.
public protocol MountPointInspecting: Sendable {
    /// The filesystem type mounted at `path` (`statfs`'s `f_fstypename` —
    /// e.g. `"ntfs"` for Apple's read-only mount, `"appntfs"` for the
    /// module's), or `nil` if nothing
    /// is mounted there / the path can't be stat'd.
    func fileSystemType(atPath path: String) -> String?
}

public struct DefaultMountPointInspector: MountPointInspecting {
    public init() {}

    public func fileSystemType(atPath path: String) -> String? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        // statfs of a plain directory reports the volume holding it: an empty
        // /Volumes/X, before DiskArbitration has mounted anything there, would
        // otherwise read as the boot volume's "apfs".
        let mountedOn = withUnsafeBytes(of: info.f_mntonname) { raw in
            raw.baseAddress.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) }
        }
        guard mountedOn == (path as NSString).standardizingPath else { return nil }
        return withUnsafeBytes(of: info.f_fstypename) { raw in
            raw.baseAddress.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) }
        }
    }
}
