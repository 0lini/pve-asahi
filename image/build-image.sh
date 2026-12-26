#!/bin/bash
# Build the Asahi installer package for Proxmox VE on Apple Silicon: a Debian trixie root file
# system with the Proxmox + Asahi kernel and Proxmox VE installed, plus the EFI partition contents.
#
# Runs as root on an arm64 host, or in a privileged arm64 debian:trixie container with /dev
# available (loop devices are needed):
#
#   podman run --rm --privileged --network host -v /dev:/dev -v $PWD:/src:ro \
#       -v /path/to/repo:/repo:ro -v /path/to/out:/out debian:trixie /src/image/build-image.sh
#
# Environment:
#   REPO      directory with the pve-asahi apt repository (default /repo)
#   OUT       output directory (default /out)
#   REPO_URL  URL of the published repository, written to the image's apt sources. Without it the
#             packages are copied into the image as a local repository (development builds).
#   KEYRING   keyring file the published repository is signed with (required with REPO_URL)
set -euo pipefail
REPO=${REPO:-/repo}; OUT=${OUT:-/out}; REPO_URL=${REPO_URL:-}; KEYRING=${KEYRING:-}
ROOT_UUID=${ROOT_UUID:-b2f6e0a1-5c1d-4e52-9d3a-70766561736b}
ESP_VOLID=7e5a51a1                       # FAT volume id the installer formats the ESP with
ESP_UUID=7E5A-51A1
IMG_SIZE=8G                              # working size, shrunk to fit at the end
PVE_KEY_SHA256=136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45
PVE_KEY_URL=https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg
export DEBIAN_FRONTEND=noninteractive LC_ALL=C

[ "$(dpkg --print-architecture)" = arm64 ] || { echo "arm64 only" >&2; exit 1; }
[ -f "$REPO/Release" ] || { echo "no apt repository in $REPO" >&2; exit 1; }
[ -z "$REPO_URL" ] || [ -n "$KEYRING" ] || { echo "REPO_URL needs KEYRING" >&2; exit 1; }

apt-get update -qq
apt-get install -y -qq --no-install-recommends debootstrap ca-certificates curl e2fsprogs zip \
    dosfstools util-linux >/dev/null

R=/mnt/pve-asahi-root; WORK=$OUT/work; IMG=$WORK/root.img; ESP=$WORK/esp
rm -rf "$WORK"; mkdir -p "$R" "$ESP/EFI/BOOT" "$ESP/m1n1"

cleanup() {
    set +e
    for m in dev/pts dev sys proc repo; do mountpoint -q "$R/$m" && umount -l "$R/$m"; done
    mountpoint -q "$R" && umount "$R"
    [ -n "${LOOP:-}" ] && losetup -d "$LOOP" 2>/dev/null
}
trap cleanup EXIT

truncate -s $IMG_SIZE "$IMG"
mkfs.ext4 -q -L pve-root -U "$ROOT_UUID" "$IMG"
LOOP=$(losetup --find --show "$IMG")
mount "$LOOP" "$R"

echo "==> debootstrap"
debootstrap --variant=minbase --include=ca-certificates,systemd-sysv,udev,apt-utils,gnupg \
    trixie "$R" http://deb.debian.org/debian >/dev/null

mount -t proc proc "$R/proc"; mount -t sysfs sys "$R/sys"
mount --bind /dev "$R/dev"; mount --bind /dev/pts "$R/dev/pts"
mkdir -p "$R/repo"; mount --bind "$REPO" "$R/repo"
printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"; chmod +x "$R/usr/sbin/policy-rc.d"
in_root() { chroot "$R" "$@"; }

cat > "$R/etc/apt/sources.list" <<EOF
deb http://deb.debian.org/debian trixie main contrib non-free-firmware
deb http://deb.debian.org/debian trixie-updates main contrib non-free-firmware
deb http://security.debian.org/debian-security trixie-security main contrib non-free-firmware
EOF
printf 'Types: deb\nURIs: file:/repo\nSuites: ./\nTrusted: yes\n' \
    > "$R/etc/apt/sources.list.d/pve-asahi.sources"
# Proxmox VE needs the host name to resolve to a non-loopback address; the real values are set on
# first boot. The build host's name must not leak into the image.
echo pve > "$R/etc/hostname"
printf '127.0.0.1 localhost\n192.0.2.1 pve.invalid pve %s\n' "$(hostname)" > "$R/etc/hosts"
cat > "$R/etc/fstab" <<EOF
UUID=$ROOT_UUID / ext4 errors=remount-ro 0 1
UUID=$ESP_UUID /boot/efi vfat umask=0077,nofail 0 1
EOF
mkdir -p "$R/boot/efi"

