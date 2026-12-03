#!/usr/bin/env bash
# Builds an NTFS image with known files, then reads it back through
# AppNTFSFileSystem/NTFSBridge.c and compares checksums. Needs ntfs-3g-mac
# (mkntfs, ntfscp) — build-time only, the module itself links libntfs-3g.
set -euo pipefail

PREFIX="${NTFS3G_PREFIX:-/opt/homebrew/opt/ntfs-3g-mac}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

clang -Wall -Werror -o "$WORK/check" \
    -I"$PREFIX/include" -L"$PREFIX/lib" -lntfs-3g \
    "$ROOT/dev-tools/ntfs-bridge-check.c" "$ROOT/AppNTFSFileSystem/NTFSBridge.c"

IMAGE="$WORK/volume.img"
mkfile -n 64m "$IMAGE"
"$PREFIX/sbin/mkntfs" -q -F -f -L "Prueba Ñandú" "$IMAGE"

# Sizes chosen to end mid-sector and to span many clusters.
head -c 1 /dev/urandom > "$WORK/one-byte.bin"
head -c 123457 /dev/urandom > "$WORK/odd-size.bin"
head -c 5000000 /dev/urandom > "$WORK/large.bin"
printf 'hola\n' > "$WORK/Año–niño.txt"
for file in one-byte.bin odd-size.bin large.bin "Año–niño.txt"; do
    "$PREFIX/sbin/ntfscp" -q "$IMAGE" "$WORK/$file" "/$file"
done

"$WORK/check" "$IMAGE" list | tee "$WORK/listing"
# Names come back decomposed (NFD), the form macOS uses; lookups take either.
nfd() { printf '%s' "$1" | iconv -f UTF-8 -t UTF-8-MAC; }
grep -qF "$(printf 'label\t%s\t' "$(nfd 'Prueba Ñandú')")" "$WORK/listing" || { echo "FAIL: label"; exit 1; }
for file in one-byte.bin odd-size.bin large.bin "Año–niño.txt"; do
    grep -qF "$(nfd "$file")" "$WORK/listing" || { echo "FAIL: $file not listed"; exit 1; }
    "$WORK/check" "$IMAGE" cat "$file" > "$WORK/out"
    cmp -s "$WORK/$file" "$WORK/out" || { echo "FAIL: $file content differs"; exit 1; }
    echo "ok  $file"
done
# Case-insensitive, like Windows.
"$WORK/check" "$IMAGE" cat ODD-SIZE.BIN | cmp -s "$WORK/odd-size.bin" - || { echo "FAIL: case-insensitive lookup"; exit 1; }
echo "ok  case-insensitive lookup"
# System files ($MFT, $LogFile…) must not show up.
if grep -q $'\t\\$' "$WORK/listing"; then echo "FAIL: metadata files listed"; exit 1; fi
echo "ok  read side"

# ---- Writing ---------------------------------------------------------------
B="$WORK/check"
fail() { echo "FAIL: $*"; exit 1; }
# ntfs-3g's own reader, independent of the bridge.
ntfscat_() { "$PREFIX/bin/ntfscat" -f "$IMAGE" "$1"; }
# After each step: $MFT and its mirror, the boot sectors, and the volume
# marked clean by the unmount. Shallow — there is no chkdsk for macOS; the
# directory indexes are checked by reading them back with ntfsls/ntfscat.
consistent() {
    "$PREFIX/bin/ntfsfix" -n "$IMAGE" > "$WORK/fix" 2>&1 || { cat "$WORK/fix"; fail "ntfsfix after $1"; }
    "$PREFIX/bin/ntfsinfo" -m -f "$IMAGE" > "$WORK/info" 2>/dev/null
    grep -q "Volume Flags: 0x0000" "$WORK/info" || fail "volume left dirty after $1"
}

head -c 3333333 /dev/urandom > "$WORK/new.bin"
"$B" "$IMAGE" mkdir "Carpeta Ñ"
"$B" "$IMAGE" mkdir "Carpeta Ñ/sub"
"$B" "$IMAGE" put "Carpeta Ñ/sub/nuevo.bin" "$WORK/new.bin"
"$B" "$IMAGE" put "Carpeta Ñ/vacío.txt" /dev/null
consistent "create + write"
ntfscat_ "/Carpeta Ñ/sub/nuevo.bin" | cmp -s "$WORK/new.bin" - || fail "written file differs (ntfscat)"
"$B" "$IMAGE" cat "carpeta ñ/SUB/nuevo.bin" | cmp -s "$WORK/new.bin" - || fail "written file differs (bridge)"
echo "ok  mkdir, create, write"

