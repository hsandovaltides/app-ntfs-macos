# app-ntfs-macos

App de barra de menú para macOS que monta discos NTFS en lectura/escritura.
macOS solo lee NTFS; AppNTFS trae su propio sistema de archivos NTFS como
**extensión FSKit** (`AppNTFSFileSystem.appex`, dentro de la app), construida
sobre [libntfs-3g](https://github.com/tuxera/ntfs-3g). No usa macFUSE, kext,
Homebrew ni un helper con privilegios de root instalado.

## Cómo funciona

- **La extensión** (`AppNTFSFileSystem/`) es un módulo FSKit (`FSShortName`
  `appntfs`) que corre en espacio de usuario. Habla con el disco a través de
  `FSBlockDeviceResource` y usa libntfs-3g para todo lo que es NTFS: lectura,
  escritura, atributos extendidos (como *named streams*, compatibles con
  ntfs-3g) y archivos borrados mientras están abiertos.
- **El automontaje lo hace macOS.** Con la extensión activada, DiskArbitration
  monta las particiones NTFS (GPT "Microsoft Basic Data" / MBR 0x07) con
  nuestro módulo en lugar del NTFS de solo lectura de Apple: el probe del
  módulo gana. Antes de montar, macOS corre el chequeo del módulo; si Windows
  dejó el volumen tomado, monta el de Apple en solo lectura.
- **La app** (`AppNTFS/` + `AppNTFSKit/`) cubre el resto, sin chequear ella
  el disco: como usuario, `fsck_fskit` no puede abrir un disco real (el nodo
  `/dev/diskNsM` es de root, EACCES; solo las imágenes de disco son del
  usuario). Si un disco quedó montado por el NTFS de Apple:
  - **Extensión desactivada:** la app muestra cómo activarla, sin tocar el
    disco. Lo sabe sin abrirlo: `fsck_fskit` contra un dispositivo inexistente
    responde "disabled" si está apagada y ENOENT si está encendida.
  - **Extensión activada:** desmonta y vuelve a montar con `diskutil`, para que
    macOS decida de nuevo con el chequeo del módulo. Si vuelve como `appntfs`,
    quedó en escritura.
  - **Vuelve como `ntfs`:** el chequeo lo rechazó, es decir, Windows lo tiene
    tomado (inicio rápido, `$LogFile` v2.0). La app ofrece **Reparar y
    reintentar**, que corre `fsck_fskit -y` como administrador: macOS pide la
    contraseña cada vez. El módulo descarta la caché de Windows y monta en
    escritura.
  - **Windows hibernado:** la reparación se niega, y la app pide iniciar
    Windows y apagarlo del todo.
  - **Volumen todavía sin montar:** la app espera a que macOS termine.

El único paso manual, porque macOS no deja automatizarlo, es **activar la
extensión una vez**: Ajustes del Sistema → General → Elementos de inicio y
extensiones → Extensiones del sistema de archivos → **AppNTFS**.

## Requisitos

- macOS 15.4 o superior (FSKit).
- [Xcode](https://developer.apple.com/xcode/) completo (no alcanza con las
  Command Line Tools).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- **Una cuenta paga del Apple Developer Program.** El entitlement
  `com.apple.developer.fskit.fsmodule` no se puede usar con un equipo personal
  gratuito. El Team ID va en `project.yml` (`DEVELOPMENT_TEAM`).
- libntfs-3g, solo para compilar: la fórmula `ntfs-3g-mac` del tap
  `gromgit/homebrew-fuse`. El `ntfs-3g` de homebrew-core es solo para Linux.
  ```sh
  brew install --cask macfuse   # la fórmula lo exige para compilarse; la app no lo usa
  brew tap gromgit/homebrew-fuse
  brew trust --formula gromgit/fuse/ntfs-3g-mac
  brew install ntfs-3g-mac
  ```
  `Scripts/embed-ntfs-3g.sh` copia `libntfs-3g` (y `libintl`) a
  `AppNTFS.app/Contents/Frameworks` y reescribe sus rutas a `@rpath`, así que
  el usuario final no instala nada. libntfs-3g es LGPLv2 y se enlaza
  dinámicamente; su licencia y el enlace al código fuente van en
  `Contents/Resources/ntfs-3g/`.

## Arquitectura

- `AppNTFSFileSystem/`: la extensión FSKit.
  - `NTFSFileSystem.swift`: probe, carga y `startCheck` (fsck `-n`/`-y`).
  - `NTFSVolume.swift`: las operaciones de volumen.
  - `NTFSBridge.c`: el puente a libntfs-3g. Serializa todo, porque libntfs-3g
    no es thread-safe.
- `AppNTFSKit/`: la lógica de la app, testeable con `swift test`.
  - `DiskWatcher`: eventos de DiskArbitration.
  - `MountManager`: el remontaje con `diskutil` y la reparación, sobre
    `DiskUtilCommand` y `FSKitCheckCommand`.
  - `MountError`, `UpdateChecker`, `AppLogger`.
- `AppNTFS/`: la app SwiftUI de barra de menú (`AppCoordinator`, `UI/`).
- `dev-tools/`: imágenes NTFS de prueba y `check-ntfs-bridge.sh`, que prueba
  el puente contra imágenes reales: escritura, xattrs, hibernación, inicio
  rápido.

## Compilar y correr

```sh
# 1. (Re)generar el proyecto Xcode a partir de project.yml
xcodegen generate

# 2. Abrir en Xcode
open AppNTFS.xcodeproj
```

Antes de compilar, configurá `DEVELOPMENT_TEAM` (ver "Requisitos"). Desde
Xcode: seleccioná el scheme `AppNTFS` y correlo (⌘R). Es una app de barra de
menú (`LSUIElement`), así que no vas a ver ícono en el Dock — buscá el ícono
nuevo en la barra de menú. La primera vez, activá la extensión AppNTFS en
Ajustes del Sistema → Extensiones del sistema de archivos.

> Un build **limpio** vuelve a registrar la extensión como desactivada: hay que
> apagarla y prenderla de nuevo en Ajustes. Y no recompiles con un disco
> montado por la extensión: el módulo muere y deja un montaje colgado
> (`diskutil unmount force` + `diskutil mount` lo recuperan).

### Tests de AppNTFSKit

```sh
cd AppNTFSKit
swift test
```

> **Nota (entorno sin Xcode.app completo):** con solo las Command Line Tools
> instaladas, `swift test` puede fallar en tiempo de *link* buscando
> `Testing.framework`. Si te pasa, corré:
> ```sh
> swift test \
>   -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
>   -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
>   -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
> ```
> Con Xcode.app instalado (`xcode-select -p` apuntando a
> `/Applications/Xcode.app/...`) esto no hace falta.

### Simular un pendrive NTFS sin hardware real

```sh
dev-tools/make-ntfs-fixture.sh
hdiutil attach dev-tools/ntfs-fixture.sparseimage
```

Esto dispara los mismos eventos de DiskArbitration que insertar un pendrive
físico, así que sirve para probar `DiskWatcher` + `MountManager` de punta a
punta. Ojo: una imagen **sin tabla de particiones** la monta el NTFS de Apple
(el módulo solo reclama particiones GPT/MBR). Para probar la extensión, usá
una imagen GPT (`diskutil partitionDisk … GPT` y `mkntfs` sobre la partición). Para "expulsarlo":
`hdiutil detach <device>`.

Para simular un disco con **dos particiones NTFS** (probar que cada una se
detecta y remonta de forma independiente):
```sh
dev-tools/make-ntfs-fixture-multi.sh
hdiutil attach dev-tools/ntfs-fixture-multi.sparseimage
```

## Limitaciones conocidas

- **Discos sin tabla de particiones:** el módulo no los reclama, así que
  quedan con el NTFS de Apple en solo lectura.
- **Primeros auxilios de Utilidad de Discos no está soportado.** Agregar las
  claves de fsck a `FSPersonalities` hace que fskitd deje de encontrar el
  módulo. La reparación se hace desde la app (o con
  `sudo fsck_fskit -t appntfs -y /dev/diskNsM`).
- **macOS reporta el tipo como "MS-DOS (FAT12)"** en `diskutil info`. Es un
  bug cosmético de Apple; `statfs` y DiskArbitration dicen `appntfs`.
- El deep link a Ajustes del Sistema (`x-apple.systempreferences:...`) es
  best-effort: Apple reorganiza Ajustes seguido.
- La escritura está probada con imágenes y con un SSD real. Hacé backup antes
  de confiarle datos importantes.

## Distribución

`.github/workflows/release.yml` compila, firma, tagea y publica un
[GitHub Release](https://github.com/hsandovaltides/app-ntfs-macos/releases)
con el `.zip` de `AppNTFS.app` en cada push a `main` (o sea, en cada PR
mergeado) — el tag es un patch-bump automático sobre el último `vX.Y.Z`
existente (`v0.1.0` si todavía no hay ninguno).

Xcode no puede auto-gestionar la firma en CI sin una sesión de Apple ID, así
que el workflow compila sin firma y firma después con `codesign`, de adentro
hacia afuera: las dylibs, después la extensión (con sus entitlements y su
provisioning profile, que se toma de un secret) y por último la app.

> **Advertencia sobre "Apple Development":** ese tipo de certificado está
> pensado para *desarrollo local*, no para distribución. Un `.app` firmado
> así corre bien en la máquina que generó el certificado, pero en **otra**
> Mac puede directamente no abrir, y el profile de desarrollo de la extensión
> solo vale en los equipos registrados en él. Distribución realmente portable = cuenta de Apple Developer
> Program paga + "Developer ID Application" + notarización. Hasta entonces
> los releases sirven sobre todo para la propia máquina del autor y para
> pruebas.

### Configurar los secrets (una sola vez)

1. Exportá tu certificado de firma desde Keychain Access: buscá
   "Apple Development: ..." en la categoría "My Certificates", clic derecho
   → Exportar → formato `.p12`, con una contraseña.
2. Codificalo en base64:
   ```sh
   base64 -i Certificados.p12 | pbcopy
   ```
3. Encontrá el nombre exacto del certificado:
   ```sh
   security find-identity -v -p codesigning
   ```
   (algo como `Apple Development: tu@email.com (4AKKTNTXC4)`).
4. En GitHub → Settings → Secrets and variables → Actions, agregá:
   - `MACOS_CERTIFICATE_P12` — el base64 del paso 2.
   - `MACOS_CERTIFICATE_PASSWORD` — la contraseña que le pusiste al `.p12`.
   - `KEYCHAIN_PASSWORD` — cualquier contraseña nueva, solo la usa el
     keychain temporal de CI.
   - `MACOS_SIGNING_IDENTITY` — el nombre exacto del paso 3.
   - `FSMODULE_PROVISIONING_PROFILE` — el base64 del provisioning profile de
     `com.appntfs.app.fsmodule` (con la capability "FSKit Module"). Un build
     firmado localmente lo deja en
     `AppNTFS.app/Contents/Extensions/AppNTFSFileSystem.appex/Contents/embedded.provisionprofile`;
     para distribuir, generá uno "Developer ID" en developer.apple.com.

### Notarización (pendiente)

La cuenta paga ya existe; falta crear el certificado "Developer ID
Application" y el profile Developer ID de la extensión. Después:

1. Repetir los pasos de secrets de arriba con el `.p12` de
   "Developer ID Application", y agregar tres secrets más:
   `APPLE_ID`, `APPLE_APP_SPECIFIC_PASSWORD` (generada en appleid.apple.com) y
   `APPLE_TEAM_ID`.
2. En `release.yml`, después del paso "Sign app and FSKit module" y **antes** de
   "Package":

   ```yaml
   - name: Notarize
     env:
       APPLE_ID: ${{ secrets.APPLE_ID }}
       APPLE_PASSWORD: ${{ secrets.APPLE_APP_SPECIFIC_PASSWORD }}
       APPLE_TEAM_ID: ${{ secrets.APPLE_TEAM_ID }}
     run: |
       APP="build/Build/Products/Release/AppNTFS.app"
       # notarytool sube un archivo, no un bundle: se zipea, se envía y se
       # grapa el ticket al .app original (no al zip).
       ditto -c -k --sequesterRsrc --keepParent "${APP}" notarize.zip
       xcrun notarytool submit notarize.zip --wait \
         --apple-id "${APPLE_ID}" \
         --password "${APPLE_PASSWORD}" \
         --team-id "${APPLE_TEAM_ID}"
       xcrun stapler staple "${APP}"
       xcrun stapler validate "${APP}"
   ```

   El "Package" que sigue vuelve a comprimir el `.app` ya grapado, así que el
   zip publicado lleva el ticket adentro.
3. Con eso se puede borrar el `postflight` de `Casks/appntfs.rb` que limpia la
   cuarentena, y el `caveats` que avisa de la firma de desarrollo — dejan de
   hacer falta.

### Qué corre antes del release

`.github/workflows/ci.yml` corre en cada pull request y en cada push a una rama
que no sea `main`: los tests de AppNTFSKit (`swift test`) y una compilación sin
firmar de la app y la extensión (`xcodegen generate` + `xcodebuild`). Eso último
importa más de lo que parece — los targets `AppNTFS` y `AppNTFSFileSystem` solo
existen dentro del proyecto Xcode generado, así que sin Xcode instalado nada los
type-chequea localmente. `release.yml` además depende de un job de tests
(`needs: test`), de modo que un test en rojo impide que se cree el tag.

## Instalar vía Homebrew

Este mismo repo funciona como tap (no hace falta uno separado):

```sh
brew tap hsandovaltides/app-ntfs-macos https://github.com/hsandovaltides/app-ntfs-macos.git
brew trust --cask hsandovaltides/app-ntfs-macos/appntfs
brew install --cask appntfs
```

La línea de `brew trust` hace falta desde Homebrew 6.0, que no carga nada de un
tap de terceros sin confianza explícita — sin ella el `install` corta con
*«Refusing to load cask appntfs from untrusted tap»*. La confianza queda
guardada, así que basta con darla una vez.

`brew upgrade --cask appntfs` alcanza para actualizar. El cask lleva `version`
y `sha256` reales, fijados a un tag concreto: Homebrew compara la versión
instalada contra la del cask y verifica el checksum de lo que descarga. El paso
"Update the cask to this release" de `release.yml` reescribe esas dos líneas y
commitea el cambio en cada release, así que no hay que tocarlas a mano.

> Antes el cask era `version :latest` + `sha256 :no_check`. Eso significaba dos
> cosas: `brew upgrade` no podía distinguir una instalación vieja de una al día
> (había que hacer `brew reinstall`, o `--greedy`), y Homebrew instalaba los
> bytes que viniera que llegaran sin verificar nada.

El cask le saca el atributo de cuarentena automáticamente (la app sigue firmada,
solo no está notarizada — ver "Distribución" arriba). No instala ninguna
dependencia: la extensión NTFS y libntfs-3g vienen dentro de la app.

La app además consulta `releases/latest` de la API pública de GitHub al arrancar
(y cuando se usa "Buscar actualizaciones" en el menú). Si hay algo más nuevo
aparece una entrada "Actualizar a X.Y.Z…" que abre la página del release. Es
solo un aviso: no descarga ni instala nada, y no manda ningún dato — es un GET
sin autenticar a un repositorio público.
