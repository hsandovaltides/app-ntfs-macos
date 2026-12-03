import Foundation
import Testing
@testable import AppNTFSKit

@Suite("MountManager")
struct MountManagerTests {
    private static let diskutil = "/usr/sbin/diskutil"
    private static let fsck = "/sbin/fsck_fskit"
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

    @Test("Apple's read-only mount is unmounted, checked and remounted by the module")
    func remountsWithModule() async throws {
        let runner = FakeProcessRunner()
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("appntfs"))

        let mounted = try await manager.attemptRemount(Self.volume).get()

        #expect(mounted.mountState == .readWrite)
        let calls = await runner.calls
        #expect(calls.map(\.arguments) == [
            ["unmount", Self.path],
            ["-t", "appntfs", "-n", "/dev/disk4s1"],
            ["mount", "disk4s1"],
            ["info", "-plist", "disk4s1"],
        ])
    }

    @Test("Windows holding the volume leaves it read-only and offers the repair")
    func windowsFastStartup() async {
        let runner = FakeProcessRunner(responses: [Self.fsck: Self.windowsHolds])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))

        let result = await manager.attemptRemount(Self.volume)

        #expect(result == .failure(.volumeDirty))
        // Restored: the last call puts the read-only mount back.
        #expect(await runner.calls.last?.arguments == ["mount", "disk4s1"])
    }

    @Test("The repair runs fsck -y, even over a mount of the module")
    func repair() async throws {
        let runner = FakeProcessRunner()
        let manager = MountManager(
            runner: runner,
            mountPointInspector: FakeMountPointInspector(sequencesByPath: [Self.path: ["appntfs", "appntfs"]])
        )

        _ = try await manager.fixAndRemount(Self.volume).get()

        #expect(await runner.calls.contains { $0.arguments == ["-t", "appntfs", "-y", "/dev/disk4s1"] })
    }

    @Test("A repair Windows still refuses means it is hibernated")
    func hibernated() async {
        let runner = FakeProcessRunner(responses: [Self.fsck: Self.windowsHolds])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))

        #expect(await manager.fixAndRemount(Self.volume) == .failure(.windowsHibernated))
    }

    @Test("A module that is switched off is reported as such")
    func moduleOff() async {
        let runner = FakeProcessRunner(responses: [
            Self.fsck: Self.result(EINVAL, "No extension with fsShortName appntfs found"),
        ])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen("ntfs"))

        #expect(await manager.attemptRemount(Self.volume) == .failure(.moduleNotEnabled))
    }

    @Test("Apple's driver taking the volume back is a failure, not a success")
    func appleTookItBack() async {
        let manager = MountManager(runner: FakeProcessRunner(), mountPointInspector: Self.appleThen("ntfs"))

        guard case .failure(.mountFailed) = await manager.attemptRemount(Self.volume) else {
            Issue.record("expected .mountFailed")
            return
        }
    }

    @Test("A failed unmount stops before touching the device")
    func unmountFails() async {
        let runner = FakeProcessRunner(responses: [Self.diskutil: Self.result(1, "busy")])
        let manager = MountManager(runner: runner, mountPointInspector: Self.appleThen(nil))

        #expect(await manager.attemptRemount(Self.volume) == .failure(.unmountFailed("busy")))
        #expect(await runner.calls.count == 1)
    }

    @Test("A failed attempt doesn't loop on its own description-changed event")
    func noLoop() async {
        let runner = FakeProcessRunner(responses: [Self.fsck: Self.windowsHolds])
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
        #expect(FSKitCheckCommand.outcome(of: Self.result(8, "boom")) == .failed("boom\n"))
    }
}
