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
  desc "Read-write NTFS file system extension with a menu bar app"
  homepage "https://github.com/hsandovaltides/app-ntfs-macos"

  livecheck do
    url :url
    strategy :github_latest
  end

  # FSKit modules need 15.4; Homebrew can only express the major version.
  depends_on macos: :sequoia

  app "AppNTFS.app"

  # Build isn't notarized yet (no Developer ID certificate —
  # see the project's README). This clears the quarantine flag so it opens
  # without the "unidentified developer" prompt; it's still the real signed
  # binary from the release, not a bypass of code-signature verification.
  # Homebrew 7's steps DSL: no Ruby interpolation here (`appdir` is not a
  # method in this block); paths use `{{token}}` templates.
  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/AppNTFS.app"]
  end

  # Versions up to 0.1.8 registered a root helper (a LaunchDaemon) that an
  # upgrade leaves behind; removing it needs root, which brew asks for here.
  uninstall launchctl: "com.appntfs.app.helper"

  caveats do
    <<~EOS
      AppNTFS trae su propia extensión de sistema de archivos NTFS: no hace
      falta macFUSE, ntfs-3g ni Homebrew. Requiere macOS 15.4 o posterior.

      Queda un único paso manual (una sola vez): activar la extensión en
      Ajustes del Sistema → General → Elementos de inicio y extensiones →
      Extensiones del sistema de archivos → AppNTFS. La app te lleva ahí
      desde su menú si hace falta.

      Incluye libntfs-3g (LGPLv2); la licencia y el enlace al código fuente
      están en AppNTFS.app/Contents/Resources/ntfs-3g/.
    EOS
  end
end
