#!/bin/bash
# Collect the files of an installer release in one directory: the install script, the
# installer_data.json and the OS package. They are meant to be served from one base URL, for
# example as the assets of a GitHub release.
# usage: mksite.sh <build-image.sh output dir> <site dir> <base URL the files are served at>
set -euo pipefail
out=${1:?usage: mksite.sh <image out dir> <site dir> <base URL>}; site=${2:?}; url=${3:?}; url=${url%/}
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$site"
pkg=$(sed -n 's/.*"package": "\(.*\)".*/\1/p' "$out/installer_data.json"); pkg=${pkg##*/}
cp -u "$out/$pkg" "$site/"
(cd "$site" && sha256sum "$pkg" > "$pkg.sha256")
# a full URL as package name is used as is by the Asahi installer
sed "s|\"package\": \".*\"|\"package\": \"$url/$pkg\"|" "$out/installer_data.json" > "$site/installer_data.json"
sed "s|@BASE_URL@|$url|g" "$here/install.in" > "$site/install"
echo "site ready in $site: curl -sL $url/install | sh"
