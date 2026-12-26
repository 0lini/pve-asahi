#!/bin/bash
# Build the Proxmox + Asahi kernel packages natively on an arm64 host (an Apple Silicon Mac running
# Linux works well; about 45 minutes on an M2, 40 GB of disk). The Proxmox kernel packaging cannot
# cross-build, so this has to run on arm64.
#
# usage: build.sh <path to proxmox-kernel checkout on the asahi/<series> branch>
set -euo pipefail
src=$(readlink -f "${1:?usage: build.sh <proxmox-kernel checkout>}")
here=$(cd "$(dirname "$0")" && pwd)
[ "$(uname -m)" = aarch64 ] || { echo "run this on an arm64 host" >&2; exit 1; }
command -v podman >/dev/null || { echo "podman is required" >&2; exit 1; }

# host networking: container DNS does not work out of the box on a minimal Debian host
podman build --network host -t pve-asahi-build -f "$here/Containerfile" "$here"
git -C "$src" submodule update --init --recursive
podman run --rm --network host --pids-limit=-1 -v "$src":/src -w /src -e LC_ALL=C.UTF-8 \
    pve-asahi-build make deb
ls -l "$src"/build-output/*.deb