"$B" "$IMAGE" put "carpeta ñ/VACÍO.TXT" /dev/null 2>/dev/null && fail "duplicate name differing in case accepted"
echo "ok  case-insensitive duplicate refused"

# Extend past the end, shrink, and empty.
"$B" "$IMAGE" truncate "odd-size.bin" 200000
head -c 123457 "$WORK/odd-size.bin" > "$WORK/expected"; head -c 76543 /dev/zero >> "$WORK/expected"
ntfscat_ "/odd-size.bin" | cmp -s "$WORK/expected" - || fail "grow by truncate"
"$B" "$IMAGE" truncate "large.bin" 1000
head -c 1000 "$WORK/large.bin" > "$WORK/expected"
ntfscat_ "/large.bin" | cmp -s "$WORK/expected" - || fail "shrink by truncate"
"$B" "$IMAGE" truncate "one-byte.bin" 0
[ "$(ntfscat_ /one-byte.bin | wc -c | tr -d ' ')" = 0 ] || fail "truncate to zero"
consistent "truncate"
echo "ok  truncate (grow, shrink, zero)"

"$B" "$IMAGE" touch "Año–niño.txt" 1000000000
[ "$("$B" "$IMAGE" stat "Año–niño.txt" | cut -f2)" = 1000000000 ] || fail "set times"
"$B" "$IMAGE" hide "Año–niño.txt"
[ "$("$B" "$IMAGE" stat "Año–niño.txt" | cut -f3)" = 1 ] || fail "hidden flag"
consistent "set times"
echo "ok  times, hidden flag"

"$B" "$IMAGE" ln "Carpeta Ñ/sub/nuevo.bin" "enlace.bin"
[ "$("$B" "$IMAGE" stat "enlace.bin" | cut -f4)" = 2 ] || fail "link count after ln"
"$B" "$IMAGE" ln "Carpeta Ñ" "dir-link" 2>/dev/null && fail "hard link to a directory accepted"
"$B" "$IMAGE" rm "enlace.bin"
ntfscat_ "/Carpeta Ñ/sub/nuevo.bin" | cmp -s "$WORK/new.bin" - || fail "removing one link lost the data"
consistent "link"
echo "ok  hard links"

# Renames: same directory, across directories, case only, over an existing
# file, a non-empty directory, and the refusals.
"$B" "$IMAGE" mv "Año–niño.txt" "Renombrado.txt"
"$B" "$IMAGE" mv "Renombrado.txt" "Carpeta Ñ/sub/Renombrado.txt"
"$B" "$IMAGE" mv "Carpeta Ñ/sub/Renombrado.txt" "Carpeta Ñ/sub/RENOMBRADO.txt"
"$PREFIX/bin/ntfsls" -f "$IMAGE" -p "/Carpeta Ñ/sub" > "$WORK/left"
grep -qx "RENOMBRADO.txt" "$WORK/left" || fail "case-only rename"
[ "$(ntfscat_ "/Carpeta Ñ/sub/RENOMBRADO.txt")" = hola ] || fail "content after renames"
"$B" "$IMAGE" mv "odd-size.bin" "Carpeta Ñ/vacío.txt"
[ "$("$B" "$IMAGE" stat "Carpeta Ñ/vacío.txt" | cut -f1)" = 200000 ] || fail "rename over a file"
"$B" "$IMAGE" mv "Carpeta Ñ" "Movida"
"$B" "$IMAGE" mkdir "Destino"
"$B" "$IMAGE" mv "Movida" "Destino/Movida"
ntfscat_ "/Destino/Movida/sub/nuevo.bin" | cmp -s "$WORK/new.bin" - || fail "content after moving a directory"
"$B" "$IMAGE" mv "Destino" "Destino/Movida/sub/x" 2>/dev/null && fail "directory moved into itself"
"$B" "$IMAGE" mkdir "Otro"; "$B" "$IMAGE" put "Otro/f" /dev/null
"$B" "$IMAGE" mv "Destino/Movida" "Otro" 2>/dev/null && fail "rename over a non-empty directory"
"$B" "$IMAGE" mv "large.bin" "Otro" 2>/dev/null && fail "file renamed over a directory"
consistent "rename"
echo "ok  rename"

# Names Windows can't open are refused; a refused rename must not have
# removed the file it would have replaced.
for bad in "a:b" "q?" "pipe|x" "trailing." "trailing " "CON" "nul.txt" "com1.log" $'tab\tname'; do
    "$B" "$IMAGE" put "Otro/$bad" /dev/null 2>/dev/null && fail "forbidden name accepted: $bad"
