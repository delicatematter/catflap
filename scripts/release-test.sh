#!/bin/sh
# Tests the checks in release.sh against a scratch repo, with stand-ins for the
# build, codesign, ditto and gh. Runs anywhere with sh and git.
set -eu
src=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

mkdir "$tmp/bin"
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/codesign"
cat >"$tmp/bin/ditto" <<'STUB'
#!/bin/sh
for last; do :; done
echo zip >"$last"
STUB
cat >"$tmp/bin/gh" <<'STUB'
#!/bin/sh
echo "$@" >>"$GH_LOG"
STUB
chmod +x "$tmp"/bin/*
export PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log"

git init -q --bare "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/work" 2>/dev/null
cd "$tmp/work"
git checkout -q -b main
mkdir scripts
cp "$src/release.sh" scripts/release.sh
cat >scripts/build.sh <<'STUB'
#!/bin/sh
mkdir -p build/Catflap.app
echo "$CATFLAP_VERSION" >build/version
STUB
chmod +x scripts/*.sh
printf '/build/\n' >.gitignore
git add -A && git commit -q -m "first"
git push -q origin main

fail() { echo "FAIL: $1" >&2; exit 1; }
run() { : >"$GH_LOG"; scripts/release.sh "$@" >"$tmp/out" 2>&1; }

echo dirty >>.gitignore
run 0.1.0 && fail "dirty tree was released"
grep -q uncommitted "$tmp/out" || fail "dirty tree: wrong refusal"
[ ! -s "$GH_LOG" ] || fail "dirty tree: gh called"
git checkout -q .gitignore

git checkout -q -b side
echo x >x && git add x && git commit -q -m "off main"
run 0.1.0 && fail "commit off main was released"
grep -q "not on origin/main" "$tmp/out" || fail "off main: wrong refusal"
[ ! -s "$GH_LOG" ] || fail "off main: gh called"
git checkout -q main

run 1.x && fail "bad version accepted"
run && fail "missing version accepted"

echo y >y && git add y && git commit -q -m "second" && git push -q origin main
run 0.1.0 || { cat "$tmp/out"; fail "clean main run failed"; }
grep -q "^release create v0.1.0 build/Catflap.zip build/Catflap.zip.sha256 " "$GH_LOG" || fail "gh release create not called with both files"
[ "$(cat build/version)" = 0.1.0 ] || fail "version not passed to the build"
grep -q "  Catflap.zip$" build/Catflap.zip.sha256 || fail "checksum file malformed"
grep -q -- "- second" "$GH_LOG" || fail "notes lack commit subjects"
grep -q -- "- first" "$GH_LOG" || fail "notes lack first subject"

git tag v0.1.0 && git push -q origin v0.1.0
echo z >z && git add z && git commit -q -m "third" && git push -q origin main
run 0.2.0 || fail "second release failed"
grep -q -- "- third" "$GH_LOG" || fail "notes lack new subject"
grep -q -- "- second" "$GH_LOG" && fail "notes repeat subjects before the previous tag"
echo "release-test: ok"
