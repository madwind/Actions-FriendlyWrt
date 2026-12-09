#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROJECT_DIR="${PROJECT_DIR:-$ROOT_DIR/project}"
cd "$PROJECT_DIR"
source .current_config.mk

src="$PROJECT_DIR/$FRIENDLYWRT_SRC"
rootfs="$src/$FRIENDLYWRT_ROOTFS"
apk="$src/staging_dir/host/bin/apk"
test -d "$rootfs/etc"
test -x "$apk"
test -d "$rootfs/etc/apk/keys"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
download() {
    curl --fail --location --retry 5 --retry-all-errors \
        --connect-timeout 30 --max-time 300 "$1" -o "$2"
    test -s "$2"
}

# Use the exact OpenWrt release configured for this FriendlyWrt build.
version="$(sed -n 's/^CONFIG_VERSION_NUMBER="\([^"]*\)"/\1/p' "$src/.config" | head -n1)"
arch="$(sed -n 's/^CONFIG_TARGET_ARCH_PACKAGES="\([^"]*\)"/\1/p' "$src/.config" | head -n1)"
test -n "$version"
test "$arch" = aarch64_generic
repo="https://downloads.openwrt.org/releases/$version/packages/$arch/packages/packages.adb"

# Fetch Xray from the signed release repository; do not upgrade the base system.
"$apk" --root "$rootfs" --arch "$arch" --keys-dir "$rootfs/etc/apk/keys" \
    --repositories-file /dev/null --repository "$repo" --no-cache \
    fetch --output "$tmp" xray-core
shopt -s nullglob
xray=("$tmp"/xray-core-*.apk)
test "${#xray[@]}" -eq 1

# NftFlow is published as an architecture-independent APK.
download https://api.github.com/repos/madwind/luci-app-nftflow/releases/latest "$tmp/release.json"
asset="$(python3 - "$tmp/release.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    release = json.load(f)
assets = [a["browser_download_url"] for a in release["assets"]
          if a["name"].startswith("luci-app-nftflow-") and a["name"].endswith(".apk")]
if len(assets) != 1:
    raise SystemExit("Expected exactly one NftFlow APK release asset")
print(assets[0])
PY
)"
download "$asset" "$tmp/luci-app-nftflow.apk"

# Dependencies are built with the firmware; no external kernel modules or
# dependency upgrades are permitted. NftFlow releases may be unsigned.
# Match OpenWrt's offline installation mode: do not execute target scripts
# on the host. Both packages' files and APK database entries are installed.
IPKG_INSTROOT="$rootfs" "$apk" --root "$rootfs" --arch "$arch" \
    --repositories-file /dev/null --no-cache --no-scripts --allow-untrusted \
    --no-logfile --preserve-env add "${xray[0]}" "$tmp/luci-app-nftflow.apk"

geodata="$rootfs/usr/share/xray"
install -d "$geodata"
for name in geoip.dat geosite.dat; do
    download "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/$name" "$geodata/$name"
    chmod 0644 "$geodata/$name"
done

# The existing installer generates and enables its own persistent services
# on first boot. Do not run it on the build host.
install -Dm755 "$ROOT_DIR/custom/r28s/install-tune.sh" "$rootfs/etc/uci-defaults/99-r28s-tune"

test -x "$rootfs/usr/bin/xray"
test -f "$rootfs/usr/share/luci/menu.d/luci-app-nftflow.json"
test -x "$rootfs/usr/sbin/ethtool" || test -x "$rootfs/usr/bin/ethtool"
echo "Prebuilt Xray and NftFlow, GeoData and first-boot tuning installed."
