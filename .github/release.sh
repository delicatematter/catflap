#!/bin/bash
# Usage: release.sh plan | pack <folder>
# Prepares a release of the checked-out commit (docs/release.md). Needs main's full history and
# the tags. release.yml publishes it itself, so the job that can write runs no file of the repo.
#   plan   decides if there is something to release, and writes the draft that asks GitHub for it
#   pack   builds the release's files into the folder, on a Mac, and gives their SHA-256
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-} folder=${2:-}
api="${GITHUB_API_URL:-}/repos/${GITHUB_REPOSITORY:-}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() { echo "::error::$*"; exit 1; }
call() { curl -fsS -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" "$@"; }

commit=$(git rev-parse HEAD)
previous=$(git tag --list 'v[0-9]*' --sort=-version:refname | head -n 1)
range=${previous:+$previous..}$commit

notes() {
  # A squash merge's subject is its pull request's title and number.
  if [ -n "$previous" ]; then git log --first-parent --format='- %s' "$range"; else echo "First release"; fi
}

plan() {
  local version
  nothing() { echo "Nothing to release: $*"; exit 0; }
  case $GITHUB_EVENT_NAME:$GITHUB_REF in
    schedule:refs/heads/main | workflow_dispatch:refs/heads/main) ;;
    *) fail "a release starts only from main, by its schedule or by hand" ;;
  esac
  version=$(.github/version.sh)
  echo "Commit: $commit, version $version. Previous release: ${previous:-none}"

  if [ "$DRY_RUN" != true ]; then
    call "$api" >"$work/repository"
    [ "$(jq -r .private "$work/repository")" = false ] || nothing "the repository is private"
  fi
  [ -z "$previous" ] || git merge-base --is-ancestor "$previous" "$commit" || fail "$previous is not on main"
  [ "$(git rev-list --first-parent --count "$range")" -gt 0 ] || nothing "no commit since $previous"
  call "$api/actions/workflows/ci.yml/runs?branch=main&event=push&head_sha=$commit&status=success" >"$work/runs"
  [ "$(jq -r .total_count "$work/runs")" -gt 0 ] || nothing "ci.yml has not passed on $commit"
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "$commit is not on main"
  # GitHub would take a release for a tag that exists, whatever commit it names.
  [ -z "$(git tag --list "v$version")" ] || fail "v$version exists: VERSION went back"

  notes >"$work/notes"
  echo "tag=v$version" >>"$GITHUB_OUTPUT"
  # On one line, as an output must be.
  jq -cn --arg version "$version" --arg commit "$commit" --rawfile notes "$work/notes" \
    '{tag_name: "v\($version)", name: "Catflap \($version)", target_commitish: $commit, body: $notes, draft: true}' |
    sed 's/^/draft=/' >>"$GITHUB_OUTPUT"
  echo "Notes:"; cat "$work/notes"
}

pack() {
  local version
  version=$(.github/version.sh)
  scripts/source.sh
  [ -z "$(git status --porcelain licenses)" ] || fail "licenses/ is out of date: commit what scripts/source.sh changed"
  CATFLAP_VERSION=$version scripts/build.sh
  codesign --verify --strict --deep build/Catflap.app
  rm -f build/Catflap.zip build/Catflap.zip.sha256
  ditto -c -k --keepParent build/Catflap.app build/Catflap.zip
  (cd build && shasum -a 256 Catflap.zip >Catflap.zip.sha256)
  scripts/artifact-check.sh
  mkdir -p "$folder"
  mv build/Catflap.zip build/Catflap.zip.sha256 build/Catflap-source.tar "$folder/"
  cd "$folder"
  ls -l
  shasum -a 256 Catflap.zip Catflap.zip.sha256 Catflap-source.tar >"$work/sums"
  cat "$work/sums"
  { echo "sums<<END"; cat "$work/sums"; echo END; } >>"${GITHUB_OUTPUT:-/dev/null}"
}

case $mode:$# in
  plan:1 | pack:2) "$mode" ;;
  *) echo "usage: release.sh plan | pack <folder>" >&2; exit 2 ;;
esac
