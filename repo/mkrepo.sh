#!/bin/bash
# Assemble the apt repository: the locally built kernel packages, the packages from packages/,
# and the Asahi boot packages a 7.x kernel needs.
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

# the small packages kept in this repository (apt policy, first-boot setup, and the
# proxmox-default-kernel meta package: proxmox-ve depends on it, and the official one depends on
# the generic arm64 kernel)
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
for p in "$here"/packages/*/; do
    name=$(sed -n 's/^Package: //p' "$p/DEBIAN/control"); ver=$(sed -n 's/^Version: //p' "$p/DEBIAN/control")
    arch=$(sed -n 's/^Architecture: //p' "$p/DEBIAN/control")
    rm -f "$pool/${name}"_*.deb
    dpkg-deb --root-owner-group -b "$p" "$pool/${name}_${ver}_${arch}.deb" >/dev/null
done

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
