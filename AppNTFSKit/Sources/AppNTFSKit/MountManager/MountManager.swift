import Foundation

/// Gets NTFS volumes mounted read-write by AppNTFS's FSKit module.
///
/// With the module switched on, macOS mounts NTFS partitions with it by
/// itself: its probe order beats Apple's read-only NTFS, and DiskArbitration
/// runs the module's check as root first. What lands on Apple's driver
/// instead is a volume Windows holds (the check refused it) or one mounted
/// before the module was on. For those this remounts with `diskutil`, so
/// DiskArbitration decides again, and tells the user which case it was.
/// Only the repair needs root, and asks for it.
///
/// An actor because DiskWatcher can emit several events for the same device
/// in quick succession, and each attempt must run alone per volume.
public actor MountManager {
    private let diskUtil: DiskUtilCommand
    private let check: FSKitCheckCommand
    private let mountPointInspector: MountPointInspecting
    private let logger: AppLogger

    /// Whether a `statfs` type name is the module's — a volume already
    /// mounted read-write by AppNTFS.
    static func isModuleFileSystemType(_ type: String) -> Bool {
        type.lowercased() == FSKitModule.shortName
    }

    /// bsdNames currently mid-pipeline; guards against overlapping attempts for
    /// the same device.
    private var inFlight: Set<String> = []

    /// bsdNames we've already run an attempt for, successful or not. Our own
    /// unmount and mount trigger fresh DiskDescriptionChanged events for the
    /// same device; without this a volume that keeps failing (Windows holding
    /// it, say) would loop: attempt → fail → restore read-only → new event →
    /// attempt again. Confirmed as a runaway loop on real hardware once.
    private var handledByUs: Set<String> = []

    public init(
        runner: ProcessRunning = ProcessRunner(),
        mountPointInspector: MountPointInspecting = DefaultMountPointInspector(),
        logger: AppLogger = .shared
    ) {
        self.diskUtil = DiskUtilCommand(runner: runner)
        self.check = FSKitCheckCommand(runner: runner)
        self.mountPointInspector = mountPointInspector
        self.logger = logger
    }

    /// Returns the outcome of an attempt, or nil when the event didn't
    /// trigger one: a disappearance, a volume DiskArbitration hasn't mounted
    /// yet (the description-changed event for its mount comes next), or a
    /// description-changed event for a device we've already run an attempt
    /// for — see `handledByUs`.
    @discardableResult
    public func handle(_ event: DiskEvent) async -> Result<NTFSVolume, MountError>? {
        switch event {
        case .appeared(let volume), .descriptionChanged(let volume):
            if case .descriptionChanged = event, handledByUs.contains(volume.bsdName) { return nil }
            // Mid-mount: DiskArbitration is still checking it. Acting now
            // would race its mount.
            guard mountPointInspector.fileSystemType(atPath: volume.mountPath) != nil else { return nil }
            return await attemptRemount(volume)
        case .disappeared(let bsdName):
            handledByUs.remove(bsdName)
            inFlight.remove(bsdName)
            return nil
        }
    }

    @discardableResult
    public func attemptRemount(_ volume: NTFSVolume) async -> Result<NTFSVolume, MountError> {
        await attemptRemount(volume, repair: false)
    }

    /// Confirms that a volume the app believes is mounted read-write still
    /// is, after the Mac woke up, and re-runs the pipeline when it isn't. `nil`
    /// means the mount is fine and nothing was done.
    public func revalidateReadWriteMount(_ volume: NTFSVolume) async -> Result<NTFSVolume, MountError>? {
        if let type = mountPointInspector.fileSystemType(atPath: volume.mountPath), Self.isModuleFileSystemType(type) {
            return nil
        }
        logger.warning("\(volume.bsdName) is no longer mounted read-write — re-running the pipeline")
        // A wake notification is not one of our own disk events, which is all
        // `handledByUs` guards against.
        handledByUs.remove(volume.bsdName)
        return await attemptRemount(volume, repair: false)
    }

    /// "Reparar y reintentar": the module's repair (`fsck -y`, as root behind
    /// the password prompt) releases a Windows fast-startup cache — Windows'
    /// cached changes are lost — then mounts read-write. Never run
    /// automatically: it is the user's call to drop what Windows cached.
    @discardableResult
    public func fixAndRemount(_ volume: NTFSVolume) async -> Result<NTFSVolume, MountError> {
        await attemptRemount(volume, repair: true)
    }

    private func attemptRemount(_ volume: NTFSVolume, repair: Bool) async -> Result<NTFSVolume, MountError> {
        guard !inFlight.contains(volume.bsdName) else {
            return .failure(.operationAlreadyInProgress)
        }
        inFlight.insert(volume.bsdName)
        defer { inFlight.remove(volume.bsdName) }
        // Before the first `await`, so events our own unmount and mount raise
        // while this runs are suppressed. "Reintentar" calls in directly.
        handledByUs.insert(volume.bsdName)

        logger.info("Detected NTFS volume \(volume.volumeName) (\(volume.bsdName))")

        // Already ours — the usual case once the module is on: macOS mounted
        // it with the module. The repair action runs regardless.
        let mountedType = mountPointInspector.fileSystemType(atPath: volume.mountPath)
        if !repair, let mountedType, Self.isModuleFileSystemType(mountedType) {
            logger.info("\(volume.bsdName) already mounted read-write via \(mountedType) — nothing to do")
            var mounted = volume
            mounted.mountState = .readWrite
            return .success(mounted)
        }

        // Off: nothing to gain from touching the volume.
        if !repair, !(await check.moduleEnabled()) {
            logger.warning("The AppNTFS file system extension is off or missing — leaving \(volume.bsdName) as is")
            return .failure(.moduleNotEnabled)
        }

        if mountedType != nil {
            do {
                let result = try await diskUtil.unmount(mountPath: volume.mountPath)
                guard result.succeeded else {
                    logger.error("diskutil unmount failed for \(volume.bsdName): \(result.standardError)")
                    return .failure(.unmountFailed(result.standardError))
                }
            } catch {
                logger.error("diskutil unmount threw for \(volume.bsdName): \(error)")
                return .failure(.unmountFailed("\(error)"))
            }
        }

        if repair {
            let outcome: FSKitCheckCommand.Outcome
            do {
                outcome = try await check.repairAsAdministrator(bsdName: volume.bsdName)
            } catch {
                outcome = .failed("\(error)")
            }
            switch outcome {
            case .clean:
                logger.info("Repaired \(volume.bsdName)")
            case .windowsHoldsVolume:
                logger.warning("Windows is hibernated on \(volume.bsdName) — not repairable, leaving read-only")
                await restoreReadOnly(volume)
                return .failure(.windowsHibernated)
            case .moduleUnavailable:
                await restoreReadOnly(volume)
                return .failure(.moduleNotEnabled)
            case .cancelled:
                logger.info("Repair of \(volume.bsdName) cancelled at the password prompt")
                await restoreReadOnly(volume)
                return .failure(.mountFailed("Reparación cancelada"))
            case .failed(let reason):
                logger.error("fsck_fskit -y failed for \(volume.bsdName): \(reason)")
                return await failure(.mountFailed(reason), restoring: volume)
            }
        }

        // DiskArbitration probes again and, the check having passed, picks the
        // module over Apple's driver.
        do {
            let result = try await diskUtil.mount(bsdName: volume.bsdName)
            guard result.succeeded else {
                logger.error("diskutil mount failed for \(volume.bsdName): \(result.standardError)")
                return await failure(.mountFailed(result.standardError), restoring: volume)
            }
        } catch {
            return await failure(.mountFailed("\(error)"), restoring: volume)
        }

        var mounted = volume
        if let path = try? await diskUtil.mountPoint(bsdName: volume.bsdName) {
            mounted.mountPath = path
        }
        guard let type = mountPointInspector.fileSystemType(atPath: mounted.mountPath),
              Self.isModuleFileSystemType(type) else {
            // Apple's driver took it again. On a partition that means the
            // module's check (run as root by DiskArbitration) refused it:
            // Windows holds it. A volume with no partition table the module
            // never claims at all.
            guard volume.bsdName.wholeMatch(of: /disk[0-9]+s[0-9]+/) != nil else {
                logger.warning("\(volume.bsdName) has no partition table — macOS keeps it read-only")
                return .failure(.mountFailed("macOS lo monta en solo lectura: el disco no tiene tabla de particiones"))
            }
            logger.warning("\(volume.bsdName) came back mounted by macOS's read-only NTFS — Windows holds it")
            return .failure(repair ? .windowsHibernated : .volumeDirty)
        }
        mounted.mountState = .readWrite
        logger.info("Mounted \(volume.volumeName) (\(volume.bsdName)) read-write via \(type)")
        return .success(mounted)
    }

    /// `error`, after putting the read-only mount back; a fallback that fails
    /// too is reported as the worse of the two.
    private func failure(_ error: MountError, restoring volume: NTFSVolume) async -> Result<NTFSVolume, MountError> {
        guard case .mountFailed(let reason) = error, !(await restoreReadOnly(volume)) else {
            return .failure(error)
        }
        return .failure(.mountFailedAndFallbackFailed(mountError: reason, fallbackError: "diskutil mount also failed"))
    }

    /// Never leave a volume unreachable after unmounting it: put a mount back,
    /// which DiskArbitration makes Apple's read-only one when the module
    /// can't take it.
    @discardableResult
    private func restoreReadOnly(_ volume: NTFSVolume) async -> Bool {
        // Detached, so it does not inherit the caller's cancellation: the user
        // cancelling must not leave the volume with no mount at all.
        let diskUtil = diskUtil
        let bsdName = volume.bsdName
        return await Task.detached {
            (try? await diskUtil.mount(bsdName: bsdName))?.succeeded ?? false
        }.value
    }
}
