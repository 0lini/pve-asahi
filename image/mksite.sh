#!/bin/bash
# Lay out the files the installer downloads: install script, installer_data.json and the OS package.
# usage: mksite.sh <build-image.sh output dir> <site dir> <base URL the site dir is served at>
set -euo pipefail
out=${1:?usage: mksite.sh <image out dir> <site dir> <base URL>}; site=${2:?}; url=${3:?}
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$site/os"
pkg=$(sed -n 's/.*"package": "\(.*\)".*/\1/p' "$out/installer_data.json")
# the Asahi installer looks for OS packages below $REPO_BASE/os/
cp -u "$out/$pkg" "$out/$pkg.sha256" "$site/os/"
cp "$out/installer_data.json" "$site/"
sed "s|@BASE_URL@|${url%/}|g" "$here/install.in" > "$site/install"
echo "site ready in $site: curl -sL ${url%/}/install | sh"
