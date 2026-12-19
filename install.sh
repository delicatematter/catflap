#!/bin/sh
# Installs Catflap.app from the latest GitHub release and opens it.
#
#   gh api repos/delicatematter/catflap/contents/install.sh -H 'Accept: application/vnd.github.raw' | sh
#   curl -fsSL https://raw.githubusercontent.com/delicatematter/catflap/main/install.sh | sh   (once the repo is public)
#
# A file that gh or curl downloads has no quarantine mark, so macOS opens the
# ad hoc signed app without a prompt. The app goes to /Applications if it can
# be written, else to ~/Applications, or to the folder given as the argument.
set -eu
repo=delicatematter/catflap
id=com.delicatematter.catflap
dir=${1:-}
if [ -z "$dir" ]; then
	if [ -w /Applications ]; then dir=/Applications; else dir="$HOME/Applications"; fi
fi
mkdir -p "$dir"

tmp=$(mktemp -d)
stage=$(mktemp -d "$dir/.catflap-install.XXXXXX")
trap 'rm -rf "$tmp" "$stage"' EXIT
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
	gh release download --repo "$repo" --pattern Catflap.zip --dir "$tmp"
else
	curl -fsSL -o "$tmp/Catflap.zip" "https://github.com/$repo/releases/latest/download/Catflap.zip"
fi
# The new app must be whole before anything installed is touched.
ditto -x -k "$tmp/Catflap.zip" "$stage"
codesign --verify --strict --deep "$stage/Catflap.app"

running() { [ "$(osascript -e "application id \"$id\" is running")" = true ]; }
if running; then
	# Quitting stops its VMs first. The app answers the quit event with
	# "User cancelled" and exits on its own once they have stopped.
	osascript -e "tell application id \"$id\" to quit" >/dev/null 2>&1 || true
	n=0
	while running && [ "$n" -lt 60 ]; do sleep 1; n=$((n + 1)); done
	if running; then
		echo "Catflap is still running; nothing was changed" >&2
		exit 1
	fi
fi

if [ -e "$dir/Catflap.app" ]; then mv "$dir/Catflap.app" "$stage/old.app"; fi
mv "$stage/Catflap.app" "$dir/Catflap.app"
open "$dir/Catflap.app"
echo "installed $dir/Catflap.app"
