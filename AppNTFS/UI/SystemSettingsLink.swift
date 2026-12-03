import AppKit

/// Deep link to the System Settings pane where AppNTFS's file system extension
/// is switched on. Candidates newest-first: macOS 13 renamed the pane IDs and
/// support for the old ones has been inconsistent since.
enum SystemSettingsLink {
    /// General → Login Items & Extensions → File System Extensions. No API or
    /// command can flip that switch; the user has to.
    case fileSystemExtensions

    private var candidates: [String] {
        switch self {
        case .fileSystemExtensions:
            [
                "x-apple.systempreferences:com.apple.LoginItems-Settings.extension?FileSystemExtensions",
                "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
                "x-apple.systempreferences:com.apple.settings.LoginItems",
            ]
        }
    }

    /// Opens the first candidate macOS accepts. Returns `false` only if every
    /// candidate was refused, which would mean the pane identifiers moved
    /// again.
    @discardableResult
    func open() -> Bool {
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            if NSWorkspace.shared.open(url) { return true }
        }
        return false
    }
}
