import Foundation

public enum MountError: Error, Sendable, Equatable {
    /// AppNTFS's file system extension is switched off (or missing).
    case moduleNotEnabled
    /// Windows keeps the volume: fast startup, repairable from here.
    case volumeDirty
    /// Windows is hibernated: only resuming and shutting it down frees it.
    case windowsHibernated
    case unmountFailed(String)
    case mountFailed(String)
    case mountFailedAndFallbackFailed(mountError: String, fallbackError: String)
    case operationAlreadyInProgress
}

extension MountError: CustomStringConvertible {
    /// One line, fit for a notification body and a menu-bar row.
    ///
    /// The failure cases carry the underlying reason in condensed form rather
    /// than dropping it. They used to render as bare category labels — most
    /// starkly `.mountFailedAndFallbackFailed`, which showed "Error crítico: el
    /// volumen podría no estar accesible" while discarding *both* strings
    /// explaining what had actually gone wrong. That is the worst state the app
    /// can reach and it was the one saying the least; the detail existed only
    /// in the log, which a user with a drive that will not mount has no reason
    /// to think of opening.
    public var description: String {
        switch self {
        case .moduleNotEnabled:
            return "Activá la extensión de AppNTFS para montar en escritura"
        case .volumeDirty:
            return "Windows dejó el disco en uso (inicio rápido) — solo lectura"
        case .windowsHibernated:
            return "Windows está hibernado: inicialo y apagalo por completo"
        case .unmountFailed(let detail):
            return Self.compose("No se pudo desmontar", detail)
        case .mountFailed(let detail):
            return Self.compose("No se pudo montar en escritura", detail)
        case .mountFailedAndFallbackFailed(let mountError, _):
            return Self.compose(
                "Error crítico: no se pudo montar ni restaurar el modo solo lectura",
                mountError
            )
        case .operationAlreadyInProgress:
            return "Operación en curso"
        }
    }

    /// The full, untruncated diagnostic text, for a tooltip or a bug report —
    /// `nil` when the case carries nothing beyond its `description`.
    public var detail: String? {
        switch self {
        case .unmountFailed(let detail), .mountFailed(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .mountFailedAndFallbackFailed(let mountError, let fallbackError):
            return """
                Montaje: \(mountError.trimmingCharacters(in: .whitespacesAndNewlines))
                Restauración a solo lectura: \(fallbackError.trimmingCharacters(in: .whitespacesAndNewlines))
                """
        case .moduleNotEnabled, .volumeDirty, .windowsHibernated, .operationAlreadyInProgress:
            return nil
        }
    }

    /// How much of a tool's diagnostic fits on one UI line before it stops
    /// being readable and starts pushing the buttons off the row.
    private static let maximumDetailLength = 110

    /// `label: <first meaningful line of detail>`, or just `label` when the
    /// tool said nothing useful.
    ///
    /// Only the first non-empty line is kept: `fsck_fskit` and `diskutil` both
    /// lead with the actual error and follow it with generic advice ("Please
    /// see the FAQ…"), so the first line is the informative one and the rest
    /// is what would blow up a notification.
    private static func compose(_ label: String, _ detail: String) -> String {
        let firstLine = detail
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }

        guard let firstLine, !firstLine.isEmpty else { return label }

        let condensed = firstLine.count > maximumDetailLength
            ? firstLine.prefix(maximumDetailLength).trimmingCharacters(in: .whitespaces) + "…"
            : firstLine
        return "\(label): \(condensed)"
    }
}