done
"$B" "$IMAGE" mkdir "Otro/x:y" 2>/dev/null && fail "forbidden directory name accepted"
"$B" "$IMAGE" mv "Otro/f" "Otro/f?" 2>/dev/null && fail "rename to a forbidden name accepted"
"$B" "$IMAGE" put "Otro/console.txt" /dev/null || fail "CON prefix wrongly refused"
consistent "forbidden names"
echo "ok  Windows-forbidden names refused"

"$B" "$IMAGE" rm "Destino" 2>/dev/null && fail "non-empty directory removed"
"$B" "$IMAGE" rm "Destino/Movida/sub/nuevo.bin"
"$B" "$IMAGE" rm "Destino/Movida/sub/RENOMBRADO.txt"
"$B" "$IMAGE" rm "Destino/Movida/sub"
"$B" "$IMAGE" rm "large.bin"
consistent "remove"
"$PREFIX/bin/ntfsls" -f "$IMAGE" -p "/Destino/Movida" > "$WORK/left"
grep -qx sub "$WORK/left" && fail "removed directory still listed"
echo "ok  remove"

# The space taken by the removed files has to come back.
before="$(head -1 "$WORK/listing" | cut -f3 | cut -d/ -f1)"
after="$("$B" "$IMAGE" list | head -1 | cut -f3 | cut -d/ -f1)"
[ "$after" -ge "$((before - 50))" ] || fail "free space not reclaimed ($before → $after)"
echo "ok  free space reclaimed ($before → $after clusters)"

# A full disk refuses the write and leaves a consistent volume that still
# works once space is freed.
head -c 80000000 /dev/urandom > "$WORK/too-big.bin"
"$B" "$IMAGE" put "too-big.bin" "$WORK/too-big.bin" 2> "$WORK/err" && fail "80 MB written to a 64 MB volume"
grep -q "No space left" "$WORK/err" || { cat "$WORK/err"; fail "full disk reported as something else"; }
consistent "disk full"
"$B" "$IMAGE" rm "too-big.bin"
"$B" "$IMAGE" put "after-full.bin" "$WORK/new.bin"
ntfscat_ "/after-full.bin" | cmp -s "$WORK/new.bin" - || fail "write after freeing space"
consistent "write after disk full"
echo "ok  disk full"

# The FSKit module's fsck: clean here; refused once Windows is hibernated,
# which read-write mounts must refuse too while reading still works.
[ "$("$B" "$IMAGE" check)" = clean ] || fail "check on a clean volume"
{ printf 'hibr'; head -c 8188 /dev/zero; } > "$WORK/hiberfil.sys"
"$PREFIX/sbin/ntfscp" -q -f "$IMAGE" "$WORK/hiberfil.sys" /hiberfil.sys
"$B" "$IMAGE" check > "$WORK/check-result" && fail "check passed on a hibernated volume"
grep -q "not permitted" "$WORK/check-result" || { cat "$WORK/check-result"; fail "hibernation reported as something else"; }
"$B" "$IMAGE" mkdir "while-hibernated" 2>/dev/null && fail "read-write mount accepted while hibernated"
"$B" "$IMAGE" repair > /dev/null && fail "repair of a hibernated volume"
"$B" "$IMAGE" cat "after-full.bin" | cmp -s "$WORK/new.bin" - || fail "reading a hibernated volume"
# Resuming, Windows wipes the signature; no NTFS tool may write here meanwhile,
# so it is wiped in the image directly (the only "hibr" followed by zeros).
python3 - "$IMAGE" <<'PY'
import mmap, sys
with open(sys.argv[1], "r+b") as f, mmap.mmap(f.fileno(), 0) as image:
    at = image.find(b"hibr" + bytes(64))
    assert at >= 0 and image.find(b"hibr" + bytes(64), at + 1) < 0
    image[at:at + 4] = bytes(4)
PY
[ "$("$B" "$IMAGE" check)" = clean ] || fail "check after Windows resumed"
"$B" "$IMAGE" mkdir "after-hibernation" || fail "read-write mount after Windows resumed"
echo "ok  check (fsck): clean, hibernated"

# Fast startup: Windows left its metadata cached in a version 2.0 $LogFile.
# The read-write mount refuses it, as before; repair (fsck -y) releases it.
LOG_LCN=$("$PREFIX/bin/ntfsinfo" -v -i 2 "$IMAGE" 2>/dev/null | awk '/Runlist:/ {getline; print $2; exit}')
LOG_SIZE=$("$PREFIX/bin/ntfsinfo" -v -i 2 "$IMAGE" 2>/dev/null | awk '/Data Size:/ {print $3; exit}')
CLUSTER=$("$PREFIX/bin/ntfsinfo" -m "$IMAGE" 2>/dev/null | awk '/Cluster Size:/ {print $3; exit}')
python3 -I "$ROOT/dev-tools/make-fast-startup-logfile.py" "$IMAGE" $((LOG_LCN * CLUSTER)) "$LOG_SIZE"
[ "$("$B" "$IMAGE" check)" = "Operation not permitted" ] || fail "fast startup not detected"
"$B" "$IMAGE" mkdir "while-cached" 2>/dev/null && fail "read-write mount accepted with a fast-startup cache"
[ "$("$B" "$IMAGE" repair)" = clean ] || fail "repair of a fast-startup cache"
[ "$("$B" "$IMAGE" check)" = clean ] || fail "check after repair"
"$B" "$IMAGE" cat "after-full.bin" | cmp -s "$WORK/new.bin" - || fail "data after repair"
consistent || fail "inconsistent after repair"
echo "ok  repair (fsck -y): fast startup released"

