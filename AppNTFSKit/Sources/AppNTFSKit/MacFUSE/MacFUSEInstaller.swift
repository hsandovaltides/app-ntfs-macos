import CryptoKit
import Foundation

/// The installer macFUSE's own updater would fetch, as its manifest describes it.
public struct MacFUSERelease: Sendable, Equatable {
    public let version: String
    public let diskImageURL: URL
    /// Base64 SHA-1 of the disk image — the format of the manifest's `Hash`.
    public let sha1Base64: String
}

public enum MacFUSEInstallError: Error, CustomStringConvertible, Equatable {
    case network(String)
    case malformedManifest
    case checksumMismatch
    case untrustedPackage(String)
    case stepFailed(step: String, detail: String)

    public var description: String {
        switch self {
        case .network(let detail):
            return "No se pudo descargar macFUSE: \(detail)"
        case .malformedManifest:
            return "El manifiesto de versiones de macFUSE no se pudo interpretar"
        case .checksumMismatch:
            return "La descarga de macFUSE no coincide con el hash publicado"
        case .untrustedPackage(let detail):
            return "El instalador de macFUSE no está firmado por macFUSE: \(detail)"
        case .stepFailed(let step, let detail):
            return "Falló \(step): \(detail)"
        }
    }
}

/// Downloads and installs the current macFUSE release, with no Homebrew and no
/// Terminal — the helper runs this as root on the user's one click.
///
/// Takes no input from the caller on purpose. It runs as root, so the URL, the
/// package and the trust decision all come from macFUSE's own manifest and the
/// package's signature, never from the XPC request.
///
/// Trust rests on the package signature, not the download: the manifest is
/// fetched over HTTPS from macFUSE's site and its hash is checked, but what
/// actually gates `installer` is `pkgutil` reporting a notarized package signed
/// with macFUSE's Developer ID Installer certificate.
public struct MacFUSEInstaller: Sendable {
    /// What macFUSE's built-in updater reads; Homebrew's livecheck uses it too.
    static let manifestURL = URL(string: "https://macfuse.github.io/releases/CurrentRelease.plist")!
    /// Benjamin Fleischer's team — the signer of every macFUSE package and of
    /// `/usr/local/lib/libfuse.2.dylib`.
    static let macFUSETeamIdentifier = "3T5GSNBU6W"
    static let diskImagePathPrefix = "/macfuse/macfuse/releases/download/"

    private let runner: ProcessRunning
    private let session: URLSession

    public init(runner: ProcessRunning = ProcessRunner(), session: URLSession = .shared) {
        self.runner = runner
        self.session = session
    }

