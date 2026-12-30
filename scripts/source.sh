#!/bin/sh
# Writes build/Catflap-source.tar: the source of the Linux kernel and of every
# Alpine package in Catflap.app. Also writes licenses/ from that source.
# The downloads stay in build/cache.
set -eu
cd "$(dirname "$0")/.."
. scripts/inputs.sh

check_kernel
work=build/source
out=$work/Catflap-source
rm -rf "$work" build/Catflap-source.tar
trap 'rm -rf "$work"' EXIT
mkdir -p "$out/linux" "$out/alpine" "$work/root" "$cache/source"

# get <url> <SHA algorithm> <SHA> <folder>
get() {
	cached=$cache/source/${1##*/}
	fetch "$1" "$cached"
	echo "$3  $cached" | shasum -a "$2" -c - >/dev/null || { echo "wrong SHA-$2: $cached" >&2; exit 1; }
	cp "$cached" "$4/"
}

# apache_terms <file>: the Apache license's terms, without the appendix, on one line.
apache_terms() {
	tr -s ' \t\n' ' ' <"$1" | sed 's/^ //; s/ END OF TERMS AND CONDITIONS.*//; s|http://www.apache.org|https://www.apache.org|'
}
apache=$(apache_terms "$apache_text")

# The kernel: its source, Kata's build of it, and the config inside the file.
get "$linux_url" 256 "$linux_sha256" "$out/linux"
kata_tar=$cache/source/kata-containers-$kata.tar.gz
fetch "https://github.com/kata-containers/kata-containers/archive/refs/tags/$kata.tar.gz" "$kata_tar"
cp "$kata_tar" "$out/linux/"
tar -xzf "$kata_tar" -C "$work" "kata-containers-$kata/versions.yaml" "kata-containers-$kata/tools/packaging/kernel"
grep -q "version: \"v$linux\"" "$work/kata-containers-$kata/versions.yaml" &&
	[ "$(cat "$work/kata-containers-$kata/tools/packaging/kernel/kata_config_version")" = "$kata_config" ] ||
	{ echo "Kata $kata does not build Linux $linux with config $kata_config: fix kata in scripts/inputs.sh" >&2; exit 1; }
offset=$(LC_ALL=C grep -abo IKCFG_ST "$kernel_src" | head -n 1 | cut -d : -f 1)
# gunzip warns about the bytes after the config.
tail -c +$((offset + 9)) "$kernel_src" | gunzip -c >"$out/linux/config-$linux-$kata_config-debug" 2>/dev/null || true
grep -q "^# Linux/arm64 $linux Kernel Configuration" "$out/linux/config-$linux-$kata_config-debug" || { echo "no config in the kernel" >&2; exit 1; }

rm -rf licenses
mkdir -p licenses/alpine
tar -xJf "$out/linux/linux-$linux.tar.xz" -C "$work" "linux-$linux/COPYING" "linux-$linux/LICENSES"
(cd "$work/linux-$linux" && for f in COPYING $(find LICENSES -type f | LC_ALL=C sort); do
	printf '==== %s\n\n' "$f"
	cat "$f"
done) >licenses/linux.txt

# Each Alpine package: the recipe at the commit it was built from, and the
# files the recipe names, checked against its SHA-512 list.
alpine_root "$work/root"
awk '/^o:/ { o = substr($0, 3) } /^c:/ { print o, substr($0, 3) }' "$work/root/lib/apk/db/installed" | sort -u >"$work/origins"
while read -r origin commit; do
	recipe=$cache/source/aports-$origin-$commit.tar.gz
	fetch "https://gitlab.alpinelinux.org/alpine/aports/-/archive/$commit/aports-$commit.tar.gz?path=main/$origin" "$recipe"
	mkdir "$out/alpine/$origin" "$work/$origin"
	tar -xzf "$recipe" -C "$out/alpine/$origin" --strip-components 3
	[ -f "$out/alpine/$origin/APKBUILD" ] || { echo "no recipe for $origin" >&2; exit 1; }
	cp -R "$out/alpine/$origin" "$work/$origin/aports"
	sed -n '/^sha512sums="/,/"$/p' "$out/alpine/$origin/APKBUILD" | sed 's/^sha512sums="//; s/"$//' | grep . >"$work/sums" || true
	while read -r sum file; do
		if [ ! -f "$out/alpine/$origin/$file" ]; then
			get "https://distfiles.alpinelinux.org/distfiles/v${alpine%.*}/$file" 512 "$sum" "$out/alpine/$origin"
			case $file in *.tar.*) tar -xf "$out/alpine/$origin/$file" -C "$work/$origin" ;; esac
		fi
	done <"$work/sums"

	# Its license files, then the notices that stand only in a source file.
	(cd "$work/$origin" && find . -type f | grep -Ev '/(contrib|demos|doc|external|fuzz|test|tests|testsuite|util)/' | LC_ALL=C sort >../files
	grep -Ei '/(licen[cs]e|copying|copyright|notice)[^/]*$' ../files | while read -r f; do
		printf '==== %s\n\n' "$f"
		if [ "$(apache_terms "$f")" = "$apache" ]; then echo "Its text is Apache-2.0.txt, one folder up."; else cat "$f"; fi
	done
	grep -E '\.[chS]$' ../files | tr '\n' '\0' | xargs -0 grep -lE 'Redistribution and use|Permission is hereby|Permission to use' | while read -r f; do
		printf '\n==== %s\n\n' "$f"
		awk '
			/\/\*/ { inside = 1; text = "" }
			inside { text = text $0 "\n" }
			/\*\// { if (text ~ /Redistribution and use|Permission is hereby|Permission to use/) printf "%s", text; inside = 0; text = "" }
		' "$f"
	done) >"licenses/alpine/$origin.txt"
	[ -s "licenses/alpine/$origin.txt" ] || rm "licenses/alpine/$origin.txt"
done <"$work/origins"
# No package brings the text of the MPL.
curl -fsSL -o licenses/alpine/MPL-2.0.txt https://www.mozilla.org/media/MPL/2.0/index.txt
scripts/notice.sh "$work/root" >licenses/NOTICE.txt
# OpenSSL names its owners only in its README.
grep '^Copyright (c)' "$work"/openssl/openssl-*/README.md >"$work/owners"
while read -r line; do
	grep -qF "$line" licenses/NOTICE.txt || { echo "scripts/notice.sh lacks OpenSSL's line: $line" >&2; exit 1; }
done <"$work/owners"

cp licenses/NOTICE.txt "$out/"
# Without these, tar stores the account name of whoever builds it.
tar -cf build/Catflap-source.tar --uid 0 --gid 0 --uname root --gname root -C "$work" Catflap-source
echo "built build/Catflap-source.tar"
