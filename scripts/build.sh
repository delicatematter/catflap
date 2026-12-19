#!/bin/sh
# Builds build/Catflap.app: the catflap tool, the relay, a Linux kernel and the
# guest initrd, signed ad hoc with the App Sandbox entitlements.
set -eu
cd "$(dirname "$0")/.."

alpine=3.25.1
alpine_sha256=ec3045bc27d4fdb0a6f4405f7f8a71058477832225c03f853f062e949d442964
kernel_src="$HOME/Library/Application Support/com.apple.container/kernels/default.kernel-arm64"

app=build/Catflap.app
cache=build/cache
rm -rf "$app" build/initrd-root
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$cache"

xcrun swift build -c release --product catflap
cp "$(xcrun swift build -c release --show-bin-path)/catflap" "$app/Contents/MacOS/catflap"
(cd relay && CGO_ENABLED=0 go build -trimpath -o "../$app/Contents/MacOS/catflap-relay" .)

[ -f "$kernel_src" ] || { echo "no kernel: run 'container system kernel set --recommended'" >&2; exit 1; }
cp "$kernel_src" "$app/Contents/Resources/kernel"
rm -rf "$app/Contents/Resources/setup" && cp -R setup "$app/Contents/Resources/setup"

tarball="$cache/alpine-minirootfs-$alpine-aarch64.tar.gz"
if [ ! -f "$tarball" ]; then
	curl -fsSL -o "$tarball.part" "https://dl-cdn.alpinelinux.org/alpine/v${alpine%.*}/releases/aarch64/alpine-minirootfs-$alpine-aarch64.tar.gz"
	mv "$tarball.part" "$tarball"
fi
echo "$alpine_sha256  $tarball" | shasum -a 256 -c - >/dev/null
mkdir build/initrd-root
tar -xzf "$tarball" -C build/initrd-root
cp guest/init guest/probe.sh build/initrd-root/
(cd build/initrd-root && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9) >"$app/Contents/Resources/initrd"
rm -rf build/initrd-root

cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.delicatematter.catflap</string>
<key>CFBundleName</key><string>Catflap</string>
<key>CFBundleExecutable</key><string>catflap</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
</dict></plist>
PLIST

codesign -s - -f --entitlements scripts/relay.entitlements "$app/Contents/MacOS/catflap-relay"
codesign -s - -f --entitlements scripts/catflap.entitlements "$app"
echo "built $app"
