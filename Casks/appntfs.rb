cask "appntfs" do
  # Both lines are rewritten by the release workflow's "Update the cask to this
  # release" step. Do not put them back to `:latest` / `:no_check`: without a
  # real version `brew upgrade` has no way to tell an outdated install from a
  # current one, and without a checksum Homebrew installs whatever bytes the
  # download produced.
  version "0.1.10"
  sha256 "35fc3bee22dcb69d2576d10d28604fee45fdc953911082bd81c0253704c813fd"

  url "https://github.com/hsandovaltides/app-ntfs-macos/releases/download/v#{version}/AppNTFS.zip"
  name "AppNTFS"
  desc "Menu bar app that auto-remounts NTFS drives read-write on macOS"
  homepage "https://github.com/hsandovaltides/app-ntfs-macos"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sequoia
  depends_on cask: "macfuse"

  app "AppNTFS.app"

  # Build isn't notarized (free/personal-team certificate, no Developer ID —
  # see the project's README). This clears the quarantine flag so it opens
  # without the "unidentified developer" prompt; it's still the real signed
  # binary from the release, not a bypass of code-signature verification.
  postflight_steps do
    system_command "/usr/bin/xattr",
                    args: ["-dr", "com.apple.quarantine", "#{appdir}/AppNTFS.app"],
                    sudo: false
  end

  caveats do
    <<~EOS
      NOTA: este build está firmado con un certificado "Apple Development"
      (cuenta gratuita, sin Developer ID ni notarización). Puede no abrir en
      algunas Macs distintas a la del autor. Ver el README del proyecto.

      ntfs-3g viene incluido dentro de la app: no hace falta el tap
      gromgit/homebrew-fuse ni `brew install ntfs-3g-mac`. Se distribuye bajo
      GPLv2; las licencias y el enlace al código fuente están en
      AppNTFS.app/Contents/Resources/ntfs-3g/.

      Quedan dos pasos manuales de aprobación en Ajustes del Sistema (una sola vez):
        1. El backend de macFUSE. En macOS 15.4+ con macFUSE 5.2+ alcanza con
           activar su extensión en General → Elementos de inicio y extensiones
           → Extensiones del sistema de archivos: sin kext, sin Recovery Mode
           y sin reinicios. Si no aparece ahí, ejecutá Scripts/register-fskit.sh
           del repo (o el botón "Registrar extensiones de macFUSE" de la app).
           Solo si tu macOS es anterior hace falta aprobar la kernel extension,
           que sí exige Recovery Mode (Utilidad de Seguridad de Arranque →
           Seguridad reducida). Ver el README del proyecto para el detalle.
        2. El helper privilegiado de AppNTFS y su permiso de Acceso completo
           al disco — la propia app te guía a estos dos desde su menú.
    EOS
  end
end
