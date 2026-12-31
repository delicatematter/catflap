#!/bin/sh
# What Catflap ships from others and what builds it, each pinned once. build.sh, notice.sh and
# source.sh read it. After a change of Alpine or the kernel, run
# scripts/source.sh and commit what it changes in licenses/.
# shellcheck disable=SC2034

alpine=3.25.1
alpine_sha256=ec3045bc27d4fdb0a6f4405f7f8a71058477832225c03f853f062e949d442964
alpine_url=https://dl-cdn.alpinelinux.org/alpine/v${alpine%.*}/releases/aarch64/alpine-minirootfs-$alpine-aarch64.tar.gz

# Kata's debug kernel, the one Apple's container 1.8.0 recommends. Kata
# publishes no checksum for it. The five values change together.
kernel_sha256=98a1005f8cc395e99b85775b9dce2b239190520b102bf549f4225104dcd7f511
kata=4.3.1
kata_config=208
linux=6.18.56
# From https://cdn.kernel.org/pub/linux/kernel/v6.x/sha256sums.asc
linux_sha256=4633bbda2ab95eaf2a7af4041236451d6759c72e6946265531af4b3aacefbf89
linux_url=https://cdn.kernel.org/pub/linux/kernel/v${linux%%.*}.x/linux-$linux.tar.xz

# Unpacks Kata's release: macOS has no zstd.
zstd=1.6.0
zstd_sha256=2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8

# Builds the relay, and its standard library ships in it. From https://go.dev/dl/
go_version=1.27.5
go_sha256=fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0

# The one copy of the Apache license in the repo. OpenSSL has the same terms.
apache_text=relay/third_party/gvisor-tap-vsock/LICENSE

cache=build/cache
kernel=$cache/vmlinux-$linux-$kata_config-debug
goroot=$cache/go-$go_version

# fetch <url> <file>: downloads once.
fetch() {
	[ -f "$2" ] && return
	mkdir -p "${2%/*}"
	curl -fsSL --retry 3 -o "$2.part" "$1"
	mv "$2.part" "$2"
}

# check <file> <SHA-256>
check() {
	echo "$2  $1" | shasum -a 256 -c - >/dev/null || { echo "wrong SHA-256: $1" >&2; exit 1; }
}

# alpine_root <folder>: unpacks the checked minirootfs there.
alpine_root() {
	mkdir -p "$1"
	fetch "$alpine_url" "$cache/${alpine_url##*/}"
	check "$cache/${alpine_url##*/}" "$alpine_sha256"
	tar -xzf "$cache/${alpine_url##*/}" -C "$1"
}

# get_kernel: puts the checked kernel at $kernel. Kata has it only inside a
# release of about 680 MB, which is not kept.
get_kernel() {
	if [ ! -f "$kernel" ]; then
		zstd_tar=$cache/zstd-$zstd.tar.gz
		fetch "https://github.com/facebook/zstd/releases/download/v$zstd/zstd-$zstd.tar.gz" "$zstd_tar"
		check "$zstd_tar" "$zstd_sha256"
		tar -xzf "$zstd_tar" -C "$cache"
		make -s -C "$cache/zstd-$zstd/programs" zstd >/dev/null
		kata_static=$cache/kata-static-$kata-arm64.tar.zst
		fetch "https://github.com/kata-containers/kata-containers/releases/download/$kata/${kata_static##*/}" "$kata_static"
		"$cache/zstd-$zstd/programs/zstd" -dcq "$kata_static" | tar -xOf - "./opt/kata/share/kata-containers/${kernel##*/}" >"$kernel.part"
		mv "$kernel.part" "$kernel"
		rm -rf "$kata_static" "$cache/zstd-$zstd"
	fi
	check "$kernel" "$kernel_sha256"
}

# get_go: puts the checked Go at $goroot.
get_go() {
	go_tar=$cache/go$go_version.darwin-arm64.tar.gz
	fetch "https://go.dev/dl/${go_tar##*/}" "$go_tar"
	check "$go_tar" "$go_sha256"
	[ ! -d "$goroot" ] || return 0
	rm -rf "$goroot.part" && mkdir "$goroot.part"
	tar -xzf "$go_tar" -C "$goroot.part" --strip-components 1
	mv "$goroot.part" "$goroot"
}