    /// Returns the version installed.
    public func installLatest() async throws -> String {
        let release = try await fetchRelease()

        let workDirectory = try Self.makePrivateDirectory()
        defer { try? FileManager.default.removeItem(atPath: workDirectory) }

        let diskImage = "\(workDirectory)/macfuse.dmg"
        let data = try await download(release.diskImageURL)
        guard Data(Insecure.SHA1.hash(data: data)).base64EncodedString() == release.sha1Base64 else {
            throw MacFUSEInstallError.checksumMismatch
        }
        try data.write(to: URL(fileURLWithPath: diskImage))

        // `hdiutil` is deprecated on newer macOS in favour of `diskutil image`,
        // which doesn't exist on the macOS 15 this app still supports.
        let mountPoint = "\(workDirectory)/mnt"
        try await step("el montaje del instalador", "/usr/bin/hdiutil",
                       ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mountPoint, diskImage])
        do {
            let version = try await installPackage(at: "\(mountPoint)/Install macFUSE.pkg", release: release)
            _ = try? await runner.run(executable: "/usr/bin/hdiutil", arguments: ["detach", mountPoint, "-force"])
            return version
        } catch {
            _ = try? await runner.run(executable: "/usr/bin/hdiutil", arguments: ["detach", mountPoint, "-force"])
            throw error
        }
    }

    private func installPackage(at package: String, release: MacFUSERelease) async throws -> String {
        let signature = try await runner.run(executable: "/usr/sbin/pkgutil", arguments: ["--check-signature", package])
        guard signature.succeeded, Self.isTrustedPackageSignature(signature.standardOutput) else {
            throw MacFUSEInstallError.untrustedPackage(
                signature.standardOutput.split(separator: "\n").prefix(3).joined(separator: " ")
            )
        }
        try await step("la instalación de macFUSE", "/usr/sbin/installer",
                       ["-pkg", package, "-target", "/"], timeout: .seconds(600))
        return release.version
    }

    func fetchRelease() async throws -> MacFUSERelease {
        guard let release = Self.parseManifest(try await download(Self.manifestURL)) else {
            throw MacFUSEInstallError.malformedManifest
        }
        return release
    }

    /// Every rule in the manifest points at the same image (they differ only in
    /// which macOS they match), so the first well-formed one is the release.
    static func parseManifest(_ data: Data) -> MacFUSERelease? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let rules = plist["Rules"] as? [[String: Any]] else { return nil }
        for rule in rules {
            guard let version = rule["Version"] as? String,
                  !version.isEmpty, version.allSatisfy({ $0.isNumber || $0 == "." }),
                  let hash = rule["Hash"] as? String, !hash.isEmpty,
                  let codebase = rule["Codebase"] as? String,
                  let url = URL(string: codebase),
                  url.scheme == "https", url.host == "github.com",
                  url.path.hasPrefix(diskImagePathPrefix) else { continue }
            return MacFUSERelease(version: version, diskImageURL: url, sha1Base64: hash)
        }
        return nil
    }

    /// Reads `pkgutil --check-signature`. Required: an Apple-issued distribution
    /// certificate, notarization, and macFUSE's Developer ID Installer as the
    /// leaf. `spctl` isn't used because it reports "accepted" for anything on a
    /// Mac where Gatekeeper is turned off.
    static func isTrustedPackageSignature(_ output: String) -> Bool {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let leaf = lines.first { $0.hasPrefix("1. ") }
        return lines.contains("Status: signed by a developer certificate issued by Apple for distribution")
            && lines.contains("Notarization: trusted by the Apple notary service")
            && leaf?.hasPrefix("1. Developer ID Installer: ") == true
            && leaf?.hasSuffix("(\(macFUSETeamIdentifier))") == true
    }

    private func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw MacFUSEInstallError.network("HTTP \(http.statusCode)")
            }
            return data
        } catch let error as MacFUSEInstallError {
            throw error
        } catch {
            throw MacFUSEInstallError.network(error.localizedDescription)
        }
    }

    private func step(_ name: String, _ executable: String, _ arguments: [String],
                      timeout: Duration = .seconds(120)) async throws {
        let result = try await runner.run(executable: executable, arguments: arguments, timeout: timeout)
        guard result.succeeded else {
            let detail = result.standardError.isEmpty ? result.standardOutput : result.standardError
            throw MacFUSEInstallError.stepFailed(step: name, detail: detail.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// `mkdtemp` creates the directory 0700, so nothing else on the machine can
    /// swap the image between the hash check and `installer` reading it.
    private static func makePrivateDirectory() throws -> String {
        var template = Array((NSTemporaryDirectory() + "appntfs-macfuse.XXXXXX").utf8CString)
        guard let path = mkdtemp(&template) else {
            throw MacFUSEInstallError.stepFailed(step: "la preparación", detail: String(cString: strerror(errno)))
        }
        return String(cString: path)
    }
}

extension MountError {
    /// macFUSE refuses to mount when it predates the running macOS. It is the
    /// one mount failure the app can repair by itself, so it is singled out.
    public var isMacFUSETooOld: Bool {
        switch self {
        case .mountFailed(let detail), .mountFailedAndFallbackFailed(let detail, _):
            return detail.localizedCaseInsensitiveContains("macFUSE is too old")
        default:
            return false
        }
    }
}
