#!/bin/sh
# Tests the checks in release.sh against a scratch repo, with stand-ins for the
# build, codesign, ditto, id and gh. Runs anywhere with sh and git.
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
# A tar stands in for the zip: the check reads both the same way.
for last; do :; done
[ "${LEAK:-}" != zip ] || echo /Users/user/x >build/Catflap.app/late
tar -cf "$last" -C build Catflap.app
STUB
printf '#!/bin/sh\necho user\n' >"$tmp/bin/id"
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
cp "$src/release.sh" "$src/artifact-check.sh" scripts/
cat >scripts/build.sh <<'STUB'
#!/bin/sh
app=build/Catflap.app/Contents
rm -rf build/Catflap.app build/root
mkdir -p "$app/MacOS" "$app/Resources/licenses" "$app/XPCServices/x.xpc/Contents/Resources" build/root
echo "$CATFLAP_VERSION" >build/version
# Neither is a leak: a license text, and a longer name.
echo "/home/user/upstream" >"$app/Resources/licenses/x.txt"
echo "by user, /Users/username/x" >"$app/MacOS/catflap"
echo init >build/root/init
case ${LEAK:-} in
app) printf 'a\0/Users/user/src/x.swift\0b' >>"$app/MacOS/catflap" ;;
name) echo x >"$app/MacOS/user" ;;
initrd) echo /Users/user/x >build/root/init ;;
esac
. scripts/owned.sh
owned "$([ "${LEAK:-}" = initrd-owner ] && echo user || echo root)" build/initrd build root
# Compressed, as the real one: a leak in it does not show in the zip.
gzip -c build/initrd >"$app/XPCServices/x.xpc/Contents/Resources/initrd"
STUB
cat >scripts/source.sh <<'STUB'
#!/bin/sh
mkdir -p build licenses
echo "${NOTICE:-notice}" >licenses/NOTICE.txt
rm -rf build/Catflap-source && mkdir build/Catflap-source
cp licenses/NOTICE.txt build/Catflap-source/
. scripts/owned.sh
owned "$([ "${LEAK:-}" = source-owner ] && echo user || echo root)" build/Catflap-source.tar build Catflap-source
STUB
cat >scripts/owned.sh <<'STUB'
# owned <owner> <archive> <folder> <path in it>, with BSD or GNU tar.
owned() {
	if tar --version | grep -q GNU; then
		tar -cf "$2" --owner="$1:0" --group="$1:0" -C "$3" "$4"
	else
		tar -cf "$2" --uname "$1" --gname "$1" -C "$3" "$4"
	fi
}
STUB
mkdir licenses && echo notice >licenses/NOTICE.txt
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

# In a subshell: sh keeps a variable set before a function call.
(export NOTICE=newer; run 0.1.0) && fail "stale licenses were released"
grep -q "licenses/ is out of date" "$tmp/out" || fail "stale licenses: wrong refusal"
[ ! -s "$GH_LOG" ] || fail "stale licenses: gh called"
git checkout -q licenses

run 1.x && fail "bad version accepted"
run && fail "missing version accepted"

echo y >y && git add y && git commit -q -m "second" && git push -q origin main
run 0.1.0 || { cat "$tmp/out"; fail "clean main run failed"; }
grep -q "^release create v0.1.0 build/Catflap.zip build/Catflap.zip.sha256 build/Catflap-source.tar " "$GH_LOG" || fail "gh release create not called with all three files"
[ "$(cat build/version)" = 0.1.0 ] || fail "version not passed to the build"
grep -q "  Catflap.zip$" build/Catflap.zip.sha256 || fail "checksum file malformed"
grep -q -- "- second" "$GH_LOG" || fail "notes lack commit subjects"
grep -q -- "- first" "$GH_LOG" || fail "notes lack first subject"

git tag v0.1.0 && git push -q origin v0.1.0
echo z >z && git add z && git commit -q -m "third" && git push -q origin main
run 0.2.0 || fail "second release failed"
grep -q -- "- third" "$GH_LOG" || fail "notes lack new subject"
grep -q -- "- second" "$GH_LOG" && fail "notes repeat subjects before the previous tag"

echo w >w && git add w && git commit -q -m "fourth" && git push -q origin main
for leak in app name zip initrd initrd-owner source-owner; do
	(export LEAK=$leak; run 0.3.0) && fail "leak '$leak' was released"
	grep -q "holds the account name user" "$tmp/out" || { cat "$tmp/out"; fail "leak '$leak': wrong refusal"; }
	[ ! -s "$GH_LOG" ] || fail "leak '$leak': gh called"
done

run --draft 0.3.0 || { cat "$tmp/out"; fail "draft failed"; }
tail -n 1 "$GH_LOG" | grep -q -- "--draft$" || fail "not a draft"
run 0.3.0 || fail "release after a draft failed"
grep -q -- "--draft" "$GH_LOG" && fail "a plain release is a draft"
echo "release-test: ok"
