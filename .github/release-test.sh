#!/bin/bash
# Tests release.sh, and the steps with which release.yml publishes, against a scratch repository,
# with stand-ins for the build, codesign, ditto, id and curl. Needs git, jq and perl.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GITHUB_API_URL=https://api.example.com GITHUB_REPOSITORY=o/r GITHUB_TOKEN=t
export GITHUB_OUTPUT="$tmp/output" CALLS="$tmp/calls" STATE="$tmp/state"
mkdir "$tmp/bin" "$STATE"

printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/codesign"
printf '#!/bin/sh\necho user\n' >"$tmp/bin/id"
cat >"$tmp/bin/ditto" <<'STUB'
#!/bin/sh
# A tar stands in for the zip: the check reads both the same way.
for last; do :; done
[ "${LEAK:-}" != zip ] || echo /Users/user/x >build/Catflap.app/late
tar -cf "$last" -C build Catflap.app
STUB
# GitHub's API: logs the calls that write, and keeps what they send.
cat >"$tmp/bin/curl" <<'STUB'
#!/bin/bash
method=GET url='' body='' upload=''
while [ $# -gt 0 ]; do
  case $1 in
    -X) method=$2; shift ;;
    -d) body=$2; [ "$method" != GET ] || method=POST; shift ;;
    -T) upload=$2; shift ;;
    -H | --retry) shift ;;
    https://*) url=$1 ;;
  esac
  shift
done
[ "$method" = GET ] || echo "$method ${url#https://*.example.com}" >>"$CALLS"
[ -z "$upload" ] || [ -f "$upload" ] || exit 26
case "$method ${url#https://*.example.com}" in
  "GET /repos/o/r") echo "{\"private\": $(cat "$STATE/private")}" ;;
  "GET /repos/o/r/actions/workflows/ci.yml/runs?"*"event=push"*"head_sha=$(cat "$STATE/green")&"*) echo '{"total_count": 1}' ;;
  "GET /repos/o/r/actions/"*) echo '{"total_count": 0}' ;;
  "POST /repos/o/r/releases") printf '%s' "$body" >"$STATE/release"; echo '{"id": 7, "upload_url": "https://uploads.example.com/7{?name}"}' ;;
  "POST /7?name=${BAD_UPLOAD:-none}") exit 22 ;;
  "PATCH "*) [ -z "${BAD_PUBLISH:-}" ] || exit 22; echo '{"html_url": "published"}' ;;
