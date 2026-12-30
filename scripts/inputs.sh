#!/bin/sh
# What Catflap ships from others, each pinned once. build.sh, notice.sh and
# source.sh read it. After a change here, run scripts/source.sh and commit
# what it changes in licenses/.
# shellcheck disable=SC2034

alpine=3.25.1
alpine_sha256=ec3045bc27d4fdb0a6f4405f7f8a71058477832225c03f853f062e949d442964
alpine_url=https://dl-cdn.alpinelinux.org/alpine/v${alpine%.*}/releases/aarch64/alpine-minirootfs-$alpine-aarch64.tar.gz

# The kernel 'container system kernel set --recommended' installs, here by
# container 1.8.0. Its file name is vmlinux-<linux>-<kata_config>-debug, and
# Kata publishes no checksum. The five values change together.
kernel_src="$HOME/Library/Application Support/com.apple.container/kernels/default.kernel-arm64"
kernel_sha256=98a1005f8cc395e99b85775b9dce2b239190520b102bf549f4225104dcd7f511
kata=4.3.1
kata_config=208
linux=6.18.56
# From https://cdn.kernel.org/pub/linux/kernel/v6.x/sha256sums.asc
linux_sha256=4633bbda2ab95eaf2a7af4041236451d6759c72e6946265531af4b3aacefbf89
linux_url=https://cdn.kernel.org/pub/linux/kernel/v${linux%%.*}.x/linux-$linux.tar.xz

# The one copy of the Apache license in the repo. OpenSSL has the same terms.
apache_text=relay/third_party/gvisor-tap-vsock/LICENSE

cache=build/cache

# fetch <url> <file>: downloads once.
fetch() {
	[ -f "$2" ] && return
	curl -fsSL --retry 3 -o "$2.part" "$1"
	mv "$2.part" "$2"
}

# alpine_root <folder>: unpacks the checked minirootfs there.
alpine_root() {
	mkdir -p "$cache" "$1"
	fetch "$alpine_url" "$cache/${alpine_url##*/}"
	echo "$alpine_sha256  $cache/${alpine_url##*/}" | shasum -a 256 -c - >/dev/null
	tar -xzf "$cache/${alpine_url##*/}" -C "$1"
}

# check_kernel: the installed kernel is the pinned one.
check_kernel() {
	[ -f "$kernel_src" ] || { echo "no kernel: run 'container system kernel set --recommended'" >&2; exit 1; }
	got=$(shasum -a 256 "$kernel_src" | cut -d ' ' -f 1)
	[ "$got" = "$kernel_sha256" ] || { echo "the kernel's SHA-256 is $got, not kernel_sha256 in scripts/inputs.sh" >&2; exit 1; }
	got=$(basename "$(readlink "$kernel_src")")
	[ "$got" = "vmlinux-$linux-$kata_config-debug" ] || { echo "the kernel is $got, not linux and kata_config in scripts/inputs.sh" >&2; exit 1; }
}
