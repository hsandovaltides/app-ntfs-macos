#!/bin/bash
#
# Copies libntfs-3g — and whatever Homebrew dylibs it pulls in — into
# AppNTFS.app/Contents/Frameworks for the FSKit module, rewrites the load
# commands to @rpath, re-signs, and ships the LGPL notice.
#
# The module links the ntfs-3g-mac keg's libntfs-3g by absolute path at build
# time (project.yml); at run time it loads this copy through its rpath. Linked
# dynamically on purpose: libntfs-3g is LGPLv2.
#
# Run as an Xcode build phase (see project.yml). Outside Xcode, set
# BUILT_PRODUCTS_DIR / CONTENTS_FOLDER_PATH by hand.
set -euo pipefail

: "${BUILT_PRODUCTS_DIR:?must run as an Xcode build phase}"
: "${CONTENTS_FOLDER_PATH:?must run as an Xcode build phase}"

CONTENTS="$BUILT_PRODUCTS_DIR/$CONTENTS_FOLDER_PATH"
FRAMEWORKS_DIR="$CONTENTS/Frameworks"
FSMODULE="$CONTENTS/Extensions/AppNTFSFileSystem.appex"
mkdir -p "$FRAMEWORKS_DIR"

if [ ! -d "$FSMODULE" ]; then
    echo "error: $FSMODULE is missing — nothing to embed libntfs-3g for"
    exit 1
fi

# The OS dylib cache: not ours to ship.
is_system_library() {
    case "$1" in
        /usr/lib/*|/System/*|@rpath/*|@executable_path/*|@loader_path/*) return 0 ;;
        *) return 1 ;;
    esac
}

# Plain newline-separated lists: macOS ships bash 3.2 (no associative arrays).
QUEUE=""      # dependencies still to process
COPIED=""     # paths already copied into Frameworks

contains_line() {
    printf '%s\n' "$2" | grep -qxF "$1"
}

# `otool -L` prints the file name on line 1 and one dependency per line after.
enqueue() {
    local dependency
    for dependency in $(otool -L "$1" | tail -n +2 | awk '{print $1}'); do
        is_system_library "$dependency" && continue
        contains_line "$dependency" "$QUEUE" && continue
        QUEUE="$QUEUE$dependency
"
    done
}

# Debug builds split the module's code into a .debug.dylib, so every Mach-O in
# its MacOS directory is a root, not just the main executable.
for target in "$FSMODULE/Contents/MacOS/"*; do
    [ -f "$target" ] && enqueue "$target"
done

# The worklist grows while it is walked (a copied library can pull in more).
while :; do
    pending=""
    for dependency in $(printf '%s' "$QUEUE"); do
        contains_line "$dependency" "$COPIED" && continue
        pending="$dependency"
        break
    done
    [ -n "$pending" ] || break

    if [ ! -f "$pending" ]; then
        echo "error: $pending is required by the FSKit module but does not exist"
        exit 1
    fi
    # Homebrew reaches one library by more than one path (opt/ symlink vs
    # Cellar/ install name); both get recorded for the rewrite, the file is
    # copied once, keyed on its basename.
    name="$(basename "$pending")"
    already_copied=0
    for done_path in $(printf '%s' "$COPIED"); do
        [ "$(basename "$done_path")" = "$name" ] && already_copied=1
    done
    COPIED="$COPIED$pending
"
    [ "$already_copied" = "1" ] && continue
    install -m 755 "$pending" "$FRAMEWORKS_DIR/$name"
    enqueue "$FRAMEWORKS_DIR/$name"
done

if [ ! -f "$FRAMEWORKS_DIR/libntfs-3g.91.dylib" ]; then
    echo "error: the FSKit module is embedded but libntfs-3g was not"
    exit 1
fi

rewrite() {
    local target="$1" original
    for original in $(printf '%s' "$COPIED"); do
        install_name_tool -change "$original" "@rpath/$(basename "$original")" "$target" 2>/dev/null || true
    done
}

for library in "$FRAMEWORKS_DIR"/*; do
    [ -f "$library" ] || continue
    install_name_tool -id "@rpath/$(basename "$library")" "$library"
    rewrite "$library"
done
for target in "$FSMODULE/Contents/MacOS/"*; do
    [ -f "$target" ] && rewrite "$target"
done

# install_name_tool invalidates signatures. Libraries first, then the module —
# keeping the entitlements and profile Xcode signed it with.
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
[ -z "$IDENTITY" ] && IDENTITY="-"
# Library validation needs a Team ID, which ad-hoc signatures lack.
HARDENED_RUNTIME_FLAGS="--options runtime"
[ "$IDENTITY" = "-" ] && HARDENED_RUNTIME_FLAGS=""

for target in "$FRAMEWORKS_DIR"/*; do
    [ -f "$target" ] || continue
    codesign --force --sign "$IDENTITY" --timestamp=none $HARDENED_RUNTIME_FLAGS "$target"
done
for target in "$FSMODULE/Contents/MacOS/"*; do
    [ "$target" = "$FSMODULE/Contents/MacOS/AppNTFSFileSystem" ] && continue
    codesign --force --sign "$IDENTITY" --timestamp=none $HARDENED_RUNTIME_FLAGS "$target"
done
codesign --force --sign "$IDENTITY" --timestamp=none $HARDENED_RUNTIME_FLAGS \
    --preserve-metadata=entitlements,requirements,flags "$FSMODULE"

# LGPLv2 obligation: ship the licence and say where the source is. The keg
# root holds COPYING.LIB and AUTHORS; its resolved path carries the version.
LIBNTFS="$(printf '%s' "$COPIED" | grep -m1 'libntfs-3g')"
SOURCE_ROOT="$(cd "$(dirname "$LIBNTFS")/.." && pwd -P)"
SOURCE_VERSION="$(basename "$SOURCE_ROOT")"

LICENSE_DIR="$CONTENTS/Resources/ntfs-3g"
mkdir -p "$LICENSE_DIR"
rm -f "$LICENSE_DIR/COPYING"
for licence in COPYING.LIB AUTHORS; do
    if [ -f "$SOURCE_ROOT/$licence" ]; then
        install -m 644 "$SOURCE_ROOT/$licence" "$LICENSE_DIR/$licence"
    fi
done

cat > "$LICENSE_DIR/README.txt" <<NOTICE
AppNTFS incluye una copia de la librería libntfs-3g (en Contents/Frameworks),
que usa su extensión del sistema de archivos.

libntfs-3g NO forma parte de AppNTFS: es obra del proyecto ntfs-3g y se
distribuye bajo la GNU Lesser General Public License v2 (ver COPYING.LIB). Los
autores están listados en AUTHORS. AppNTFS la enlaza dinámicamente.

El código fuente correspondiente está disponible en:

    https://github.com/tuxera/ntfs-3g

La versión empotrada en esta copia de AppNTFS es la $SOURCE_VERSION, tal como la
empaqueta la fórmula ntfs-3g-mac del tap gromgit/homebrew-fuse:

    https://github.com/gromgit/homebrew-fuse

Los únicos cambios aplicados son de reubicación: sus rutas de carga se
reescriben con install_name_tool para que apunten dentro del bundle, y se
vuelve a firmar. El script que hace eso es Scripts/embed-ntfs-3g.sh en el
repositorio de AppNTFS.
NOTICE

echo "Embedded libntfs-3g $SOURCE_VERSION ($(ls -1 "$FRAMEWORKS_DIR" | wc -l | tr -d ' ') libraries)"