esac
STUB
chmod +x "$tmp"/bin/*
export PATH="$tmp/bin:$PATH"

git init -q --bare "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/work" 2>/dev/null
cd "$tmp/work"
git checkout -q -b main
mkdir scripts .github licenses
cp "$here/release.sh" "$here/version.sh" .github/
cp "$here/../scripts/artifact-check.sh" scripts/
cat >scripts/build.sh <<'STUB'
#!/bin/sh
app=build/Catflap.app/Contents
rm -rf build/Catflap.app build/root
mkdir -p "$app/MacOS" "$app/Resources/licenses" "$app/XPCServices/x.xpc/Contents/Resources" build/root
echo "$CATFLAP_VERSION" >build/version
# None is a leak: a license text, a longer name, and the same name in the Linux guest.
echo "/Users/user/upstream" >"$app/Resources/licenses/x.txt"
echo "by user, /Users/username/x, /home/user/x" >"$app/MacOS/catflap"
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
echo notice >licenses/NOTICE.txt
chmod +x scripts/*.sh
echo /build/ >.gitignore
echo 0.5.0 >VERSION

push() { git add -A && git commit -q --allow-empty -m "$1" && git push -q origin main; }
fail() { echo "FAIL: $1" >&2; cat "$tmp/out" >&2; exit 1; }
run() { : >"$CALLS"; : >"$GITHUB_OUTPUT"; .github/release.sh "$@" >"$tmp/out" 2>&1; }
# plan <dry run>, with the checked-out commit's checks green
plan() { git rev-parse HEAD >"$STATE/green"; DRY_RUN=$1 run plan; }
output() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT"; }
says() { grep -qF -- "$1" "$tmp/out" || fail "$2: does not say '$1'"; }
tagged() { [ "$(output tag)" = "$1" ] || fail "$2: gave '$(output tag)', not '$1'"; }
wrote_nothing() { [ ! -s "$CALLS" ] || fail "$1: wrote to GitHub"; }

# plan
export GITHUB_REF=refs/heads/main GITHUB_EVENT_NAME=schedule
push first
echo false >"$STATE/private"
plan false || fail "a first release"
tagged v0.5.0 "a first release"
GITHUB_EVENT_NAME=workflow_dispatch plan false || fail "a release by hand"
tagged v0.5.0 "a release by hand"
for start in push:main pull_request:main workflow_dispatch:side schedule:side; do
  ! GITHUB_EVENT_NAME=${start%:*} GITHUB_REF=refs/heads/${start#*:} plan true || fail "started by $start"
  says "a release starts only from main" "$start"
done

echo true >"$STATE/private"
plan false || fail "a private repository"
says "the repository is private" "a private repository"
tagged '' "a private repository"
plan true || fail "a dry run in a private repository"
tagged v0.5.0 "a dry run in a private repository"
echo false >"$STATE/private"

echo none >"$STATE/green"
DRY_RUN=false run plan || fail "checks not passed"
says "ci.yml has not passed" "checks not passed"
tagged '' "checks not passed"

git tag v0.5.0
plan false || fail "nothing new"
says "no commit since v0.5.0" "nothing new"
tagged '' "nothing new"

push second
plan false || fail "a second release"
tagged v0.5.1 "a second release"
says "- second" "a second release"
! grep -q -- "- first" "$tmp/out" || fail "the notes repeat what v0.5.0 had"

echo 0.4.0 >VERSION
push back
git tag v0.4.0 HEAD~1
! plan false || fail "a version that exists was planned"
says "v0.4.0 exists" "a version that exists"
git tag -d v0.4.0 >/dev/null
echo 0.6.0 >VERSION
push forward

git checkout -q -b side
git commit -q --allow-empty -m "off main"
! plan false || fail "a commit off main was planned"
says "is not on main" "a commit off main"
git checkout -q main

plan false || fail "the release to publish"
DRAFT=$(output draft)
[ "$(jq -r '[.tag_name, .name, .target_commitish, .draft] | join(" ")' <<<"$DRAFT")" = "v0.6.0 Catflap 0.6.0 $(git rev-parse HEAD) true" ] ||
  fail "plan: not a draft of this commit"
[ "$(jq -r .body <<<"$DRAFT")" = "$(printf '%s\n' '- forward' '- back' '- second')" ] || fail "plan: wrong notes"

# pack
run pack "$tmp/packed" || fail "pack"
[ "$(cat build/version)" = 0.6.0 ] || fail "pack: the build got another version"
[ "$(cd "$tmp/packed" && echo *)" = "Catflap-source.tar Catflap.zip Catflap.zip.sha256" ] || fail "pack: not the three files"
(cd "$tmp/packed" && shasum -a 256 -c Catflap.zip.sha256 >/dev/null) || fail "pack: wrong SHA-256"
wrote_nothing pack
SUMS=$(sed -n '/^sums<<END$/,/^END$/p' "$GITHUB_OUTPUT" | sed '1d;$d')
[ "$(wc -l <<<"$SUMS" | tr -d ' ')" = 3 ] || fail "pack: not three SHA-256"

! NOTICE=newer run pack "$tmp/refused" || fail "stale licenses were packed"
says "licenses/ is out of date" "stale licenses"
git checkout -q licenses
for leak in app name zip initrd initrd-owner source-owner; do
  ! LEAK=$leak run pack "$tmp/refused" || fail "leak '$leak' was packed"
  says "holds the account name user" "leak '$leak'"
done
[ ! -e "$tmp/refused" ] || fail "refused files were packed"

# The steps of release.yml, as they stand there.
step() {
  awk -v name="      - name: $1" '
    /^      - / { on = ($0 == name); script = 0 }
    on && script { sub(/^          /, ""); print }
    on && /^        run: \|$/ { script = 1 }' "$here/workflows/release.yml" >"$tmp/step"
  [ -s "$tmp/step" ] || { : >"$tmp/out"; fail "release.yml has no step '$1'"; }
  : >"$CALLS"
  bash --noprofile --norc -eo pipefail "$tmp/step" >"$tmp/out" 2>&1
}
export DRAFT SUMS RUNNER_TEMP="$tmp/runner" LC_ALL=C
mkdir "$RUNNER_TEMP" && mv "$tmp/packed" "$RUNNER_TEMP/release"

same='refuse files that pack did not build'
step "$same" || fail "the files of pack were refused"
echo x >"$RUNNER_TEMP/release/extra"
! step "$same" || fail "one more file passed"
rm "$RUNNER_TEMP/release/extra"
! SUMS=$(sed '1s/^./x/' <<<"$SUMS") step "$same" || fail "another SHA-256 passed"
! SUMS='' step "$same" || fail "no SHA-256 passed"

step publish || fail "publish"
[ "$(cat "$CALLS")" = "POST /repos/o/r/releases
POST /7?name=Catflap.zip
POST /7?name=Catflap.zip.sha256
POST /7?name=Catflap-source.tar
PATCH /repos/o/r/releases/7" ] || fail "publish: other calls: $(cat "$CALLS")"
[ "$(cat "$STATE/release")" = "$DRAFT" ] || fail "publish: another draft than planned"

! BAD_UPLOAD=Catflap-source.tar step publish || fail "a failed upload was published"
[ "$(tail -n 1 "$CALLS")" = "DELETE /repos/o/r/releases/7" ] || fail "a failed upload left its draft"
! BAD_PUBLISH=1 step publish || fail "a failed publish passed"
! grep -q DELETE "$CALLS" || fail "a release that may be public was deleted"

echo true >"$STATE/private"
! step publish || fail "published from a private repository"
wrote_nothing "a private repository"
echo "release-test: ok"
