import Foundation
import Testing
@testable import AppNTFSKit

private func manifest(codebase: String, version: String = "5.5.0") -> Data {
    Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Rules</key><array><dict>
        <key>Codebase</key><string>\(codebase)</string>
        <key>Hash</key><string>rBl/Eb3iPAzIm3wdNv+Bq7YLfuc=</string>
        <key>Version</key><string>\(version)</string>
        </dict></array></dict></plist>
        """.utf8)
}

/// Trimmed from real `pkgutil --check-signature` output for macFUSE 5.5.0.
private let trustedSignature = """
    Package "macFUSE 5.5.0":
       Status: signed by a developer certificate issued by Apple for distribution
       Notarization: trusted by the Apple notary service
       Signed with a trusted timestamp on: 2026-10-16 19:01:07 +0000
       Certificate Chain:
        1. Developer ID Installer: Benjamin Fleischer (3T5GSNBU6W)
        2. Developer ID Certification Authority
        3. Apple Root CA
    """

@Suite("MacFUSEInstaller")
struct MacFUSEInstallerTests {
    @Test func parsesTheOfficialManifest() {
        let url = "https://github.com/macfuse/macfuse/releases/download/macfuse-5.5.0/macfuse-5.5.0.dmg"
        let release = MacFUSEInstaller.parseManifest(manifest(codebase: url))
        #expect(release == MacFUSERelease(
            version: "5.5.0", diskImageURL: URL(string: url)!, sha1Base64: "rBl/Eb3iPAzIm3wdNv+Bq7YLfuc="
        ))
    }

    /// The image is downloaded by a root process, so only macFUSE's own release
    /// downloads are acceptable, whatever the manifest says.
    @Test func rejectsImagesOutsideMacFUSEReleases() {
        #expect(MacFUSEInstaller.parseManifest(manifest(codebase: "https://evil.example/macfuse.dmg")) == nil)
        #expect(MacFUSEInstaller.parseManifest(manifest(codebase: "http://github.com/macfuse/macfuse/releases/download/x.dmg")) == nil)
        #expect(MacFUSEInstaller.parseManifest(manifest(codebase: "https://github.com/someone/fork/releases/download/x.dmg")) == nil)
        #expect(MacFUSEInstaller.parseManifest(manifest(
            codebase: "https://github.com/macfuse/macfuse/releases/download/x.dmg", version: "5.5.0; rm"
        )) == nil)
    }

    @Test func trustsOnlyNotarizedMacFUSEPackages() {
        #expect(MacFUSEInstaller.isTrustedPackageSignature(trustedSignature))
        #expect(!MacFUSEInstaller.isTrustedPackageSignature(
            trustedSignature.replacingOccurrences(of: "(3T5GSNBU6W)", with: "(AAAAAAAAAA)")
        ))
        #expect(!MacFUSEInstaller.isTrustedPackageSignature(
            trustedSignature.replacingOccurrences(of: "Notarization: trusted by the Apple notary service\n", with: "")
        ))
        #expect(!MacFUSEInstaller.isTrustedPackageSignature("Package \"x\":\n   Status: no signature"))
    }

    @Test func recognisesTheTooOldMountFailure() {
        let message = "The installed version of macFUSE is too old for the operating system. Please upgrade your macFUSE installation."
        #expect(MountError.mountFailed(message).isMacFUSETooOld)
        #expect(MountError.mountFailedAndFallbackFailed(mountError: message, fallbackError: "x").isMacFUSETooOld)
        #expect(!MountError.mountFailed("File system extension not enabled").isMacFUSETooOld)
        #expect(!MountError.volumeDirty.isMacFUSETooOld)
    }
}