echo "==> apt policy and Proxmox repository"
in_root apt-get update -qq
in_root apt-get install -y -qq pve-asahi-config >/dev/null
curl -fsSL -o "$R/usr/share/keyrings/proxmox-archive-keyring.gpg" "$PVE_KEY_URL"
echo "$PVE_KEY_SHA256  $R/usr/share/keyrings/proxmox-archive-keyring.gpg" | sha256sum -c --quiet
cat > "$R/etc/apt/sources.list.d/proxmox.sources" <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
in_root apt-get update -qq
cand=$(in_root apt-cache policy proxmox-default-kernel | sed -n 's/ *Candidate: //p')
case $cand in *asahi*) ;; *) echo "apt would pick proxmox-default-kernel '$cand', not the pve-asahi build" >&2; exit 1 ;; esac

echo "==> kernel and boot packages"
cat > "$R/tmp/debconf" <<EOF
grub-efi-arm64 grub2/force_efi_extra_removable boolean false
grub-efi-arm64 grub2/update_nvram boolean false
postfix postfix/main_mailer_type select Local only
postfix postfix/mailname string pve.invalid
EOF
in_root debconf-set-selections /tmp/debconf
echo "RESUME=none" > "$R/etc/initramfs-tools-resume.tmp"
in_root apt-get install -y -qq --no-install-recommends initramfs-tools zstd busybox e2fsprogs >/dev/null
mkdir -p "$R/etc/initramfs-tools/conf.d"; mv "$R/etc/initramfs-tools-resume.tmp" "$R/etc/initramfs-tools/conf.d/resume"
in_root apt-get install -y -qq -o Dpkg::Options::=--force-confold \
    proxmox-default-kernel m1n1 asahi-scripts asahi-fwextract u-boot-asahi \
    grub-efi-arm64 grub-efi-arm64-bin > "$OUT/apt-kernel.log" 2>&1 || { tail -30 "$OUT/apt-kernel.log"; exit 1; }
KVER=$(ls "$R/usr/lib/modules" | sort -V | tail -1)
grep -q '^CONFIG_APPLE_WATCHDOG=y' "$R/boot/config-$KVER"
grep -q '^CONFIG_ARM64_16K_PAGES=y' "$R/boot/config-$KVER"
[ -s "$R/boot/initrd.img-$KVER" ] || in_root update-initramfs -c -k "$KVER"

echo "==> Proxmox VE"
in_root apt-get install -y -qq -o Dpkg::Options::=--force-confold \
    proxmox-ve postfix open-iscsi chrony pve-asahi-firstboot \
    openssh-server locales sudo less vim-tiny curl wget rsync parted dosfstools pciutils usbutils \
    ethtool man-db bash-completion asahi-bless > "$OUT/apt-pve.log" 2>&1 || { tail -40 "$OUT/apt-pve.log"; exit 1; }
f="$R/etc/apt/sources.list.d/pve-enterprise.sources"
if [ -f "$f" ] && ! grep -q '^Enabled:' "$f"; then echo "Enabled: false" >> "$f"; fi

echo "==> system configuration"
sed -i 's/^# *en_US.UTF-8/en_US.UTF-8/' "$R/etc/locale.gen"; in_root locale-gen >/dev/null
echo 'LANG=en_US.UTF-8' > "$R/etc/default/locale"
# like the official Proxmox VE installer: root logs in with the password set on first boot
printf 'PermitRootLogin yes\n' > "$R/etc/ssh/sshd_config.d/pve-asahi.conf"
in_root passwd -l root >/dev/null
printf 'auto lo\niface lo inet loopback\n\nsource /etc/network/interfaces.d/*\n' > "$R/etc/network/interfaces"
in_root systemctl disable systemd-networkd systemd-networkd.socket systemd-networkd-wait-online >/dev/null 2>&1 || true
# arm the first-boot setup. The marker is not part of the package, an update must not re-arm it.
mkdir -p "$R/var/lib/pve-asahi"; : > "$R/var/lib/pve-asahi/firstboot-pending"
[ -e "$R/usr/lib/systemd/system/pve-asahi-firstboot.service" ]
in_root systemctl is-enabled pve-asahi-firstboot.service >/dev/null

echo "==> boot loader"
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="quiet"/' "$R/etc/default/grub"
# grub-mkconfig skips kernels when the root file system is a loop-mounted file, so the image gets
# a minimal grub.cfg; the first boot replaces it with a generated one.
mkdir -p "$R/boot/grub"
cat > "$R/boot/grub/grub.cfg" <<EOF
set timeout=5
set default=0
insmod part_gpt
insmod ext2
insmod gzio
menuentry "Proxmox VE (first boot, Linux $KVER)" {
	search --no-floppy --fs-uuid --set=root $ROOT_UUID
	linux /boot/vmlinuz-$KVER root=UUID=$ROOT_UUID ro quiet
	initrd /boot/initrd.img-$KVER
}
EOF
# First-stage GRUB for the removable media path; replaced by grub-install on first boot.
cat > "$R/tmp/embed.cfg" <<EOF
search --no-floppy --fs-uuid --set=root $ROOT_UUID
set prefix=(\$root)/boot/grub
configfile \$prefix/grub.cfg
EOF
in_root grub-mkimage -O arm64-efi -o /tmp/BOOTAA64.EFI -p /boot/grub -c /tmp/embed.cfg \
    part_gpt part_msdos ext2 fat normal configfile search search_fs_uuid search_label linux gzio \
    echo ls cat test all_video gfxterm efi_gop reboot halt minicmd loadenv
