import Foundation
import Testing
@testable import AppNTFSKit

@Suite("MountManager")
struct MountManagerTests {
    private static let diskutil = "/usr/sbin/diskutil"
    private static let fsck = "/sbin/fsck_fskit"
    private static let osascript = "/usr/bin/osascript"
    private static let path = "/tmp/AppNTFSKitTests-MyDrive"

    private static let volume = NTFSVolume(
        bsdName: "disk4s1",
        volumeName: "MyDrive",
        volumeUUID: nil,
        mountPath: path
    )

    private static func result(_ code: Int32, _ stderr: String = "") -> ProcessResult {
        ProcessResult(exitCode: code, standardOutput: "", standardError: stderr)
    }

    /// What the enabled probe gets back from a switched-on module.
    private static let moduleOn = result(ENOENT, "No such file or directory")
    private static let windowsHolds = result(1, "fsck_fskit: Operation not permitted")

    /// Mounted by Apple's read-only NTFS when the pipeline starts.
    private static func appleThen(_ after: String?) -> FakeMountPointInspector {
        FakeMountPointInspector(sequencesByPath: [path: ["ntfs", after]])
    }

    @Test("Already mounted by the module: nothing is touched")
    func alreadyOurs() async throws {
        let runner = FakeProcessRunner()
        let manager = MountManager(
            runner: runner,
            mountPointInspector: FakeMountPointInspector(typesByPath: [Self.path: "appntfs"])
        )

        let result = await manager.attemptRemount(Self.volume)

        #expect(try result.get().mountState == .readWrite)
        #expect(await runner.calls.isEmpty)
    }

    @Test("A volume DiskArbitration is still mounting is left alone")
    func notMountedYet() async {
        let runner = FakeProcessRunner()
        let manager = MountManager(runner: runner, mountPointInspector: FakeMountPointInspector())

        #expect(await manager.handle(.appeared(Self.volume)) == nil)
        #expect(await runner.calls.isEmpty)
    }

    @Test("Apple's read-only mount is remounted so macOS picks the module")
    func remountsWithModule() async throws {
        let runner = FakeProcessRunner(responses: [Self.fsck: Self.moduleOn])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("appntfs"))

        let mounted = try await manager.attemptRemount(Self.volume).get()

        #expect(mounted.mountState == .readWrite)
        #expect(await runner.calls.map(\.arguments) == [
            ["-t", "appntfs", "-n", "/dev/appntfs-enabled-probe"],
            ["unmount", Self.path],
            ["mount", "disk4s1"],
            ["info", "-plist", "disk4s1"],
        ])
    }

    @Test("Coming back on Apple's driver means Windows holds it: offer the repair")
    func windowsFastStartup() async {
        let runner = FakeProcessRunner(responses: [Self.fsck: Self.moduleOn])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))

        #expect(await manager.attemptRemount(Self.volume) == .failure(.volumeDirty))
    }

    @Test("Without a partition table it is not Windows' doing")
    func partitionless() async {
        let runner = FakeProcessRunner(responses: [Self.fsck: Self.moduleOn])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))
        let whole = NTFSVolume(bsdName: "disk5", volumeName: "Raw", volumeUUID: nil, mountPath: Self.path)

        guard case .failure(.mountFailed) = await manager.attemptRemount(whole) else {
            Issue.record("expected .mountFailed")
            return
        }
    }

    @Test("A module that is switched off is reported without touching the volume")
    func moduleOff() async {
        let runner = FakeProcessRunner(responses: [
            Self.fsck: Self.result(EINVAL, "Module cl.tides.appntfs.app.fsmodule is disabled!"),
        ])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))

        #expect(await manager.attemptRemount(Self.volume) == .failure(.moduleNotEnabled))
        #expect(await runner.calls.count == 1)
    }

    @Test("The repair runs fsck -y as administrator, then mounts")
    func repair() async throws {
        let runner = FakeProcessRunner()
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("appntfs"))

        _ = try await manager.fixAndRemount(Self.volume).get()

        let script = await runner.calls.first { $0.executable == Self.osascript }?.arguments.last
        #expect(script == "do shell script \"/sbin/fsck_fskit -t appntfs -y /dev/disk4s1\" with administrator privileges")
    }

    @Test("A repair Windows still refuses means it is hibernated")
    func hibernated() async {
        let runner = FakeProcessRunner(responses: [Self.osascript: Self.windowsHolds])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))

        #expect(await manager.fixAndRemount(Self.volume) == .failure(.windowsHibernated))
        // Restored: the last call puts the read-only mount back.
        #expect(await runner.calls.last?.arguments == ["mount", "disk4s1"])
    }

    @Test("Cancelling the password prompt restores the read-only mount")
    func repairCancelled() async {
        let runner = FakeProcessRunner(responses: [
            Self.osascript: Self.result(1, "execution error: User canceled. (-128)"),
        ])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))

        #expect(await manager.fixAndRemount(Self.volume) == .failure(.mountFailed("Reparación cancelada")))
        #expect(await runner.calls.last?.arguments == ["mount", "disk4s1"])
    }

    @Test("Only a slice name reaches the root shell")
    func rejectsInjectedDeviceName() async throws {
        let runner = FakeProcessRunner()
        let outcome = try await FSKitCheckCommand(runner: runner).repairAsAdministrator(bsdName: "disk4s1; rm -rf /")

        guard case .failed = outcome else { Issue.record("expected .failed"); return }
        #expect(await runner.calls.isEmpty)
    }

    @Test("A failed unmount stops before remounting")
    func unmountFails() async {
        let runner = FakeProcessRunner(responses: [Self.fsck: Self.moduleOn, Self.diskutil: Self.result(1, "busy")])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen(nil))

        #expect(await manager.attemptRemount(Self.volume) == .failure(.unmountFailed("busy")))
        #expect(await runner.calls.count == 2)
    }

    @Test("A failed attempt doesn't loop on its own description-changed event")
    func noLoop() async {
        let runner = FakeProcessRunner(responses: [Self.fsck: Self.moduleOn])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))

        _ = await manager.handle(.appeared(Self.volume))
        let again = await manager.handle(.descriptionChanged(Self.volume))

        #expect(again == nil)
    }

    @Test("fsck_fskit outcomes")
    func outcomes() {
        #expect(FSKitCheckCommand.outcome(of: Self.result(0)) == .clean)
        #expect(FSKitCheckCommand.outcome(of: Self.windowsHolds) == .windowsHoldsVolume)
        #expect(FSKitCheckCommand.outcome(of: Self.result(EINVAL)) == .moduleUnavailable)
        #expect(FSKitCheckCommand.outcome(of: Self.moduleOn) != .moduleUnavailable)
        #expect(FSKitCheckCommand.outcome(of: Self.result(8, "boom")) == .failed("boom\n"))
    }
}
