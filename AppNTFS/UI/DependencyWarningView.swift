import AppKit
import AppNTFSKit
import SwiftUI

struct DependencyWarningView: View {
    let status: DependencyStatus?
    let macFUSEInstallInProgress: Bool
    let onInstallMacFUSE: () -> Void
    let onRecheck: () -> Void

    var body: some View {
        if let status, !status.isReady {
            VStack(alignment: .leading, spacing: 6) {
                Text("Dependencias faltantes")
                    .font(.headline)

                if let install = InstallStep(status: status) {
                    if status.homebrewPrefix == nil {
                        // Homebrew is only ever mentioned as the *delivery
                        // mechanism* for something actually missing — it is
                        // not a dependency of this app. With ntfs-3g embedded
                        // in the bundle, a machine with no Homebrew at all is
                        // a perfectly ready one.
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(install.title): hace falta Homebrew para instalarlo desde acá.")
                                .font(.callout)
                            Button("Abrir brew.sh") {
                                NSWorkspace.shared.open(URL(string: "https://brew.sh")!)
                            }
                        }
                    } else {
                        instructionRow(install.title, command: install.command)
                    }

                }

                // Installed by the helper as root, so it needs the helper first;
                // until then the helper's own approval row below is the step.
                if status.macFUSEState == .notInstalled {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Falta macFUSE").font(.callout)
                        if status.helperState == .installedAndApproved {
                            MacFUSEInstallButton(
                                title: "Instalar macFUSE",
                                inProgress: macFUSEInstallInProgress,
                                action: onInstallMacFUSE
                            )
                        } else {
                            Text("Se instala desde acá una vez aprobado el helper.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Only ever asked for when the kernel extension is the only way
                // in. Where FSKit is available the kext is never loaded, so
                // demanding its approval would send the user to Recovery Mode
                // for a backend the app is not going to use — and
                // `macFUSEUsable` already stops treating it as a blocker.
                if status.macFUSEState == .installedPendingApproval, !status.fskitBackendAvailable {
                    Text("macFUSE necesita aprobación en Ajustes del Sistema → Privacidad y Seguridad")
                        .font(.callout)
                    Button("Abrir Privacidad y Seguridad") { SystemSettingsLink.privacyAndSecurity.open() }
                }

                switch status.helperState {
                case .installedPendingApproval:
                    Text("El helper privilegiado (necesario para montar en escritura) espera aprobación en Ajustes del Sistema → Elementos de inicio y extensiones")
                        .font(.callout)
                    Button("Abrir Elementos de inicio") { SystemSettingsLink.loginItems.open() }
                case .notInstalled, .installedAndApproved:
                    EmptyView()
                }

                // `fullDiskAccessDenied` rather than "not granted": the helper
                // may simply not have been reachable to be asked, and sending
                // somebody to System Settings for a permission they already
                // gave — because of one dropped XPC call — teaches them to
                // ignore this panel.
                if status.helperState == .installedAndApproved, status.fullDiskAccessDenied {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Falta \"Acceso completo al disco\" para el helper — sin esto, macOS bloquea la lectura del disco incluso para el proceso root.")
                            .font(.callout)
                        HStack {
                            Button("Abrir Acceso completo al disco") { SystemSettingsLink.fullDiskAccess.open() }
                            Button("Mostrar el helper en Finder", action: revealHelperInFinder)
                        }
                        Text("Arrastrá el archivo que se abre en Finder a la lista de Ajustes → Privacidad y Seguridad → Acceso completo al disco.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Button("Recomprobar", action: onRecheck)
            }
            .padding(8)

            Divider()
        }
    }

    /// Only for ntfs-3g, and only on a build without the embedded binaries
    /// (a local build without the Homebrew keg). macFUSE has its own button.
    private struct InstallStep {
        let title: String
        let command: String

        /// Homebrew 6.0 stopped loading formulae from third-party taps unless
        /// they are trusted, so tapping alone now ends in "Refusing to load
        /// formula ... from untrusted tap". Only this one formula is trusted,
        /// not the whole tap. Harmless to re-run: `brew trust` is idempotent,
        /// and an older Homebrew never gets here because `brew tap` updates
        /// itself first.
        static let tapAndTrust =
            "brew tap gromgit/homebrew-fuse && brew trust --formula gromgit/fuse/ntfs-3g-mac"

        init?(status: DependencyStatus) {
            guard !status.ntfs3gInstalled else { return nil }
            title = "Instalar ntfs-3g"
            command = "\(Self.tapAndTrust) && brew install ntfs-3g-mac"
        }
    }

    private func instructionRow(_ title: String, command: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout)
            HStack {
                Text(command)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copiar el comando")
            }
            Button("Ejecutar en Terminal") {
                TerminalCommand.run(command, title: title)
            }
        }
    }

    /// Full Disk Access can only be granted by the user dragging the exact
    /// binary into the Settings list (or via its "+" file picker) — no API
    /// lets an app add itself. Selecting it in Finder is the closest we can
    /// get to a one-click flow.
    private func revealHelperInFinder() {
        let helperPath = Bundle.main.bundlePath + "/Contents/MacOS/AppNTFSHelper"
        NSWorkspace.shared.selectFile(helperPath, inFileViewerRootedAtPath: "")
    }
}
