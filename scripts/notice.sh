#!/bin/sh
# Usage: scripts/notice.sh <folder with the Alpine minirootfs, from the repo root>
# Prints licenses/NOTICE.txt from the pins in inputs.sh and the minirootfs's
# own package list. source.sh writes the file; build.sh compares it.
set -eu
cd "$(dirname "$0")/.."
. scripts/inputs.sh

cat <<TEXT
Third-party software in Catflap.app

Catflap itself is under the MIT license (LICENSE). The app also ships the
software below, each under its own license. The license texts are in this folder.

The source code of the Linux kernel and of every Alpine package below is in
Catflap-source.tar. It is on the same page as Catflap.zip, for each release:
https://github.com/delicatematter/catflap/releases


1. Linux kernel $linux (GPL-2.0 WITH Linux-syscall-note): linux.txt

File: Contents/XPCServices/*.vmhost.xpc/Contents/Resources/kernel
The unchanged vmlinux-$linux-$kata_config-debug from Kata Containers $kata.

Kernel source: $linux_url
Kata's config, patches and build: https://github.com/kata-containers/kata-containers/tree/$kata/tools/packaging/kernel
Kata release: https://github.com/kata-containers/kata-containers/releases/tag/$kata

Catflap-source.tar also holds the full config, taken from the kernel file itself.


2. Alpine Linux $alpine packages: alpine/

File: Contents/XPCServices/*.vmhost.xpc/Contents/Resources/initrd
Alpine's minimal root file system with two files added, /init and /probe.sh.
Both are Catflap's own.

Root file system: $alpine_url

Each package has its version, its license as Alpine states it, and the link to
its build recipe and patches. The recipe names the upstream source. The texts
are in alpine/, by the recipe's name. Where a recipe has none there, GPL-2.0 is
in alpine/busybox.txt, MPL-2.0 in alpine/MPL-2.0.txt and MIT in linux.txt.

libcrypto3 and libssl3 are OpenSSL, under the Apache license in Apache-2.0.txt:
  Copyright (c) 1998-2026 The OpenSSL Project Authors
  Copyright (c) 1995-1998 Eric A. Young, Tim J. Hudson

TEXT
awk '
	/^P:/ { p = substr($0, 3) }
	/^V:/ { v = substr($0, 3) }
	/^L:/ { l = substr($0, 3) }
	/^o:/ { o = substr($0, 3) }
	/^c:/ { c = substr($0, 3) }
	/^$/ && p != "" {
		print p " " v " (" l ")"
		print "  https://gitlab.alpinelinux.org/alpine/aports/-/tree/" c "/main/" o
		p = ""
	}
' "$1/lib/apk/db/installed"
cat <<TEXT


3. Go modules and the Go standard library: relay/

File: Contents/MacOS/catflap-relay
Each folder in relay/ is one module, with the license files it comes with.
relay/github.com/delicatematter/catflap/relay/third_party holds the license of
the gvisor-tap-vsock code that Catflap changed, and a NOTICE with the changes.
TEXT
