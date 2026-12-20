#!/bin/sh
# Usage: scripts/release.sh <version>   (for example 0.1.0)
# Builds Catflap.app with that version, zips it as build/Catflap.zip, and
# creates the GitHub release v<version> with the zip and its SHA-256 file.
# Refuses a dirty tree or a commit that is not on origin/main.
set -eu
cd "$(dirname "$0")/.."

[ $# -eq 1 ] || { echo "usage: scripts/release.sh <version>" >&2; exit 2; }
version=$1
case $version in
*[!0-9.]* | '' | .* | *. | *..*) echo "version must look like 1.2.3" >&2; exit 2 ;;
esac
tag=v$version

[ -z "$(git status --porcelain)" ] || { echo "uncommitted changes" >&2; exit 1; }
git fetch -q origin main --tags
commit=$(git rev-parse HEAD)
git merge-base --is-ancestor "$commit" origin/main || { echo "$commit is not on origin/main" >&2; exit 1; }

previous=$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)
notes=$(git log --format='- %s' "${previous:+$previous..}$commit")

CATFLAP_VERSION=$version scripts/build.sh
codesign --verify --strict --deep build/Catflap.app
rm -f build/Catflap.zip build/Catflap.zip.sha256
ditto -c -k --keepParent build/Catflap.app build/Catflap.zip
(cd build && shasum -a 256 Catflap.zip >Catflap.zip.sha256)

gh release create "$tag" build/Catflap.zip build/Catflap.zip.sha256 \
	--target "$commit" --title "Catflap $version" --notes "$notes"
echo "released $tag at $commit"
echo "sha256 $(cut -d' ' -f1 build/Catflap.zip.sha256)"
