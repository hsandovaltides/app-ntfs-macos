import AppNTFSKit
import SwiftUI

/// The one manual step AppNTFS needs: switching its file system extension on.
/// macOS ships it off and offers no API to flip it, so this sends the user to
/// the switch. Shown only once a volume actually failed for that reason.
struct FSKitSetupView: View {
    let volumes: [NTFSVolume]
    let onRetry: () -> Void

    var body: some View {
        if volumes.contains(where: { $0.mountState == .error(.moduleNotEnabled) }) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Activá la extensión de AppNTFS")
                    .font(.headline)

                Text("Ajustes del Sistema → General → Elementos de inicio y extensiones → Extensiones del sistema de archivos → activar AppNTFS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Button("Abrir Extensiones del sistema de archivos") {
                        SystemSettingsLink.fileSystemExtensions.open()
                    }
                    Button("Reintentar", action: onRetry)
                }
            }
            .padding(8)

            Divider()
        }
    }
}
