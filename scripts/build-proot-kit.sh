#!/usr/bin/env bash
# Build the Android proot kit (proot + loader + libtalloc + libandroid-shmem +
# libtermux-exec preload) from the Termux packages published for aarch64.
#
# Why fetch the .debs instead of compiling here: the binaries in the kit are
# the exact ones Termux ships for Android 24+ (bionic, /system/bin/linker64),
# already proven on device by the Fase 0 smoke. This script pins the package
# *names* and dereferences the one symlink (libtermux-exec.so ->
# libtermux-exec-ld-preload.so); versions follow the Termux repo index at
# build time. proot itself is GPL-2.0 (see NOTICE-proot.txt, also shipped in
# the app's assets/licenses/proot-GPL-2.0.txt).
#
# Output: $OUT (default: work/proot-kit) with exactly:
#   proot, loader, libtalloc.so.2, libandroid-shmem.so, libtermux-exec.so
# libtermux-exec.so is a dereferenced copy of libtermux-exec-ld-preload.so
# (the SONAME proot links against).
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${OUT:-work/proot-kit}"
rm -rf "$OUT"
mkdir -p "$OUT/extract"
INDEX_URL="https://packages.termux.dev/apt/termux-main/dists/stable/main/binary-aarch64/Packages.gz"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

curl -fsSL -o "$WORK/Packages.gz" "$INDEX_URL"
gzip -dc "$WORK/Packages.gz" > "$WORK/Packages"

fetch_deb() {
  local pkg="$1"
  local file
  file="$(awk -v p="$pkg" '$0=="Package: "p{f=1} f&&/^Filename:/{print $2; exit}' "$WORK/Packages")"
  [[ -n "$file" ]] || { echo "package not in index: $pkg" >&2; exit 1; }
  echo "termux $pkg deb: $file"
  curl -fsSL -o "$WORK/$pkg.deb" "https://packages.termux.dev/apt/termux-main/$file"
  (cd "$WORK" && ar x "$pkg.deb" && tar -xJf data.tar.xz -C "$OLDPWD/$OUT/extract")
}

fetch_deb proot
fetch_deb libtalloc
fetch_deb termux-exec
fetch_deb libandroid-shmem

pick() { find "$OUT/extract" -type f -name "$1" | head -1; }

cp "$(pick proot)" "$OUT/proot"
cp "$(pick loader)" "$OUT/loader"
cp "$(pick 'libtalloc.so.2')" "$OUT/libtalloc.so.2"
cp "$(pick 'libandroid-shmem.so')" "$OUT/libandroid-shmem.so"
cp "$(pick 'libtermux-exec-ld-preload.so')" "$OUT/libtermux-exec.so"
chmod 755 "$OUT/proot" "$OUT/loader"
rm -f "$OUT/copyright"
rm -rf "$OUT/extract"

echo "== proot kit =="
ls -la "$OUT"
for so in "$OUT"/*.so; do
  echo "-- $so"
  readelf -d "$so" 2>/dev/null | grep -E 'NEEDED|SONAME' || true
done
