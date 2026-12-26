#!/bin/bash
# Turn a Debian 13 "trixie" installation on an Apple Silicon Mac (Asahi / Debian Bananas) into a
# Proxmox VE host running the Proxmox kernel with the Asahi Linux patches.
#
# Unofficial. Not provided, endorsed or supported by Proxmox Server Solutions GmbH.
#
# usage: pve-asahi-setup.sh --repo <URL or directory> [options]
#   --repo <URL|dir>     pve-asahi apt repository (built with repo/mkrepo.sh)
#   --keyring <file>     keyring the repository is signed with; without it the repo is trusted blindly
#   --bridge <CIDR>      create bridge vmbr0 on the wired interface with this static address
#   --gateway <IP>       default gateway for --bridge
#   --dns <IP>           name server written to /etc/resolv.conf with --bridge (default: the gateway)
#   --fqdn <name>        host name, e.g. pve.example.org (default: keep the current one)
#   --yes                do not ask before changing the system
set -euo pipefail

REPO= KEYRING= BRIDGE= GATEWAY= DNS= FQDN= YES=0
# sha256 of https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg
PVE_KEY_SHA256=136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45
PVE_KEY_URL=https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg

while [ $# -gt 0 ]; do
    case $1 in
        --repo) REPO=$2; shift 2 ;;
        --keyring) KEYRING=$2; shift 2 ;;
        --bridge) BRIDGE=$2; shift 2 ;;
        --gateway) GATEWAY=$2; shift 2 ;;
        --dns) DNS=$2; shift 2 ;;
        --fqdn) FQDN=$2; shift 2 ;;
        --yes) YES=1; shift ;;
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# ---- checks ------------------------------------------------------------------------------------
[ "$(id -u)" = 0 ] || die "run as root"
[ -n "$REPO" ] || die "--repo is required"
[ "$(dpkg --print-architecture)" = arm64 ] || die "this is for arm64 only"
. /etc/os-release
[ "${VERSION_CODENAME:-}" = trixie ] || die "Debian 13 (trixie) is required, found ${PRETTY_NAME:-unknown}"
tr '\0' '\n' < /proc/device-tree/compatible 2>/dev/null | grep -q '^apple,' \
    || die "this does not look like an Apple Silicon Mac"
