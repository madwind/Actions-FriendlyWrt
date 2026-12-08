#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
root="$PWD"
base=https://downloads.openwrt.org/snapshots/targets/rockchip/armv8
profile=friendlyarm_nanopi-r28s
feed_repo=madwind/openwrt-packages
size=1024
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
rm -rf "$root/output"
mkdir -p "$root/output"
cd "$work"

get() {
    echo "Downloading $1"
    curl --http1.1 --fail --silent --show-error --location \
        --retry 5 --retry-all-errors --retry-max-time 300 \
        --connect-timeout 20 --max-time 180 --remove-on-error \
        "$1" -o "$2"
}

get "$base/sha256sums" sha256sums
get "$base/profiles.json" profiles.json
revision="$(jq -er '.version_code' profiles.json)"
jq -e --arg p "$profile" '.profiles[$p] != null' profiles.json >/dev/null
ib="$(awk '$2 ~ /openwrt-imagebuilder-.*rockchip-armv8.*\.tar\.(zst|xz)$/ {sub(/^\*/, "", $2); print $2}' sha256sums)"
[[ -n "$ib" && "$ib" != *$'\n'* ]]

feed_commit="$(gh api "repos/$feed_repo/git/ref/heads/repo" --jq .object.sha)"
feed="https://raw.githubusercontent.com/$feed_repo/$feed_commit"
get "$feed/25.12/aarch64_generic/index.json" index.json
version="$(jq -er '.packages["luci-app-nftflow"]' index.json)"
[[ "$version" =~ ^[a-zA-Z0-9.+_~-]+$ ]]
apk="luci-app-nftflow-$version.apk"
tag="OpenWrt-$revision-nftflow-$version-$(git -C "$root" rev-parse --short HEAD)"
if [[ "${SKIP_EXISTING:-0}" == 1 ]] && gh release view "$tag" >/dev/null 2>&1; then
    echo "Already published: $tag"
    exit 0
fi

get "$base/$ib" "$ib"
awk -v f="$ib" '{n=$2; sub(/^\*/, "", n); if(n==f) print $1 "  " f}' sha256sums | sha256sum -c -
tar -xf "$ib"
builder="$(find "$work" -maxdepth 1 -type d -name 'openwrt-imagebuilder-*' -print -quit)"
[[ -n "$builder" ]]
mkdir -p "$builder/packages"
get "$feed/25.12/aarch64_generic/$apk" "$apk"
get "$feed/25.12/aarch64_generic/SHA256SUMS" custom-sums
awk -v f="$apk" '$2==f || $2=="*" f {print $1 "  " f}' custom-sums | sha256sum -c -
cp "$apk" "$builder/packages/"

# Keep the signed custom feed available on the installed system.
mkdir -p "$work/files/etc/apk/keys" "$work/files/etc/apk/repositories.d"
get "$feed/keys/madwind.pem" "$work/files/etc/apk/keys/madwind.pem"
printf '%s\n' 'https://raw.githubusercontent.com/madwind/openwrt-packages/repo/25.12/aarch64_generic/packages.adb' > "$work/files/etc/apk/repositories.d/customfeeds.list"

# Apply the default LAN address on first boot without overriding restored settings.
mkdir -p "$work/files/etc/uci-defaults"
cp "$root/files/etc/uci-defaults/99-lan-address" "$work/files/etc/uci-defaults/99-lan-address"
chmod 0755 "$work/files/etc/uci-defaults/99-lan-address"

packages="$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$root/packages.txt" | xargs)"
cd "$builder"
make image PROFILE="$profile" ROOTFS_PARTSIZE="$size" PACKAGES="$packages" FILES="$work/files"

out="$builder/bin/targets/rockchip/armv8"
shopt -s nullglob
images=("$out"/*"$profile"-squashfs-sysupgrade.img.gz)
[[ ${#images[@]} -eq 1 ]]
manifests=("$out"/*"$profile"*.manifest)
[[ ${#manifests[@]} -ge 1 ]]
grep -q '^luci-app-nftflow ' "${manifests[0]}"
cp "${images[@]}" "${manifests[@]}" "$root/output/"
cd "$root/output"
gzip -t ./*.img.gz
sha256sum ./*.img.gz ./*.manifest > SHA256SUMS
printf '%s\n' "$tag" > release-tag
printf 'Official OpenWrt SNAPSHOT: %s\nDevice: %s\nRoot partition: %s MiB\nNftFlow: %s\nPackage feed commit: %s\n' "$revision" "$profile" "$size" "$version" "$feed_commit" > build-info.txt
