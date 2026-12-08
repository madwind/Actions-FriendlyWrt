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
    local attempt
    for attempt in 1 2 3 4 5 6; do
        if curl --http1.1 --fail --silent --show-error --location \
            --connect-timeout 20 --speed-limit 1024 --speed-time 60 \
            --max-time 600 --continue-at - "$1" -o "$2.part"; then
            mv "$2.part" "$2"
            return 0
        fi
        sleep 5
    done
    return 1
}

get "$base/profiles.json" profiles.json
get "$base/" target-index.html
revision="$(jq -er '.version_code' profiles.json)"
jq -e --arg p "$profile" '.profiles[$p] != null' profiles.json >/dev/null
ib="openwrt-imagebuilder-rockchip-armv8.Linux-x86_64.tar.zst"
# The official directory index publishes the archive SHA256 directly.
ib_hash="$(python3 - "$ib" <<'PY'
import re, sys
from html.parser import HTMLParser
class Rows(HTMLParser):
    def __init__(self):
        super().__init__()
        self.rows = []
        self.row = None
    def handle_starttag(self, tag, attrs):
        if tag == "tr":
            self.row = []
        if tag == "a" and self.row is not None:
            self.row.extend(v for k, v in attrs if k == "href" and v)
    def handle_data(self, data):
        if self.row is not None:
            self.row.append(data)
    def handle_endtag(self, tag):
        if tag == "tr" and self.row is not None:
            self.rows.append(" ".join(self.row))
            self.row = None
p = Rows()
p.feed(open("target-index.html").read())
matches = {h for row in p.rows if sys.argv[1] in row for h in re.findall(r"\b[0-9a-f]{64}\b", row)}
if len(matches) != 1:
    sys.exit("Cannot find unique Image Builder SHA256 in official index")
print(matches.pop())
PY
)"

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

# Only accept bytes matching the official directory's SHA256.
cache="${HOME}/.cache/openwrt-imagebuilder/$ib_hash"
mkdir -p "$cache"
valid_archive() {
    printf '%s  %s\n' "$ib_hash" "$1" | sha256sum -c -
}
if ! valid_archive "$cache/$ib"; then
    rm -f "$cache/$ib"
    for mirror in \
        https://downloads.openwrt.org \
        https://mirror.math.princeton.edu/pub/openwrt \
        https://ftp5.gwdg.de/pub/linux/openwrt \
        https://mirrors.ustc.edu.cn/openwrt; do
        url="$mirror/snapshots/targets/rockchip/armv8/$ib"
        echo "Trying $url"
        rm -f "$cache/$ib.part"
        for attempt in 1 2; do
            if curl --http1.1 --fail --silent --show-error --location \
                --connect-timeout 15 --speed-limit 16384 --speed-time 30 \
                --max-time 120 --continue-at - "$url" -o "$cache/$ib.part"; then
                if valid_archive "$cache/$ib.part"; then
                    mv "$cache/$ib.part" "$cache/$ib"
                fi
                break
            fi
        done
        rm -f "$cache/$ib.part"
        [[ -f "$cache/$ib" ]] && break
    done
fi
valid_archive "$cache/$ib"
cp "$cache/$ib" "$ib"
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
# OpenWrt appends fwtool metadata after the gzip stream.
# Check the builder's checksum, then validate a metadata-free temporary copy.
image="${images[0]##*/}"
awk -v f="$image" '{n=$2; sub(/^\\*/, "", n); if(n==f) print $1 "  " f}' "$out/sha256sums" | sha256sum -c -
fwtool="$(find "$builder/staging_dir" -type f -name fwtool -executable -print -quit)"
[[ -n "$fwtool" ]]
"$fwtool" -i "$work/image-metadata.json" "$image"
jq -e --arg p "$profile" '.supported_devices | any(. == $p or . == "friendlyarm,nanopi-r28s")' "$work/image-metadata.json" >/dev/null
cp "$image" "$work/check.img.gz"
"$fwtool" -s /dev/null -t "$work/check.img.gz" || :
"$fwtool" -i /dev/null -t "$work/check.img.gz"
gzip -t "$work/check.img.gz"
sha256sum ./*.img.gz ./*.manifest > SHA256SUMS
printf '%s\n' "$tag" > release-tag
printf 'Official OpenWrt SNAPSHOT: %s\nDevice: %s\nRoot partition: %s MiB\nNftFlow: %s\nPackage feed commit: %s\n' "$revision" "$profile" "$size" "$version" "$feed_commit" > build-info.txt