[ "$(getconf PAGESIZE)" = 16384 ] || die "the running kernel does not use 16K pages; boot an Asahi kernel first"
[ -d /boot/efi/m1n1 ] || mountpoint -q /boot/efi || die "/boot/efi (the EFI system partition with m1n1/) is not mounted"
if [ -n "$BRIDGE" ]; then
    [ -n "$GATEWAY" ] || die "--bridge needs --gateway"
    NIC=$(for n in /sys/class/net/*; do [ -e "$n/device" ] && [ ! -d "$n/wireless" ] && basename "$n"; done | head -1)
    [ -n "$NIC" ] || die "no wired network interface found"
    DNS=${DNS:-$GATEWAY}
fi
[ -z "$FQDN" ] || case $FQDN in *.*) ;; *) die "--fqdn needs a fully qualified name like pve.example.org" ;; esac

HOST_SHORT=$(hostname -s); [ -z "$FQDN" ] || HOST_SHORT=${FQDN%%.*}
ADDR=${BRIDGE%/*}
if [ -z "$ADDR" ]; then
    ADDR=$(ip -4 -o route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    [ -n "$ADDR" ] || die "cannot determine this host's IP address; use --bridge"
fi

cat <<EOF
This will
  - add the pve-asahi repository ($REPO) and the Proxmox VE no-subscription repository
  - block the generic Proxmox arm64 kernels, which do not boot on Apple Silicon
  - install the Proxmox + Asahi kernel, m1n1 >= 2.0 and regenerate the m1n1 boot file
  - install Proxmox VE and map $HOST_SHORT${FQDN:+ ($FQDN)} to $ADDR in /etc/hosts
EOF
[ -z "$BRIDGE" ] || echo "  - replace the network configuration: vmbr0 on $NIC with $BRIDGE, gateway $GATEWAY, DNS $DNS"
if [ $YES = 0 ]; then
    read -r -p "Continue? [y/N] " a; [ "$a" = y ] || [ "$a" = Y ] || exit 1
fi
export DEBIAN_FRONTEND=noninteractive

# ---- repositories ------------------------------------------------------------------------------
step "Configuring apt repositories"
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg >/dev/null
case $REPO in
    http://*|https://*) URI=$REPO ;;
    *) URI="file:$(readlink -f "$REPO")" ;;
esac
if [ -n "$KEYRING" ]; then
    install -m 644 "$KEYRING" /usr/share/keyrings/pve-asahi-archive-keyring.gpg
    SIGNED="Signed-By: /usr/share/keyrings/pve-asahi-archive-keyring.gpg"
else
    echo "WARNING: no --keyring given, trusting $REPO without signature check" >&2
    SIGNED="Trusted: yes"
fi
cat > /etc/apt/sources.list.d/pve-asahi.sources <<EOF
Types: deb
URIs: $URI
Suites: trixie
Components: main
$SIGNED
EOF
curl -fsSL -o /usr/share/keyrings/proxmox-archive-keyring.gpg.new "$PVE_KEY_URL"
echo "$PVE_KEY_SHA256  /usr/share/keyrings/proxmox-archive-keyring.gpg.new" | sha256sum -c --quiet \
    || die "the Proxmox archive keyring does not match the expected checksum"
mv /usr/share/keyrings/proxmox-archive-keyring.gpg.new /usr/share/keyrings/proxmox-archive-keyring.gpg
cat > /etc/apt/sources.list.d/proxmox.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
cat > /etc/apt/preferences.d/pve-asahi.pref <<'EOF'
# The generic Proxmox arm64 kernels (4K pages, no Asahi patches) do not boot on Apple Silicon.
# Never take kernel packages from the Proxmox repository, only the pve-asahi builds.
Package: /^proxmox-kernel-[0-9]/ /^proxmox-headers-[0-9]/ /^pve-kernel-[0-9]/ /^linux-tools-[0-9]/ proxmox-default-kernel proxmox-default-headers
Pin: origin download.proxmox.com
Pin-Priority: -1

# m1n1 and asahi-scripts newer than Debian trixie's, needed by 7.x kernels
Package: *
Pin: release o=pve-asahi
Pin-Priority: 1001
EOF
apt-get update -qq
cand=$(apt-cache policy proxmox-default-kernel | sed -n 's/ *Candidate: //p')
case $cand in *asahi*) ;; *) die "proxmox-default-kernel candidate is '$cand', expected the pve-asahi build" ;; esac

# ---- host name ---------------------------------------------------------------------------------
step "Setting up host name resolution"
[ -z "$FQDN" ] || hostnamectl set-hostname "$HOST_SHORT"
sed -i -E "/[[:space:]]$HOST_SHORT([[:space:]]|\$)/d" /etc/hosts
echo "$ADDR ${FQDN:+$FQDN }$HOST_SHORT" >> /etc/hosts
[ "$(hostname --ip-address 2>/dev/null | awk '{print $1}')" = "$ADDR" ] || die "host name does not resolve to $ADDR"

# ---- kernel and boot files ---------------------------------------------------------------------
step "Installing the Proxmox + Asahi kernel and boot packages"
apt-get install -y -o Dpkg::Options::=--force-confold proxmox-default-kernel m1n1 asahi-scripts u-boot-asahi
dpkg --compare-versions "$(dpkg-query -W -f '${Version}' m1n1)" ge 2.0 || die "m1n1 >= 2.0 is required"
KVER=$(dpkg-query -W -f '${Depends}' proxmox-kernel-7.3 | grep -o 'proxmox-kernel-[0-9][^ ,]*-pve' | head -1 | sed 's/^proxmox-kernel-//')
[ -f "/boot/vmlinuz-$KVER" ] || die "kernel $KVER did not install"
grep -q '^CONFIG_APPLE_WATCHDOG=y' "/boot/config-$KVER" || die "kernel $KVER lacks the built-in Apple watchdog driver and would reset after boot"
ls "/usr/lib/linux-image-$KVER/apple/"*.dtb >/dev/null || die "kernel $KVER ships no Apple device trees"
update-m1n1
update-grub

# ---- Proxmox VE --------------------------------------------------------------------------------
step "Installing Proxmox VE"
echo "postfix postfix/main_mailer_type select Local only" | debconf-set-selections
echo "postfix postfix/mailname string ${FQDN:-$HOST_SHORT}" | debconf-set-selections
apt-get install -y -o Dpkg::Options::=--force-confold proxmox-ve postfix open-iscsi chrony
f=/etc/apt/sources.list.d/pve-enterprise.sources
if [ -f $f ] && ! grep -q '^Enabled:' $f; then echo "Enabled: false" >> $f; fi

# ---- network -----------------------------------------------------------------------------------
if [ -n "$BRIDGE" ]; then
    step "Writing the bridge configuration (active after the reboot)"
    cat > /etc/network/interfaces <<EOF
auto lo
iface lo inet loopback

iface $NIC inet manual

auto vmbr0
iface vmbr0 inet static
	address $BRIDGE
	gateway $GATEWAY
	bridge-ports $NIC
	bridge-stp off
	bridge-fd 0

source /etc/network/interfaces.d/*
EOF
    systemctl disable -q systemd-networkd systemd-networkd.socket systemd-networkd-wait-online 2>/dev/null || true
    if dpkg-query -W systemd-resolved >/dev/null 2>&1; then apt-get purge -y -qq systemd-resolved >/dev/null; fi
    rm -f /etc/resolv.conf
    { case ${FQDN:-} in *.*) echo "search ${FQDN#*.}" ;; esac; echo "nameserver $DNS"; } > /etc/resolv.conf
    systemctl enable -q networking
fi

sync
cat <<EOF

Done. Reboot to start kernel $KVER, then open https://$ADDR:8006 and log in as root.
If root has no password yet, set one with 'passwd' first.
The previous kernel stays installed and can be chosen in the GRUB menu.
EOF