mv "$R/tmp/BOOTAA64.EFI" "$ESP/EFI/BOOT/BOOTAA64.EFI"
# m1n1 stage 2: m1n1 + the device trees of the installed kernel + U-Boot
in_root env TARGET=/tmp/boot.bin update-m1n1 /tmp/boot.bin >/dev/null
mv "$R/tmp/boot.bin" "$ESP/m1n1/boot.bin"

echo "==> apt sources of the installed system"
if [ -n "$REPO_URL" ]; then
    install -m 644 "$KEYRING" "$R/usr/share/keyrings/pve-asahi-archive-keyring.gpg"
    cat > "$R/etc/apt/sources.list.d/pve-asahi.sources" <<EOF
Types: deb
URIs: $REPO_URL
Suites: ./
Signed-By: /usr/share/keyrings/pve-asahi-archive-keyring.gpg
EOF
else
    echo "    no REPO_URL: copying the packages into the image as a local repository"
    mkdir -p "$R/var/lib/pve-asahi/repo"; cp -a "$REPO/." "$R/var/lib/pve-asahi/repo/"
    sed -i 's|^URIs: .*|URIs: file:/var/lib/pve-asahi/repo|' "$R/etc/apt/sources.list.d/pve-asahi.sources"
fi

echo "==> cleaning up"
in_root apt-get clean
rm -f "$R/usr/sbin/policy-rc.d" "$R"/etc/ssh/ssh_host_*key* "$R/tmp/"* "$R/var/lib/dbus/machine-id"
: > "$R/etc/machine-id"
printf '127.0.0.1 localhost\n' > "$R/etc/hosts"
rm -rf "$R"/var/lib/apt/lists/* "$R"/var/log/*.log "$R"/var/log/apt/* "$R"/var/cache/debconf/*-old
in_root dpkg-query -W -f '${Package} ${Version}\n' > "$OUT/packages.txt"
(du -shx "$R" 2>/dev/null || true) | sed 's/^/    installed size: /'
cleanup; trap - EXIT; rmdir "$R/repo" 2>/dev/null || true

echo "==> shrinking and packing"
# discard free blocks, so that deleted data does not end up in the package
e2fsck -fy -E discard "$IMG" >/dev/null || [ $? -le 1 ]
resize2fs -M "$IMG" >/dev/null 2>&1
blocks=$(dumpe2fs -h "$IMG" 2>/dev/null | sed -n 's/^Block count: *//p')
bsize=$(dumpe2fs -h "$IMG" 2>/dev/null | sed -n 's/^Block size: *//p')
# leave some room so that the first boot can run before the file system is grown; MiB aligned
size=$(( (blocks * bsize / 1048576 + 512) * 1048576 ))
truncate -s $size "$IMG"; resize2fs "$IMG" >/dev/null 2>&1
e2fsck -fy -E discard "$IMG" >/dev/null || [ $? -le 1 ]

VERSION=${VERSION:-$(date -u +%Y%m%d)}-${KVER%-pve}
PKG=pve-asahi-$VERSION.zip
rm -f "$OUT/$PKG"; (cd "$WORK" && zip -q -r -1 "$OUT/$PKG" esp root.img)
cat > "$OUT/installer_data.json" <<EOF
{
    "os_list": [
        {
            "name": "Proxmox VE on Apple Silicon (unofficial), kernel $KVER",
            "default_os_name": "Proxmox VE",
            "boot_object": "m1n1.bin",
            "next_object": "m1n1/boot.bin",
            "package": "$PKG",
            "supported_fw": ["12.3", "12.3.1", "13.5"],
            "partitions": [
                {
                    "name": "EFI",
                    "type": "EFI",
                    "size": "524288000B",
                    "format": "fat",
                    "volume_id": "0x$ESP_VOLID",
                    "copy_firmware": true,
                    "copy_installer_data": true,
                    "source": "esp"
                },
                {
                    "name": "Root",
                    "type": "Linux",
                    "size": "${size}B",
                    "expand": true,
                    "image": "root.img"
                }
            ]
        }
    ]
}
EOF
sha256sum "$OUT/$PKG" | sed "s|$OUT/||" > "$OUT/$PKG.sha256"
ls -l "$OUT/$PKG" "$WORK/root.img" "$ESP/m1n1/boot.bin" "$ESP/EFI/BOOT/BOOTAA64.EFI"
echo "KVER=$KVER PKG=$PKG ROOT_UUID=$ROOT_UUID SIZE=$size" > "$OUT/info"
echo BUILD_OK
