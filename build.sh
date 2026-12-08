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
    local attempt limit=6 before after stagnant=0
    case "$1" in "$base/"*) limit=60;; esac
    echo "Downloading $1"
    for ((attempt=1; attempt<=limit; attempt++)); do
        before="$(stat -c %s "$2.part" 2>/dev/null || echo 0)"
        echo "Download attempt $attempt/$limit; resume at $before bytes"
        if curl --http1.1 --fail --show-error --location --progress-bar \
            --connect-timeout 20 --speed-limit 1024 --speed-time 60 \
            --max-time 600 --continue-at - "$1" -o "$2.part"; then
            mv "$2.part" "$2"
            return 0
        fi
        after="$(stat -c %s "$2.part" 2>/dev/null || echo 0)"
        echo "Partial download: $after bytes"
        if (( after > before )); then stagnant=0; else stagnant=$((stagnant+1)); fi
        if (( stagnant >= 10 )); then
            echo "Download made no progress for 10 attempts" >&2
            return 1
        fi
        sleep 5
    done
    return 1
}

echo '[1/5] Read upstream metadata and package version'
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

echo '[2/5] Download and verify Image Builder'
cache="$HOME/.cache/openwrt-imagebuilder"
mkdir -p "$cache"
# Adapt the official Docker setup.sh verification steps for native use.
# Keep partial downloads scoped to the expected upstream archive digest.
signed="$cache/signed-$ib_hash"
mkdir -p "$signed"
if [ ! -f "$signed/sha256sums" ]; then
    get "$base/sha256sums" "$signed/sha256sums"
fi
if [ ! -f "$signed/sha256sums.asc" ]; then
    get "$base/sha256sums.asc" "$signed/sha256sums.asc"
fi
export GNUPGHOME="$work/gnupg"
mkdir -m 0700 "$GNUPGHOME"
gpg --batch --import "$root"/keys/*.asc
if ! gpg --batch --verify "$signed/sha256sums.asc" "$signed/sha256sums"; then
    rm -f "$signed/sha256sums" "$signed/sha256sums.asc"
    echo "Signed checksum index changed or failed verification; retry against a fresh snapshot" >&2
    exit 1
fi
signed_hash="$(awk -v f="$ib" '{n=$2; sub(/^[*]/, "", n); if(n==f) print $1}' "$signed/sha256sums")"
if [[ "$signed_hash" != "$ib_hash" ]]; then
    rm -f "$signed/sha256sums" "$signed/sha256sums.asc"
    echo "Snapshot checksum index and directory disagree; retry after upstream sync" >&2
    exit 1
fi

archive="$cache/$ib_hash-$ib"
valid_archive() {
    [ -f "$archive" ] && printf '%s  %s\n' "$ib_hash" "$archive" | sha256sum -c -
}
if ! valid_archive; then
    rm -f "$archive"
    get "$base/$ib" "$archive"
    if ! valid_archive; then
        rm -f "$archive"
        exit 1
    fi
fi
# Keep only the current verified archive in the cache.
find "$cache" -maxdepth 1 -type f ! -name "$ib_hash-$ib" -delete
find "$cache" -maxdepth 1 -type d -name "signed-*" ! -name "signed-$ib_hash" -exec rm -rf {} +
tar -xf "$archive"
echo '[3/5] Prepare custom packages and files'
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
chmod 0644 "$work/files/etc/uci-defaults/99-lan-address"

packages="$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$root/packages.txt" | xargs)"
cd "$builder"
echo '[4/5] Assemble firmware using official Image Builder'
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
echo '[5/5] Verify official build checksums'
image="${images[0]##*/}"
(cd "$out"; awk -v f="$image" '$2==f || $2=="*" f {print $1 "  " f}' sha256sums | sha256sum -c -)
# OpenWrt sysupgrade includes fwtool metadata after the gzip stream.
# Do not run gzip -t on the unmodified final image.
if [ -f "$out/profiles.json" ]; then
    actual_revision="$(jq -er '.version_code' "$out/profiles.json")"
    if [[ "$actual_revision" != "$revision" ]]; then
        echo "Snapshot changed during build: expected $revision, got $actual_revision" >&2
        exit 1
    fi
fi
sha256sum ./*.img.gz ./*.manifest > SHA256SUMS
printf '%s\n' "$tag" > release-tag
printf 'Official OpenWrt SNAPSHOT: %s\nDevice: %s\nRoot partition: %s MiB\nNftFlow: %s\nPackage feed commit: %s\n' "$revision" "$profile" "$size" "$version" "$feed_commit" > build-info.txt
