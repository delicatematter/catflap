#!/bin/sh
# Usage: scripts/release.sh [--draft] <version>   (for example 0.1.0)
# Builds Catflap.app with that version, zips it as build/Catflap.zip, and
# creates the GitHub release v<version> with the zip, its SHA-256 file and the
# source of the GPL software inside, Catflap-source.tar.
# With --draft nobody else sees the release until you publish it. A published
# release cannot change.
# Refuses a dirty tree, a commit that is not on origin/main, or files that hold
# the name of the account that built them.
set -eu
cd "$(dirname "$0")/.."

draft=
[ "${1:-}" = --draft ] && draft=--draft && shift
[ $# -eq 1 ] || { echo "usage: scripts/release.sh [--draft] <version>" >&2; exit 2; }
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

scripts/source.sh
[ -z "$(git status --porcelain licenses)" ] || { echo "licenses/ is out of date: commit what scripts/source.sh changed" >&2; exit 1; }
CATFLAP_VERSION=$version scripts/build.sh
codesign --verify --strict --deep build/Catflap.app
rm -f build/Catflap.zip build/Catflap.zip.sha256
ditto -c -k --keepParent build/Catflap.app build/Catflap.zip
(cd build && shasum -a 256 Catflap.zip >Catflap.zip.sha256)
scripts/artifact-check.sh

gh release create "$tag" build/Catflap.zip build/Catflap.zip.sha256 build/Catflap-source.tar \
	--target "$commit" --title "Catflap $version" --notes "$notes" ${draft:+"$draft"}
if [ -n "$draft" ]; then
	echo "drafted $tag at $commit; publish it with: gh release edit $tag --draft=false"
else
	echo "released $tag at $commit"
fi
echo "sha256 $(cut -d' ' -f1 build/Catflap.zip.sha256)"
