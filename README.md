# pve-asahi

Proxmox VE on Apple Silicon Macs: the Proxmox kernel with the Asahi Linux patches, on Debian 13
"trixie" with the Debian Bananas boot chain (m1n1, U-Boot, GRUB).

**Unofficial.** Not provided, endorsed or supported by Proxmox Server Solutions GmbH or the Asahi
Linux project. Proxmox is a registered trademark of Proxmox Server Solutions GmbH.

## Status

Installed with the published installer and running on one machine: Mac mini M2 (Mac14,3, 8 GB),
Proxmox VE 9.3, kernel `7.3.11-1asahi4-pve`.

| Works, tested | Loads, not exercised | Not tested |
|---|---|---|
| unattended boot, stable uptime | ZFS 2.4.4 module | LXC containers, backups, migration |
| KVM: arm64 Linux guest, UEFI, `-cpu host` | Wi-Fi, Bluetooth | NFS and other network storage |
| NVMe, wired Ethernet bridge, USB-A | GPU and display driver | Windows guests |
| apt pinning against generic kernels | USB-C / Thunderbolt ports | any Mac other than the M2 mini |

Hardware support is whatever Asahi Linux supports for the kernel series: M1 and M2 machines, M3
since late 2026. M4 and M5 do not work.

## Why a separate kernel

The official Proxmox arm64 kernel uses 4K pages and has no Asahi patches; Apple's DART IOMMU needs
16K pages and most platform drivers are not upstream yet. This build is `proxmox-kernel` 7.3 plus:

- the Asahi downstream patches as `debian/patches/asahi/`, one patch per Asahi topic branch
- 16K pages and the Apple platform options, set like the Fedora Asahi Remix 16k kernel
- the Apple SoC watchdog driver built in. The boot loader hands over with the watchdog armed, and
  Proxmox blacklists all watchdog modules, so as a module the machine resets 55 seconds after boot
- the Apple device trees in the kernel package, where `update-m1n1` picks them up
- a fix for the Apple NVMe driver: direct I/O with unaligned buffers, as QEMU 11 issues it, crashed
  the NVMe controller firmware and took the disk offline until reset

m1n1 2.0 or newer is required: with Debian trixie's m1n1 1.4 the USB-C PHY driver fails to probe.
The repository therefore carries m1n1 and asahi-scripts from Debian testing.

## Layout

| Path | Purpose |
|---|---|
| `kernel/` | build container, native build script, scripts to import an Asahi tag and derive the config |
| `repo/mkrepo.sh` | assembles the apt repository from the built packages |
| `install/pve-asahi-setup.sh` | turns Debian trixie on an Apple Silicon Mac into a Proxmox VE host |
| `image/` | installer image builder, macOS bootstrap script, VM test |
| `packages/` | small packages: apt policy, first-boot setup, `proxmox-default-kernel` |

