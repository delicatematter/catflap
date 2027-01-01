#!/bin/sh
# Builds build/Catflap.app: the menu bar app and the catflap tool in one
# executable, the relay, and the VM host's XPC service with a Linux kernel and
# the guest initrd, each signed ad hoc with its own App Sandbox entitlements.
set -eu
cd "$(dirname "$0")/.."

# .github/release.sh passes the version; a plain build is 0.0.0.
version=${CATFLAP_VERSION:-0.0.0}
# A development build beside an installed Catflap takes its own identifier,
# and with it its own sandbox containers.
id=${CATFLAP_ID:-com.delicatematter.catflap}

. scripts/inputs.sh

app=build/Catflap.app
host=$app/Contents/XPCServices/$id.vmhost.xpc
rm -rf "$app" build/initrd-root
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$host/Contents/MacOS" "$host/Contents/Resources"

get_kernel
get_go
# Not another version that go.mod or the developer's settings name.
export GOTOOLCHAIN=local
go=$PWD/$goroot/bin/go
alpine_root build/initrd-root
# licenses/ is written from the same inputs, so it must name exactly these.
scripts/notice.sh build/initrd-root | diff licenses/NOTICE.txt - >&2 || { echo "licenses/ does not match what this build ships: run scripts/source.sh and commit licenses/" >&2; exit 1; }

xcrun swift build -c release --product catflap
xcrun swift build -c release --product catflap-vmhost
bin=$(xcrun swift build -c release --show-bin-path)
cp "$bin/catflap" "$app/Contents/MacOS/catflap"
cp "$bin/catflap-vmhost" "$host/Contents/MacOS/catflap-vmhost"
# The debug symbols hold the paths of the build folder, and with them the
# account name of whoever builds it.
xcrun strip -S "$app/Contents/MacOS/catflap" "$host/Contents/MacOS/catflap-vmhost"
# cgo: the relay asks the Mac's resolver through its C interface.
export CGO_ENABLED=1 CC="xcrun clang" CGO_CFLAGS="-O2 -mmacosx-version-min=26.0" CGO_LDFLAGS="-mmacosx-version-min=26.0"
(cd relay && "$go" build -trimpath -ldflags "-s -w" -o "../$app/Contents/MacOS/catflap-relay" .)

cp "$kernel" "$host/Contents/Resources/kernel"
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

cp guest/init guest/probe.sh build/initrd-root/
(cd build/initrd-root && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9) >"$host/Contents/Resources/initrd"
rm -rf build/initrd-root

licenses=$app/Contents/Resources/licenses
cp -R licenses "$licenses"
cp LICENSE "$licenses/LICENSE"
cp "$apache_text" "$licenses/Apache-2.0.txt"
# Each module in the relay, with the license files between its root and the
# packages the relay uses. A module with none stops the build.
(
	cd relay
	"$go" list -deps -f '{{with .Module}}{{.Path}}|{{.Dir}}|{{$.Dir}}{{end}}' . | sort -u >../build/relay-packages
	while IFS='|' read -r module root dir; do
		while :; do
			for f in "$dir"/LICEN[CS]E* "$dir"/COPYING* "$dir"/NOTICE* "$dir"/PATENTS*; do
				[ -f "$f" ] || continue
				to=../$licenses/relay/$module${dir#"$root"}
				mkdir -p "$to"
				install -m 644 "$f" "$to/"
			done
			[ "$dir" = "$root" ] && break
			dir=${dir%/*}
		done
		# The relay's own code is under Catflap's LICENSE.
		[ "$root" = "$PWD" ] || find "../$licenses/relay/$module" -name "LICEN[CS]E*" -o -name "COPYING*" 2>/dev/null | grep -q . || { echo "no license file in $module" >&2; exit 1; }
	done <../build/relay-packages
	rm ../build/relay-packages
)
mkdir "$licenses/relay/go"
install -m 644 "$goroot/LICENSE" "$licenses/relay/go/LICENSE"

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
