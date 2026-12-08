#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
root="$PWD"
profile=friendlyarm_nanopi-r28s
size=1024
container=ghcr.io/openwrt/imagebuilder:rockchip-armv8-SNAPSHOT
feed_repo=madwind/openwrt-packages
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
rm -rf "$root/output"
mkdir -p "$root/output" "$work/input/packages" "$work/input/files/etc/apk/keys" "$work/input/files/etc/apk/repositories.d" "$work/input/files/etc/uci-defaults" "$work/bin" "$root/dl"

get() {
    echo "Downloading $1"
    curl --fail --silent --show-error --location --retry 3 --retry-all-errors --connect-timeout 20 --max-time 180 "$1" -o "$2"
}
feed_commit="$(gh api "repos/$feed_repo/git/ref/heads/repo" --jq .object.sha)"
feed="https://raw.githubusercontent.com/$feed_repo/$feed_commit"
get "$feed/25.12/aarch64_generic/index.json" "$work/index.json"
version="$(jq -er '.packages["luci-app-nftflow"]' "$work/index.json")"
[[ "$version" =~ ^[a-zA-Z0-9.+_~-]+$ ]]
apk="luci-app-nftflow-$version.apk"
get "$feed/25.12/aarch64_generic/$apk" "$work/input/packages/$apk"
get "$feed/25.12/aarch64_generic/SHA256SUMS" "$work/custom-sums"
(cd "$work/input/packages"; awk -v f="$apk" '$2==f || $2=="*" f {print $1 "  " f}' "$work/custom-sums" | sha256sum -c -)
get "$feed/keys/madwind.pem" "$work/input/files/etc/apk/keys/madwind.pem"
printf '%s\n' 'https://raw.githubusercontent.com/madwind/openwrt-packages/repo/25.12/aarch64_generic/packages.adb' > "$work/input/files/etc/apk/repositories.d/customfeeds.list"
install -m 0644 files/etc/uci-defaults/99-lan-address "$work/input/files/etc/uci-defaults/99-lan-address"
packages="$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' packages.txt | xargs)"

docker pull "$container"
# The official image runs as buildbot, not as the host runner.
# Make only the dedicated bind mounts writable by the container.
chmod a+rx "$work" "$work/input"
chmod -R a+rX "$work/input"
chmod -R a+rwX "$work/bin" "$root/dl"
docker run --rm \
    -v "$work/bin:/builder/bin" \
    -v "$root/dl:/builder/dl" \
    -v "$work/input:/input:ro" \
    -e "PROFILE=$profile" -e "ROOTFS_PARTSIZE=$size" -e "PACKAGES=$packages" \
    "$container" bash -ec '
        if [ ! -d ./scripts ]; then
            bash ./setup.sh
        fi
        mkdir -p packages
        cp /input/packages/*.apk packages/
        make image PROFILE="$PROFILE" ROOTFS_PARTSIZE="$ROOTFS_PARTSIZE" PACKAGES="$PACKAGES" FILES=/input/files
    '

out="$work/bin/targets/rockchip/armv8"
shopt -s nullglob
images=("$out"/*"$profile"-squashfs-sysupgrade.img.gz)
manifests=("$out"/*"$profile"*.manifest)
[[ ${#images[@]} -eq 1 && ${#manifests[@]} -ge 1 ]]
grep -q '^luci-app-nftflow ' "${manifests[0]}"
revision="$(jq -er '.version_code' "$out/profiles.json")"
[[ "$revision" =~ ^[a-zA-Z0-9.+_~-]+$ ]]
image="${images[0]##*/}"
(cd "$out"; awk -v f="$image" '$2==f || $2=="*" f {print $1 "  " f}' sha256sums | sha256sum -c -)
tag="OpenWrt-$revision-nftflow-$version-$(git -C "$root" rev-parse --short HEAD)"
if [[ "${SKIP_EXISTING:-0}" == 1 ]] && gh release view "$tag" >/dev/null 2>&1; then
    echo "Already published: $tag"
    exit 0
fi
cp "${images[@]}" "${manifests[@]}" "$root/output/"
cd "$root/output"
sha256sum ./*.img.gz ./*.manifest > SHA256SUMS
printf '%s\n' "$tag" > release-tag
printf 'Official OpenWrt SNAPSHOT: %s\nDevice: %s\nRoot partition: %s MiB\nNftFlow: %s\nPackage feed commit: %s\nBuilder container: %s\n' "$revision" "$profile" "$size" "$version" "$feed_commit" "$container" > build-info.txt
