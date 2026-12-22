#!/bin/sh
# Builds build/Catflap.app: the menu bar app and the catflap tool in one
# executable, the relay, and the VM host's XPC service with a Linux kernel and
# the guest initrd, each signed ad hoc with its own App Sandbox entitlements.
set -eu
cd "$(dirname "$0")/.."

# The release script passes the version; a plain build is 0.0.0.
version=${CATFLAP_VERSION:-0.0.0}
# A development build beside an installed Catflap takes its own identifier,
# and with it its own sandbox containers.
id=${CATFLAP_ID:-com.delicatematter.catflap}

alpine=3.25.1
alpine_sha256=ec3045bc27d4fdb0a6f4405f7f8a71058477832225c03f853f062e949d442964
kernel_src="$HOME/Library/Application Support/com.apple.container/kernels/default.kernel-arm64"
# The kernel 'container system kernel set --recommended' installs: in container
# 1.8.0, vmlinux-6.18.56-208-debug from Kata 4.3.1. Kata publishes no checksum.
# After a container update brings a new one, put its SHA-256 here.
kernel_sha256=98a1005f8cc395e99b85775b9dce2b239190520b102bf549f4225104dcd7f511

app=build/Catflap.app
host=$app/Contents/XPCServices/$id.vmhost.xpc
cache=build/cache
rm -rf "$app" build/initrd-root
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$host/Contents/MacOS" "$host/Contents/Resources" "$cache"

xcrun swift build -c release --product catflap
xcrun swift build -c release --product catflap-vmhost
bin=$(xcrun swift build -c release --show-bin-path)
cp "$bin/catflap" "$app/Contents/MacOS/catflap"
cp "$bin/catflap-vmhost" "$host/Contents/MacOS/catflap-vmhost"
(cd relay && CGO_ENABLED=0 go build -trimpath -o "../$app/Contents/MacOS/catflap-relay" .)

[ -f "$kernel_src" ] || { echo "no kernel: run 'container system kernel set --recommended'" >&2; exit 1; }
cp "$kernel_src" "$host/Contents/Resources/kernel"
kernel_got=$(shasum -a 256 "$host/Contents/Resources/kernel" | cut -d ' ' -f 1)
[ "$kernel_got" = "$kernel_sha256" ] || { echo "the kernel's SHA-256 is $kernel_got, not kernel_sha256 in scripts/build.sh" >&2; exit 1; }
# The menu shows it; the kernel is an uncompressed arm64 Image, so its banner is plain text.
kernel_version=$(LC_ALL=C grep -a -o -m 1 'Linux version [0-9][0-9A-Za-z.+_-]*' "$host/Contents/Resources/kernel" | cut -d ' ' -f 3)
[ -n "$kernel_version" ] || { echo "no version in the kernel" >&2; exit 1; }
rm -rf "$app/Contents/Resources/setup" && cp -R setup "$app/Contents/Resources/setup"
cp guest/macos-bake.sh guest/macos-job.sh guest/macos-probe.sh "$app/Contents/Resources/"

iconset=build/AppIcon.iconset
rm -rf "$iconset" && mkdir "$iconset"
for size in 16 32 128 256; do
	sips -z $size $size design/icon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
	sips -z $((size * 2)) $((size * 2)) design/icon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
cp design/icon.png "$iconset/icon_512x512.png"
iconutil -c icns -o "$app/Contents/Resources/AppIcon.icns" "$iconset"
rm -rf "$iconset"

tarball="$cache/alpine-minirootfs-$alpine-aarch64.tar.gz"
if [ ! -f "$tarball" ]; then
	curl -fsSL -o "$tarball.part" "https://dl-cdn.alpinelinux.org/alpine/v${alpine%.*}/releases/aarch64/alpine-minirootfs-$alpine-aarch64.tar.gz"
	mv "$tarball.part" "$tarball"
fi
echo "$alpine_sha256  $tarball" | shasum -a 256 -c - >/dev/null
mkdir build/initrd-root
tar -xzf "$tarball" -C build/initrd-root
cp guest/init guest/probe.sh build/initrd-root/
(cd build/initrd-root && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9) >"$host/Contents/Resources/initrd"
rm -rf build/initrd-root

cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleName</key><string>Catflap</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>CFBundleExecutable</key><string>catflap</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
<key>CatflapKernel</key><string>$kernel_version</string>
</dict></plist>
PLIST

cat >"$host/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id.vmhost</string>
<key>CFBundleName</key><string>catflap-vmhost</string>
<key>CFBundleExecutable</key><string>catflap-vmhost</string>
<key>CFBundlePackageType</key><string>XPC!</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>XPCService</key><dict><key>ServiceType</key><string>Application</string></dict>
</dict></plist>
PLIST

codesign -s - -f --entitlements scripts/relay.entitlements "$app/Contents/MacOS/catflap-relay"
codesign -s - -f --entitlements scripts/vmhost.entitlements "$host"
codesign -s - -f --entitlements scripts/catflap.entitlements "$app"
echo "built $app"