# Extended attributes are named streams, as ntfs-3g writes them on macOS.
"$B" "$IMAGE" put "xattrs.txt" "$WORK/new.bin" || fail "xattr file"
"$B" "$IMAGE" xattr-set "xattrs.txt" com.apple.FinderInfo uno || fail "xattr set"
"$B" "$IMAGE" xattr-set "xattrs.txt" "etiqueta ñ" dos create || fail "xattr create"
"$B" "$IMAGE" xattr-set "xattrs.txt" "etiqueta ñ" tres create 2>/dev/null && fail "xattr create over an existing one"
"$B" "$IMAGE" xattr-set "xattrs.txt" ausente x replace 2>/dev/null && fail "xattr replace of a missing one"
# Listed names come back decomposed (NFD), as file names do.
[ "$("$B" "$IMAGE" xattr-list "xattrs.txt" | sort | tr '\n' '|')" = "com.apple.FinderInfo|$(printf 'etiqueta n\xcc\x83')|" ] || fail "xattr list"
[ "$("$PREFIX/bin/ntfscat" -f -a 0x80 -n com.apple.FinderInfo "$IMAGE" xattrs.txt)" = uno ] || fail "xattr as an ntfs-3g named stream"
"$B" "$IMAGE" cat "xattrs.txt" | cmp -s "$WORK/new.bin" - || fail "contents changed by xattrs"
"$B" "$IMAGE" xattr-rm "xattrs.txt" com.apple.FinderInfo || fail "xattr remove"
"$B" "$IMAGE" xattr-get "xattrs.txt" com.apple.FinderInfo 2>/dev/null && fail "removed xattr still there"
[ "$("$B" "$IMAGE" xattr-get "xattrs.txt" "etiqueta ñ")" = dos ] || fail "xattr get"
consistent || fail "inconsistent after xattrs"
echo "ok  extended attributes (named streams)"

# ---- Random operations against a mirror -----------------------------------
# FUZZ_OPERATIONS=20000 dev-tools/check-ntfs-bridge.sh for a longer run.
clang -Wall -Werror -o "$WORK/fuzz" -I"$PREFIX/include" -L"$PREFIX/lib" -lntfs-3g \
    "$ROOT/dev-tools/ntfs-bridge-fuzz.c" "$ROOT/AppNTFSFileSystem/NTFSBridge.c"
IMAGE="$WORK/fuzz.img"
mkfile -n 256m "$IMAGE"
"$PREFIX/sbin/mkntfs" -q -F -f "$IMAGE" 2>/dev/null
MIRROR="$WORK/mirror"
mkdir "$MIRROR"
"$WORK/fuzz" "$IMAGE" "$MIRROR" "${FUZZ_OPERATIONS:-3000}" || fail "random operations"
consistent "random operations"
# Every directory lists the same names, every file has the same bytes — read
# back by ntfs-3g's tools, not the bridge.
(cd "$MIRROR" && find . -mindepth 1) | sed 's|^\.||' > "$WORK/paths"
while IFS= read -r path; do
    if [ -d "$MIRROR$path" ]; then
        ls -A "$MIRROR$path" | sort > "$WORK/expected"
        "$PREFIX/bin/ntfsls" -f "$IMAGE" -p "$path" | { grep -vx "\.\|\.\." || true; } | sort > "$WORK/actual"
        cmp -s "$WORK/expected" "$WORK/actual" || { diff "$WORK/expected" "$WORK/actual"; fail "listing of $path"; }
    else
        ntfscat_ "$path" | cmp -s "$MIRROR$path" - || fail "content of $path"
    fi
done < "$WORK/paths"
ls -A "$MIRROR" | sort > "$WORK/expected"
"$PREFIX/bin/ntfsls" -f "$IMAGE" -p / | sort > "$WORK/actual"
cmp -s "$WORK/expected" "$WORK/actual" || fail "root listing"
echo "ok  random operations ($(wc -l < "$WORK/paths" | tr -d ' ') entries match the mirror)"
echo "PASS"
