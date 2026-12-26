#!/bin/bash
# Assemble the apt repository: the locally built kernel packages, a proxmox-default-kernel meta
# package that points Proxmox VE at them, and the Asahi boot packages a 7.x kernel needs.
#
# usage: mkrepo.sh <dir with kernel .debs> <output dir> [gpg key id]
#   Without a key id the repository is unsigned and only usable with [trusted=yes].
set -euo pipefail
debs=$(readlink -f "${1:?usage: mkrepo.sh <deb dir> <output dir> [gpg key id]}")
mkdir -p "${2:?}"; out=$(readlink -f "$2"); key=${3:-}
SUITE=trixie; SERIES=7.3
# m1n1 >= 2.0 and matching asahi-scripts: Debian trixie ships m1n1 1.4, which does not hand the
# USB-C PHY tunables to a 7.x kernel. Both are arch-independent enough to install on trixie.
BOOT_DEBS="pool/main/m/m1n1/m1n1_2.0.1-1_arm64.deb pool/main/a/asahi-scripts/asahi-scripts_20261205-1_all.deb"

pool="$out/pool"; dist="$out/dists/$SUITE"; bin="$dist/main/binary-arm64"
rm -rf "$out/dists"; mkdir -p "$pool" "$bin"
find "$debs" -maxdepth 1 -name '*.deb' ! -name '*dbgsym*' ! -name '*signed-template*' \
    ! -name 'proxmox-kernel-libc-dev*' -exec cp -u {} "$pool/" \;
for d in $BOOT_DEBS; do
    [ -f "$pool/$(basename "$d")" ] || curl -fsSL -o "$pool/$(basename "$d")" "http://deb.debian.org/debian/$d"
done

# proxmox-ve depends on proxmox-default-kernel, whose official version depends on the generic
# arm64 kernel. Ship our own that depends on the Asahi series instead.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/pdk/DEBIAN" "$tmp/pdk/usr/share/doc/proxmox-default-kernel"
cat > "$tmp/pdk/DEBIAN/control" <<CTL
Package: proxmox-default-kernel
Version: 9.9.0+asahi1
Architecture: all
Maintainer: pve-asahi maintainers <noreply@invalid>
Section: kernel
Priority: optional
Depends: proxmox-kernel-$SERIES
Description: Default Proxmox kernel for Apple Silicon (Asahi build)
 Replaces the official meta package, so that Proxmox VE on Apple Silicon
 depends on the proxmox-kernel-$SERIES build with the Asahi Linux patches
 instead of the generic arm64 kernel, which does not boot on this hardware.
 .
 Unofficial package, not provided or supported by Proxmox Server Solutions.
CTL
echo "Unofficial meta package, see the pve-asahi project." > "$tmp/pdk/usr/share/doc/proxmox-default-kernel/README"
dpkg-deb --root-owner-group -b "$tmp/pdk" "$pool/proxmox-default-kernel_9.9.0+asahi1_all.deb" >/dev/null

(cd "$out" && apt-ftparchive --arch arm64 packages pool > "$bin/Packages")
gzip -9kf "$bin/Packages"
apt-ftparchive -o APT::FTPArchive::Release::Origin=pve-asahi -o APT::FTPArchive::Release::Label=pve-asahi \
    -o APT::FTPArchive::Release::Suite=$SUITE -o APT::FTPArchive::Release::Codename=$SUITE \
    -o APT::FTPArchive::Release::Architectures=arm64 -o APT::FTPArchive::Release::Components=main \
    release "$dist" > "$tmp/Release" && mv "$tmp/Release" "$dist/Release"
if [ -n "$key" ]; then
    gpg --batch --yes -u "$key" --clearsign -o "$dist/InRelease" "$dist/Release"
    gpg --batch --yes -u "$key" -abs -o "$dist/Release.gpg" "$dist/Release"
    gpg --batch --yes --export "$key" > "$out/pve-asahi-archive-keyring.gpg"
    echo "signed with $key"
else
    echo "WARNING: repository is unsigned" >&2
fi
grep -E '^(Package|Version):' "$bin/Packages" | paste - - | awk '{print $2, $4}'
