#!/bin/bash
# Boot a freshly built installer image in a VM on a Proxmox VE arm64 host and check that the
# unattended first boot produces a working Proxmox VE system. This tests the image, the first-boot
# setup and the generic parts of the kernel; it cannot test anything Apple specific (m1n1, device
# trees, platform drivers).
#
# The VM gets an address in a private test subnet that is added to vmbr0 only for the test.
#
# usage: test-vm.sh <build-image.sh output dir> [vmid]
set -euo pipefail
OUT=$(readlink -f "${1:?usage: test-vm.sh <image out dir> [vmid]}"); VMID=${2:-9900}
NET=10.99.99; HOSTIP=$NET.1; VMIP=$NET.2
T=$(mktemp -d -p /var/tmp); KEEP=${KEEP:-0}
ssh_vm() { ssh -i "$T/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@$VMIP "$@"; }
cleanup() {
    set +e
    if [ "$KEEP" = 0 ]; then
        qm stop $VMID >/dev/null 2>&1; qm destroy $VMID --purge >/dev/null 2>&1
    else
        echo "keeping VM $VMID; key in $T"
    fi
    ip addr del $HOSTIP/24 dev vmbr0 2>/dev/null
    [ "$KEEP" = 0 ] && rm -rf "$T"
}
trap cleanup EXIT
qm status $VMID >/dev/null 2>&1 && { echo "VM $VMID already exists" >&2; exit 1; }

ssh-keygen -q -t ed25519 -N '' -f "$T/key"
# EFI system partition as the installer would create it, plus the first-boot answer file
volid=$(sed -n 's/.*"volume_id": "0x\(.*\)".*/\1/p' "$OUT/installer_data.json")
truncate -s 200M "$T/esp.img"; mkfs.vfat -F 32 -i "$volid" "$T/esp.img" >/dev/null
cat > "$T/pve-asahi.conf" <<EOF
# test answers
FQDN=pvetest.example.org
ADDRESS=$VMIP/24
GATEWAY=$HOSTIP
DNS=$HOSTIP
SSH_KEY=$(cat "$T/key.pub")
EOF
mcopy -s -i "$T/esp.img" "$OUT/work/esp/EFI" "$OUT/work/esp/m1n1" ::/
mcopy -i "$T/esp.img" "$T/pve-asahi.conf" ::/pve-asahi.conf

# one GPT disk with an EFI and a root partition, as on the Mac after the Asahi installer ran; the
# root partition is larger than the image, like with the installer's "expand"
rootsz=$(stat -c %s "$OUT/work/root.img")
truncate -s $(( 1048576 + 209715200 + rootsz + 6 * 1073741824 + 1048576 )) "$T/disk.img"
printf 'label: gpt\nstart=2048, size=409600, type=U\nstart=411648, type=L\n' | sfdisk -q "$T/disk.img"
dd if="$T/esp.img" of="$T/disk.img" bs=1M seek=1 conv=notrunc status=none
dd if="$OUT/work/root.img" of="$T/disk.img" bs=1M seek=201 conv=notrunc,sparse status=none

qm create $VMID --name pve-asahi-image-test --memory 3072 --cores 4 --cpu host --bios ovmf \
    --efidisk0 local:1,efitype=4m,format=qcow2 --scsihw virtio-scsi-pci \
    --scsi0 "local:0,import-from=$T/disk.img,format=qcow2" \
    --net0 virtio,bridge=vmbr0 --serial0 socket --boot order=scsi0 --ostype l26 >/dev/null
rm -f "$T/disk.img" "$T/esp.img"
ip addr add $HOSTIP/24 dev vmbr0
qm start $VMID

echo "waiting for the first boot to finish..."
ok=0
for _ in $(seq 1 60); do
    if ssh_vm true 2>/dev/null; then ok=1; break; fi
    sleep 5
done
[ $ok = 1 ] || { echo "FAIL: VM did not come up on $VMIP"; KEEP=1; exit 1; }

fail=0
check() { # check <description> <command...>
    local d=$1; shift
    if out=$(ssh_vm "$@" 2>&1); then echo "ok   $d${out:+: $out}"; else echo "FAIL $d: $out"; fail=1; fi
}
# on its first start pveproxy runs pveupdate before it reports ready
ssh_vm 'timeout 300 systemctl is-system-running --wait' >/dev/null 2>&1 || true
check "kernel"                 'uname -r'
check "16K pages"              '[ "$(getconf PAGESIZE)" = 16384 ] && echo 16384'
check "first boot finished"    '[ ! -e /var/lib/pve-asahi/firstboot-pending ] && systemctl is-active pve-asahi-firstboot.service'
check "answer file removed"    '[ ! -e /boot/efi/pve-asahi.conf ]'
check "host name"              '[ "$(hostname -f)" = pvetest.example.org ] && hostname -f'
check "root fs grown"          'df -BG --output=size / | tail -1 | tr -d " "'
check "ssh host keys"          'ls /etc/ssh/ssh_host_ed25519_key.pub'
check "machine-id"             '[ -s /etc/machine-id ] && echo set'
check "bridge"                 "ip -br a show vmbr0 | grep -o '$VMIP/24'"
check "no failed units"        '[ -z "$(systemctl --failed --no-legend)" ] || { systemctl --failed --no-legend; false; }'
check "pve services"           'for s in pve-cluster pvedaemon pveproxy pvestatd; do systemctl is-active -q $s || { echo $s; exit 1; }; done; pveversion'
check "web interface"          'curl -sk -o /dev/null -w "%{http_code}" https://127.0.0.1:8006/ | grep 200'
check "boot loader"            '[ "$(ls /boot/efi/EFI/BOOT/)" = BOOTAA64.EFI ] && grep -c "menuentry .*Linux" /boot/grub/grub.cfg'
check "node name"              'ls /etc/pve/nodes/'
check "storage"                'pvesm status | grep -c active'
check "zfs module"             'modprobe zfs && cat /sys/module/zfs/version'
check "watchdog built in"      'grep -c "^CONFIG_APPLE_WATCHDOG=y" /boot/config-$(uname -r)'
check "apt policy installed"   'grep -c "Pin-Priority: -1" /etc/apt/preferences.d/pve-asahi.pref'
check "root password locked"   'passwd -S root | cut -d" " -f2'
check "no build host traces"   '! grep -rqs "192.0.2.1\|pve.invalid" /etc/hosts /etc/postfix/main.cf /etc/mailname && echo clean'
[ $fail = 0 ] && echo "ALL CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
