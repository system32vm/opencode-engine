#!/usr/bin/env bash
# Assemble a minimal Debian 13 (trixie) arm64 rootfs for the engine bundles:
# minbase + extras, stripped, with the official OpenCode glibc binary in
# /usr/local/bin. Runs in GitHub Actions (ubuntu-24.04-arm) under sudo.
set -euo pipefail
cd "$(dirname "$0")/.."

WORK="${WORK:-work/rootfs-build}"
rm -rf "$WORK"
mkdir -p "$WORK"
ROOTFS="$WORK/rootfs"
SUITE="${DEBIAN_SUITE:-trixie}"
MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"

echo "== trixie archive keyrings (the host Ubuntu keyring predates trixie) =="
KEYRING_DEB="$(curl -fsSL https://deb.debian.org/debian/pool/main/d/debian-archive-keyring/ | grep -oE 'debian-archive-keyring_[^\"]+_all\.deb' | sort -V | tail -1)"
echo "keyring deb: $KEYRING_DEB"
curl -fsSL -o "$WORK/keyring.deb" "https://deb.debian.org/debian/pool/main/d/debian-archive-keyring/$KEYRING_DEB"
mkdir -p "$WORK/keyring"
(cd "$WORK/keyring" && ar x ../keyring.deb data.tar.xz && tar -xJf data.tar.xz ./usr/share/keyrings)
KEYRING_DIR="$WORK/keyring/usr/share/keyrings"

echo "== mmdebstrap minbase $SUITE arm64 =="
mmdebstrap --mode=root --architectures=arm64 --variant=minbase \
  --keyring="$KEYRING_DIR" \
  "$SUITE" "$ROOTFS" "$MIRROR"

echo "== install the same keyrings inside the rootfs for later apt runs =="
cp "$KEYRING_DIR"/*.gpg "$ROOTFS/usr/share/keyrings/"

echo "== apt config (no recommends, sandbox root for proot) =="
mkdir -p "$ROOTFS/etc/apt/apt.conf.d"
cat > "$ROOTFS/etc/apt/apt.conf.d/99-opencode-engine" <<'EOF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::Languages "none";
DPkg::Options { "--force-unsafe-io"; }
APT::Sandbox::User "root";
EOF

echo "== extra packages =="
# Real chroot here: the CI runner is native arm64 and we already run as root.
# (proot is only needed on the Android device, in the smoke test.)
chroot "$ROOTFS" \
  /usr/bin/env -i HOME=/root LANG=C.UTF-8 PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  /bin/bash -c 'apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl git jq less openssh-client ripgrep'

echo "== official OpenCode binary (latest anomalyco release, glibc arm64) =="
VER="$(curl -fsSL https://api.github.com/repos/anomalyco/opencode/releases/latest | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"].removeprefix("v"))')"
echo "upstream opencode: $VER"
BASE="https://github.com/anomalyco/opencode/releases/download/v$VER"
curl -fsSL -o "$WORK/opencode-linux-arm64.tar.gz" "$BASE/opencode-linux-arm64.tar.gz"
curl -fsSL -o "$WORK/SHA256SUMS.up" "$BASE/SHA256SUMS"
(cd "$WORK" && grep " opencode-linux-arm64.tar.gz$" SHA256SUMS.up | sha256sum -c -)
tar -xzf "$WORK/opencode-linux-arm64.tar.gz" -C "$WORK"
install -m 0755 "$WORK/opencode" "$ROOTFS/usr/local/bin/opencode"
printf 'VERSION=%s\nDEBIAN=%s\nARCH=aarch64\n' "$VER" "$SUITE" > "$ROOTFS/etc/opencode-engine-release"

echo "== global AGENTS.md for the root user =="
mkdir -p "$ROOTFS/root/.config/opencode"
cat > "$ROOTFS/root/.config/opencode/AGENTS.md" <<EOF
# This environment

You are inside a Debian 13 (trixie) arm64 rootfs running under proot on Android.

- You are root. There is no systemd: do not try to start services with it.
- Run \`apt-get update\` before the first install of anything.
- Install tools with apt, e.g. \`apt-get install -y python3 make\`.
- Your working directory is /root. Shared phone storage, when bound, is at /mnt/shared.
EOF

echo "== resolv.conf default (the app overwrites it at install time) =="
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$ROOTFS/etc/resolv.conf"
printf '127.0.0.1 localhost\n' > "$ROOTFS/etc/hosts"

echo "== strip =="
# path-exclude style cleanup. Keep copyright files and common-licenses for
# license compliance; everything else under doc/man/info/locale goes.
find "$ROOTFS/usr/share/doc" -type f ! -name copyright -delete 2>/dev/null || true
find "$ROOTFS/usr/share/doc" -mindepth 1 -type d -empty -delete 2>/dev/null || true
rm -rf "$ROOTFS/usr/share/man" "$ROOTFS/usr/share/info" "$ROOTFS/usr/share/lintian" \
       "$ROOTFS/usr/share/bash-completion" \
       "$ROOTFS/usr/share/i18n" \
       "$ROOTFS/var/lib/apt/lists"/* "$ROOTFS/var/cache/apt/archives"/*.deb \
       "$ROOTFS/var/log"/* "$ROOTFS/tmp"/*
find "$ROOTFS/usr/lib/locale" -mindepth 1 -maxdepth 1 ! -name 'C*' -exec rm -rf {} + 2>/dev/null || true
find "$ROOTFS/usr/share/locale" -mindepth 1 -maxdepth 1 ! -name 'C*' -exec rm -rf {} + 2>/dev/null || true

echo "== final apt cleanup (lists/cache must not ship) =="
chroot "$ROOTFS" \
  /usr/bin/env -i HOME=/root LANG=C.UTF-8 PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  /bin/bash -c 'apt-get clean; rm -rf /var/lib/apt/lists/* /var/cache/* /var/log/* /tmp/*; find /var/log -type f -exec truncate -s 0 {} + 2>/dev/null || true'

echo "== report =="
echo "files: $(find "$ROOTFS" | wc -l)"
du -sh "$ROOTFS"
# proot binds /dev /proc /sys /run from the host at runtime, so their contents
# must not ship (device nodes also cannot be created by a plain extraction on
# Android). Dereference hardlinks: toybox tar on the device cannot recreate
# them reliably, and duplicated files are a few MB at most here.
tar --hard-dereference \
  --exclude='./dev/*' --exclude='./proc/*' --exclude='./sys/*' --exclude='./run/*' \
  -C "$ROOTFS" -czf "$WORK/rootfs.tar.gz" .
echo "tar.gz: $(du -h "$WORK/rootfs.tar.gz" | cut -f1)"
sha256sum "$WORK/rootfs.tar.gz" | tee "$WORK/rootfs.sha256"
echo "ROOTFS_TAR=$WORK/rootfs.tar.gz"
echo "UPSTREAM_VERSION=$VER"
if [[ "${PUBLISH:-}" == "1" ]]; then
  BUNDLE_NAME="opencode-engine-debian-$VER-aarch64.tar.gz"
  cp "$WORK/rootfs.tar.gz" "$WORK/$BUNDLE_NAME"
  (cd "$WORK" && sha256sum "$BUNDLE_NAME" > SHA256SUMS.txt)
  echo "BUNDLE_NAME=$BUNDLE_NAME"
  echo "BUNDLE_SHA256=$(cut -d' ' -f1 "$WORK/SHA256SUMS.txt")"
fi