The kernel source is a separate repository,
[0lini/proxmox-kernel-asahi](https://github.com/0lini/proxmox-kernel-asahi): the Proxmox kernel
tree (`git.proxmox.com/git/proxmox-kernel.git`) with the packaging branch `pve-asahi/7.3`.

## Repository

The packages are in a signed, flat apt repository served from the assets of the
[`apt` release](https://github.com/0lini/pve-asahi/releases/tag/apt):

    deb [signed-by=/usr/share/keyrings/pve-asahi-archive-keyring.gpg] https://github.com/0lini/pve-asahi/releases/download/apt ./

Signing key fingerprint: `C49D 4A08 AF95 3794 15BA  80BD 7EB5 DD39 9327 DE05`.

## Building the kernel

On an arm64 Linux host with podman, about 45 minutes and 40 GB on an M2:

    kernel/build.sh /path/to/proxmox-kernel      # checked out on pve-asahi/7.3
    repo/mkrepo.sh /path/to/proxmox-kernel/build-output dist/repo [gpg key id]

## Installing

### With the installer image

`image/build-image.sh` builds an OS package for the Asahi Linux installer: Debian trixie with the
kernel and Proxmox VE preinstalled. `image/mksite.sh` lays out the files to serve over HTTP. From
macOS:

    curl -sL https://github.com/0lini/pve-asahi/releases/latest/download/install | sh

The installer needs a user logged in at the Mac's own screen; over SSH alone it refuses to run.
It ends by shutting the Mac down. Then hold the power button until "Loading startup options"
appears, choose "Proxmox VE" and follow the prompts. A normal, short press instead leads to a
"macOS needs to be reinstalled" screen: shut down and hold the button properly.

On the first boot a dialog on the display asks for host name, address, gateway, DNS server and the
root password, pre-filled from DHCP. For a headless install put the answers in `pve-asahi.conf` on the
EFI partition before the first boot (from macOS it is the volume named `EFI - ...`):

    FQDN=pve.example.org
    ADDRESS=192.0.2.10/24
    GATEWAY=192.0.2.1
    DNS=192.0.2.1
    ROOT_PASSWORD=...          # or ROOT_PASSWORD_HASH=..., and/or SSH_KEY=ssh-ed25519 ...

The file is deleted after use. `image/test-vm.sh` boots the image in a VM on a Proxmox VE arm64
host and checks the unattended first boot; it cannot cover the Apple specific parts.

### On an existing Debian install

Install Debian 13 with the [Debian Bananas](https://wiki.debian.org/Teams/Bananas) installer, boot
it, then as root:

    curl -fsSLO https://github.com/0lini/pve-asahi/releases/download/apt/pve-asahi-archive-keyring.gpg
    curl -fsSLO https://raw.githubusercontent.com/0lini/pve-asahi/main/install/pve-asahi-setup.sh
    bash pve-asahi-setup.sh --repo https://github.com/0lini/pve-asahi/releases/download/apt \
        --keyring pve-asahi-archive-keyring.gpg \
        --fqdn pve.example.org --bridge 192.0.2.10/24 --gateway 192.0.2.1

Reboot, set a root password and open `https://<address>:8006`.

## Updating to a new Proxmox or Asahi release

Inside the build container, in the `proxmox-kernel` checkout:

    git fetch origin && git merge origin/proxmox/7.3      # new Proxmox release, on pve-asahi/7.3
    gbp pq import --force
    git fetch asahi tag asahi-7.3.x-y
    # drop the old asahi commits from the patch queue, then:
    ../pve-asahi/kernel/apply-asahi.sh v7.3.x asahi-7.3.x-y   # stops on conflicts, rerun to resume
    debian/rules updateconfig
    gbp pq export && git add debian && git commit -s
    dch -v 7.3.x-1asahi1 ... && debian/rules debian/control && git commit -s debian/changelog debian/control

`kernel/gen-asahi-opts.py` regenerates the Apple section of `debian/rules.d/config-arm64.opts` from
a Fedora Asahi Remix kernel config (`/lib/modules/<version>/config` in the `kernel-16k-core` RPM).

## Known issues

- A USB keyboard on the USB-A ports does not work in U-Boot or GRUB, so another kernel cannot be
  picked from the boot menu with it. Try a new kernel once with `grub-reboot` before making it the
  default. If a kernel does not boot, hold the power button, start macOS and restore
  `m1n1/boot.bin.old` on the EFI partition, or reinstall.
- The default kernel console on Apple Silicon is the debug serial port, not the display. Kernel
  messages still reach the display, but anything written to `/dev/console` does not.
- `proxmox-boot-tool` and ZFS on root are not supported; boot is m1n1, U-Boot, GRUB on ext4.
- Kernel log noise: missing optional `tigon/tg357766.bin` (Ethernet works), no firmware for the
  video decoder, Bluetooth codec warnings.
- Kernel updates are not automatic. They need a merge and rebuild for every Proxmox or Asahi release.

## Licence

The scripts here are MIT licensed. The kernel is GPL-2.0; the complete corresponding source of the
distributed packages is in [0lini/proxmox-kernel-asahi](https://github.com/0lini/proxmox-kernel-asahi),
at the commit recorded in each package under
`/usr/share/doc/proxmox-kernel-*/SOURCE`.
