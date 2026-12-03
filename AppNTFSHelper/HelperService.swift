import AppNTFSKit
import Darwin
import Foundation

/// Runs as root. Does exactly one thing: create the /Volumes mountpoint if
/// needed and invoke ntfs-3g, atomically from the caller's point of view —
/// see AppNTFSKit's PrivilegedMounting doc comment for why this isn't split
/// into separate mkdir/mount XPC calls (a crashed/killed client between the
/// two would leave a root-owned directory under /Volumes the user can't even
/// delete without sudo).
/// @unchecked Sendable: a fresh instance is created per XPC connection (see
/// HelperListenerDelegate), has no mutable stored state, and everything it
/// captures into `Task { }` below (runner, fileManager, reply) is itself
/// Sendable — safe for XPC to invoke concurrently.
final class HelperService: NSObject, AppNTFSHelperProtocol, @unchecked Sendable {
    private let runner: ProcessRunning = ProcessRunner()
    private let fileManager = FileManager.default

    /// Returned without spawning anything when a request fails
    /// `HelperRequestValidation` — the helper runs as root, so a malformed
    /// or tampered request is dropped, not best-effort executed.
    private static let rejected = HelperOperationResult(
        exitCode: -1,
        standardOutput: "",
        standardError: "AppNTFSHelper rejected the request: parameters failed validation"
    )

    func probeReadWrite(
        ntfs3gProbeExecutablePath: String,
        devicePath: String,
        reply: @escaping @Sendable (HelperOperationResult) -> Void
    ) {
        guard HelperRequestValidation.isValidExecutablePath(ntfs3gProbeExecutablePath),
              HelperRequestValidation.isValidDevicePath(devicePath) else {
            reply(Self.rejected)
            return
        }
        Task {
            do {
                let result = try await runner.run(
                    executable: ntfs3gProbeExecutablePath,
                    arguments: ["--readwrite", devicePath]
                )
                reply(HelperOperationResult(
                    exitCode: result.exitCode,
                    standardOutput: result.standardOutput,
                    standardError: result.standardError
                ))
            } catch {
                reply(HelperOperationResult(exitCode: -1, standardOutput: "", standardError: "\(error)"))
            }
        }
    }

    func mountReadWrite(
        ntfs3gExecutablePath: String,
        devicePath: String,
        mountPath: String,
        options: String,
        reply: @escaping @Sendable (HelperOperationResult) -> Void
    ) {
        guard HelperRequestValidation.isValidExecutablePath(ntfs3gExecutablePath),
              HelperRequestValidation.isValidDevicePath(devicePath),
              HelperRequestValidation.isValidMountPath(mountPath),
              HelperRequestValidation.isValidMountOptions(options) else {
            reply(Self.rejected)
            return
        }
        Task {
            // Not `try?`: a mountpoint that couldn't be prepared used to be
            // swallowed into `false`, and ntfs-3g was then pointed at a path
            // that doesn't exist — or, worse, at a symlink. The reason the
            // directory couldn't be made is the answer the caller needs.
            let createdDirectory: Bool
            do {
                createdDirectory = try createMountPointIfNeeded(mountPath)
            } catch {
                reply(HelperOperationResult(exitCode: -1, standardOutput: "", standardError: "\(error)"))
                return
            }

            do {
                let result = try await runner.run(
                    executable: ntfs3gExecutablePath,
                    arguments: [devicePath, mountPath, "-o", options]
                )
                if !result.succeeded, createdDirectory {
                    try? fileManager.removeItem(atPath: mountPath)
                }
                reply(HelperOperationResult(
                    exitCode: result.exitCode,
                    standardOutput: result.standardOutput,
                    standardError: result.standardError
                ))
            } catch {
                if createdDirectory {
                    try? fileManager.removeItem(atPath: mountPath)
                }
                reply(HelperOperationResult(exitCode: -1, standardOutput: "", standardError: "\(error)"))
            }
        }
    }

    func fix(
        ntfsfixExecutablePath: String,
        devicePath: String,
        reply: @escaping @Sendable (HelperOperationResult) -> Void
    ) {
        guard HelperRequestValidation.isValidExecutablePath(ntfsfixExecutablePath),
              HelperRequestValidation.isValidDevicePath(devicePath) else {
            reply(Self.rejected)
            return
        }
        Task {
            do {
                // `-d` clears the volume dirty flag. It is mandatory, not a
                // tuning knob: `ntfsfix` rewrites that flag on every run and
                // *sets* it when `-d` is absent, which would leave the volume
                // in exactly the state that blocks a read-write mount. See
                // `Ntfs3gCommand.fixArguments` for the upstream branch this
                // mirrors. Built here rather than accepted over XPC so the
                // helper can never be asked to run `ntfsfix` with
                // caller-chosen flags.
                let result = try await runner.run(
                    executable: ntfsfixExecutablePath,
                    arguments: ["-d", devicePath]
                )
                reply(HelperOperationResult(
                    exitCode: result.exitCode,
                    standardOutput: result.standardOutput,
                    standardError: result.standardError
                ))
            } catch {
                reply(HelperOperationResult(exitCode: -1, standardOutput: "", standardError: "\(error)"))
            }
        }
    }

    /// Raw disk device nodes are gated by the Full Disk Access TCC
    /// permission independent of root — confirmed on real hardware, a fresh
    /// helper running as root still got `EPERM` ("Operation not permitted")
    /// opening `/dev/rdiskN` until this specific binary was added to
    /// Privacy & Security → Full Disk Access. `/dev/rdisk0` (the primary
    /// physical disk) is used as the probe target since it's present on
    /// every Mac; only `EPERM` specifically is treated as "access missing" —
    /// any other errno (e.g. the disk being busy) doesn't indicate that.
    func checkFullDiskAccess(reply: @escaping @Sendable (Bool) -> Void) {
        let fd = open("/dev/rdisk0", O_RDONLY)
        if fd >= 0 {
            close(fd)
            reply(true)
            return
        }
        reply(errno != EPERM)
    }

    func installMacFUSE(reply: @escaping @Sendable (HelperOperationResult) -> Void) {
        Task {
            do {
                let version = try await MacFUSEInstaller(runner: runner).installLatest()
                reply(HelperOperationResult(exitCode: 0, standardOutput: version, standardError: ""))
            } catch {
                reply(HelperOperationResult(exitCode: -1, standardOutput: "", standardError: "\(error)"))
            }
        }
    }

    /// Returns whether this call is the one that created the directory — a
    /// pre-existing directory is left alone on failure either way.
    ///
    /// `lstat`, not `FileManager.fileExists(atPath:)`: that one resolves
    /// symlinks, so a symlink sitting at `/Volumes/<name>` reads as "already
    /// there, nothing to do" and the mount lands on whatever it points at.
    /// This process is root, which makes that the difference between mounting
    /// on a mountpoint and mounting over a system directory. The path is
    /// already constrained to a single leaf under `/Volumes` by
    /// `HelperRequestValidation.isValidMountPath`; this closes the remaining
    /// gap, where the leaf exists but isn't what it claims to be.
    private func createMountPointIfNeeded(_ path: String) throws -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            // Nothing there (or unreadable) — let `createDirectory` decide,
            // and report whatever it says if it can't.
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true)
            return true
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw MountPointError.notADirectory(path)
        }
        return false
    }

    private enum MountPointError: Error, CustomStringConvertible {
        case notADirectory(String)

        var description: String {
            switch self {
            case .notADirectory(let path):
                return "AppNTFSHelper rejected the request: \(path) already exists and is not a directory"
            }
        }
    }
}
