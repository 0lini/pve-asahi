#!/bin/bash
# Development bootstrap, not an installer. Runs inside an arm64 debian:trixie container, with
# /in/authorized_keys (root SSH keys) and ROOT_UUID provided. Builds a bootable Debian trixie
# root filesystem image for Apple Silicon (Bananas kernel as bootstrap kernel) in /out:
#   root.img   ext4, written raw to the Linux root partition, grown later with resize2fs
#   esp/       files to copy onto the existing EFI system partition
set -euxo pipefail
ROOT_UUID=${ROOT_UUID:?}; HOSTNAME_=${HOSTNAME_:-macmini}
R=/work/rootfs; rm -rf $R /out/esp; mkdir -p $R /out/esp/EFI/BOOT /out/esp/m1n1
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get install -y -qq --no-install-recommends debootstrap ca-certificates curl e2fsprogs >/dev/null

debootstrap --variant=minbase --include=ca-certificates,systemd-sysv,udev,apt-utils trixie $R http://deb.debian.org/debian >/dev/null

mkdir -p $R/etc/apt/keyrings
curl -fsSL https://bananas-archive.debian.net/bananas-archive/bananas-archive-keyring.gpg -o $R/etc/apt/keyrings/bananas-archive-keyring.gpg
curl -fsSL https://bananas-archive.debian.net/bananas-archive/bananas-trixie.sources -o $R/etc/apt/sources.list.d/bananas.sources
curl -fsSL https://bananas-archive.debian.net/bananas-archive/bananas-trixie.pref -o $R/etc/apt/preferences.d/bananas.pref
cat > $R/etc/apt/sources.list <<S
deb http://deb.debian.org/debian trixie main contrib non-free-firmware
deb http://deb.debian.org/debian trixie-updates main contrib non-free-firmware
deb http://security.debian.org/debian-security trixie-security main contrib non-free-firmware
S
echo "$HOSTNAME_" > $R/etc/hostname
printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$HOSTNAME_" > $R/etc/hosts
echo "UUID=$ROOT_UUID / ext4 errors=remount-ro 0 1" > $R/etc/fstab
printf '#!/bin/sh\nexit 101\n' > $R/usr/sbin/policy-rc.d; chmod +x $R/usr/sbin/policy-rc.d

mount -t proc proc $R/proc; mount --rbind /sys $R/sys; mount --rbind /dev $R/dev
trap 'umount -R $R/proc $R/sys $R/dev 2>/dev/null || true' EXIT
chroot $R apt-get update -qq
chroot $R apt-get install -y -qq --no-install-recommends \
    linux-image-asahi m1n1 u-boot-asahi asahi-scripts asahi-fwextract initramfs-tools zstd \
    grub-efi-arm64 grub-efi-arm64-bin openssh-server systemd-resolved systemd-timesyncd \
    iproute2 iputils-ping netbase ifupdown2 locales sudo less vim-tiny curl wget gnupg \
    e2fsprogs dosfstools parted kmod dbus pciutils usbutils ethtool man-db bash-completion rsync git \
    > /out/apt-install.log 2>&1 || { tail -40 /out/apt-install.log; exit 1; }

# network: DHCP on the first wired interface for the first boot (replaced by a bridge for Proxmox later)
cat > $R/etc/network/interfaces <<S
auto lo
iface lo inet loopback

allow-hotplug end0 eth0 enp1s0 enP3p1s0 enP4p1s0
source /etc/network/interfaces.d/*
S
mkdir -p $R/etc/systemd/network
printf '[Match]\nType=ether\n\n[Network]\nDHCP=yes\n' > $R/etc/systemd/network/20-wired.network
chroot $R systemctl enable systemd-networkd systemd-resolved ssh >/dev/null 2>&1
chroot $R systemctl disable networking >/dev/null 2>&1 || true

install -d -m 700 $R/root/.ssh; install -m 600 /in/authorized_keys $R/root/.ssh/authorized_keys
sed -i 's/^# *en_US.UTF-8/en_US.UTF-8/' $R/etc/locale.gen; chroot $R locale-gen >/dev/null; echo 'LANG=en_US.UTF-8' > $R/etc/default/locale

# initramfs + boot files
KVER=$(ls $R/lib/modules | sort -V | tail -1)
echo "RESUME=none" > $R/etc/initramfs-tools/conf.d/resume
chroot $R update-initramfs -c -k "$KVER" 2>&1 | tail -3 || chroot $R update-initramfs -u -k "$KVER"
ls -la $R/boot

# first-boot grub.cfg, replaced by update-grub on the running system
mkdir -p $R/boot/grub
cat > $R/boot/grub/grub.cfg <<S
set timeout=5
set default=0
insmod part_gpt
insmod ext2
insmod gzio
menuentry "Debian trixie (Asahi bootstrap kernel $KVER)" {
    search --no-floppy --fs-uuid --set=root $ROOT_UUID
    linux /boot/vmlinuz-$KVER root=UUID=$ROOT_UUID rw net.ifnames=0
    initrd /boot/initrd.img-$KVER
}
S
cat > /work/embed.cfg <<S
search --no-floppy --fs-uuid --set=root $ROOT_UUID
set prefix=(\$root)/boot/grub
configfile \$prefix/grub.cfg
S
chroot $R grub-mkimage -O arm64-efi -o /tmp/BOOTAA64.EFI -p /boot/grub -c /dev/stdin \
    part_gpt part_msdos ext2 fat normal configfile search search_fs_uuid search_label linux gzio echo ls cat test \
    all_video gfxterm efi_gop reboot halt minicmd loadenv < /work/embed.cfg
mv $R/tmp/BOOTAA64.EFI /out/esp/EFI/BOOT/BOOTAA64.EFI

# m1n1 stage 2 (m1n1 + device trees of the installed kernel + U-Boot)
chroot $R env TARGET=/tmp/boot.bin update-m1n1 /tmp/boot.bin
mv $R/tmp/boot.bin /out/esp/m1n1/boot.bin

rm -f $R/usr/sbin/policy-rc.d; chroot $R apt-get clean
umount -R $R/proc $R/sys $R/dev; trap - EXIT
rm -rf $R/var/lib/apt/lists/* $R/tmp/*
du -sh $R
rm -f /out/root.img
mke2fs -q -t ext4 -L pve-root -U "$ROOT_UUID" -d $R /out/root.img 5G
ls -la /out /out/esp/*
echo "KVER=$KVER" > /out/info; echo BUILD_OK
