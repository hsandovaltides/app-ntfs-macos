import Foundation

/// AppNTFS's own FSKit module, embedded in the app: the NTFS file system the
/// volumes end up mounted read-write with.
public enum FSKitModule {
    public static let bundleIdentifier = "com.appntfs.app.fsmodule"
    /// `FSShortName` in the module's Info.plist, which is also the type name
    /// its mounts report (`statfs`, DiskArbitration's volume kind).
    public static let shortName = "appntfs"
}

/// `fsck_fskit` against the module. Its check is the read-write gate: it
/// answers, without writing, whether the module would mount the volume
/// read-write. With `repair` it also releases a Windows fast-startup cache.
/// Needs the volume unmounted, and no privileges.
struct FSKitCheckCommand {
    enum Outcome: Equatable {
        case clean
        /// Windows is hibernated or kept the volume cached (EPERM).
        case windowsHoldsVolume
        /// No module with this short name, or it is switched off.
        case moduleUnavailable
        case failed(String)
    }

    private static let executable = "/sbin/fsck_fskit"

    private let runner: ProcessRunning

    init(runner: ProcessRunning) {
        self.runner = runner
    }

    func run(devicePath: String, repair: Bool) async throws -> Outcome {
        let result = try await runner.run(
            executable: Self.executable,
            arguments: ["-t", FSKitModule.shortName, repair ? "-y" : "-n", devicePath]
        )
        return Self.outcome(of: result)
    }

    /// The exit status alone can't tell these apart, so the text decides: the
    /// module's EPERM surfaces as "Operation not permitted", and a missing
    /// module as EINVAL ("No extension with fsShortName … found").
    static func outcome(of result: ProcessResult) -> Outcome {
        if result.succeeded { return .clean }
        let text = [result.standardError, result.standardOutput].joined(separator: "\n")
        if text.contains("Operation not permitted") { return .windowsHoldsVolume }
        if result.exitCode == EINVAL || text.localizedCaseInsensitiveContains("disabled") {
            return .moduleUnavailable
        }
        return .failed(text)
    }
}
