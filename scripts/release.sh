#!/bin/sh
# Builds Catflap.app, signed ad hoc, and zips it as build/Catflap.zip, the
# file a GitHub release carries and install.sh downloads.
set -eu
cd "$(dirname "$0")/.."
scripts/build.sh
codesign --verify --strict --deep build/Catflap.app
rm -f build/Catflap.zip
ditto -c -k --keepParent build/Catflap.app build/Catflap.zip
echo "built build/Catflap.zip"
