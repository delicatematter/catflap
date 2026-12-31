#!/bin/sh
# Refuses build/Catflap.zip and build/Catflap-source.tar if they hold the name of
# the account that built them, in a path or as the owner of a file in an archive.
# The license texts and the source inside come from upstream: not read.
set -eu
cd "$(dirname "$0")/.."

user=$(id -un)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
refuse() { echo "$1 holds the account name $user" >&2; exit 1; }
# in_path <folder before the name> <file>
in_path() { LC_ALL=C grep -aqE "$1/$user([^A-Za-z0-9._-]|\$)" "$2"; }
# A build path is in the account's home. Not any path: a release is built as "runner", and the app
# names /home/runner, which is in the Linux guest.
in_text() { in_path /Users "$1"; }

# BSD tar also reads the zip and the initrd. It lists "owner group" after a
# link count; GNU tar, in CI, lists "owner/group".
check_archive() {
	tar -tvf "$1" >"$work/list"
	[ -s "$work/list" ] || { echo "$1 is empty" >&2; exit 1; }
	awk -v user="$user" '
		{ if (split($2, owner, "/") != 2) { owner[1] = $3; owner[2] = $4 } }
		owner[1] == user || owner[2] == user { found = 1 }
		END { exit !found }
	' "$work/list" && refuse "a file's owner in $1"
	tar -tf "$1" | sed 's|^|/|' >"$work/names"
	if in_path "" "$work/names"; then refuse "a file name in $1"; fi
}

zip=build/Catflap.zip
source=build/Catflap-source.tar
initrd=$work/initrd

check_archive "$zip"
tar --exclude '*/licenses/*' -xOf "$zip" >"$work/contents"
if in_text "$work/contents"; then refuse "a file in $zip"; fi

cat build/Catflap.app/Contents/XPCServices/*/Contents/Resources/initrd >"$initrd"
check_archive "$initrd"
tar -xOf "$initrd" >"$work/contents"
if in_text "$work/contents"; then refuse "a file in the initrd"; fi

check_archive "$source"
tar -xOf "$source" Catflap-source/NOTICE.txt >"$work/contents"
if in_text "$work/contents"; then refuse "NOTICE.txt in $source"; fi
echo "no account name in $zip or $source"
