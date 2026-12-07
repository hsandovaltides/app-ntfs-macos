import Foundation

/// AppNTFS's own FSKit module, embedded in the app: the NTFS file system the
/// volumes end up mounted read-write with.
public enum FSKitModule {
    public static let bundleIdentifier = "cl.tides.appntfs.app.fsmodule"
    /// `FSShortName` in the module's Info.plist, which is also the type name
    /// its mounts report (`statfs`, DiskArbitration's volume kind).
    public static let shortName = "appntfs"
}

/// `fsck_fskit` against the module.
///
/// As the user it can't open a real disk: the device node is root's
/// (`root:operator 640`) and fsck_fskit fails with EACCES — only disk images,
/// whose nodes belong to the user, let it through. So the routine check is
/// left to DiskArbitration, which runs it as root before every mount, and the
/// repair runs with administrator privileges, behind macOS's password prompt.
struct FSKitCheckCommand {
    enum Outcome: Equatable {
        case clean
        /// Windows is hibernated or kept the volume cached (EPERM).
        case windowsHoldsVolume
        /// No module with this short name, or it is switched off.
        case moduleUnavailable
        /// The user dismissed the password prompt.
        case cancelled
        case failed(String)
    }

    private static let executable = "/sbin/fsck_fskit"

    private let runner: ProcessRunning

    init(runner: ProcessRunning) {
        self.runner = runner
    }

    /// Whether the module is installed and switched on. fsck_fskit resolves the
    /// module before it touches the device, so a device that doesn't exist
    /// answers without needing access: "disabled"/EINVAL when off, ENOENT when
    /// on. Unknown counts as on — the remount that follows will tell.
    func moduleEnabled() async -> Bool {
        guard let result = try? await runner.run(
            executable: Self.executable,
            arguments: ["-t", FSKitModule.shortName, "-n", "/dev/appntfs-enabled-probe"]
        ) else { return true }
        return Self.outcome(of: result) != .moduleUnavailable
    }

    /// `fsck -y` as root: releases a Windows fast-startup cache.
    func repairAsAdministrator(bsdName: String) async throws -> Outcome {
        // Interpolated into a shell command run as root: only a slice name.
        guard bsdName.wholeMatch(of: /disk[0-9]+s[0-9]+/) != nil else {
            return .failed("nombre de dispositivo inválido: \(bsdName)")
        }
        let command = "\(Self.executable) -t \(FSKitModule.shortName) -y /dev/\(bsdName)"
        let result = try await runner.run(
            executable: "/usr/bin/osascript",
            arguments: ["-e", "do shell script \"\(command)\" with administrator privileges"],
            // The password prompt waits on the user.
            timeout: .seconds(600)
        )
        if result.standardError.contains("(-128)") { return .cancelled }
        return Self.outcome(of: result)
    }

    /// The exit status alone can't tell these apart, so the text decides: the
    /// module's EPERM surfaces as "Operation not permitted", and a missing or
    /// disabled module as EINVAL ("No extension with fsShortName … found",
    /// "Module … is disabled!").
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
