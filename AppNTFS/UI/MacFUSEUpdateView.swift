import AppNTFSKit
import SwiftUI

/// Shown when a mount failed because macFUSE predates the running macOS — the
/// one mount failure the app can fix by itself, with a single click.
struct MacFUSEUpdateView: View {
    let volumes: [NTFSVolume]
    let inProgress: Bool
    let onUpdate: () -> Void

    var body: some View {
        if volumes.contains(where: { if case .error(let error) = $0.mountState { error.isMacFUSETooOld } else { false } }) {
            VStack(alignment: .leading, spacing: 6) {
                Text("macFUSE está desactualizado")
                    .font(.headline)
                Text("La versión instalada no es compatible con esta versión de macOS.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                MacFUSEInstallButton(title: "Actualizar macFUSE", inProgress: inProgress, action: onUpdate)
            }
            .padding(8)

            Divider()
        }
    }
}

struct MacFUSEInstallButton: View {
    let title: String
    let inProgress: Bool
    let action: () -> Void

    var body: some View {
        if inProgress {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Instalando macFUSE…").font(.callout)
            }
        } else {
            Button(title, action: action)
        }
    }
}
