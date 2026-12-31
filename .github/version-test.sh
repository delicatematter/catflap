#!/bin/bash
# Tests version.sh against a throwaway repository whose main edits VERSION.
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/version.sh"
repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT
cd "$repo"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
git init -q -b main
commit() { git add -A && git commit -q --allow-empty -m "$1" && git rev-parse HEAD; }

commit "before VERSION" >/dev/null
echo 0.1.0 >VERSION
first=$(commit first)
second=$(commit second)
third=$(commit third)
chmod +x VERSION
same=$(commit "the mode changed, the value kept")
echo 0.2.0 >VERSION
minor=$(commit minor)
after_minor=$(commit "after minor")
echo 1.0.0 >VERSION
major=$(commit major)
git switch -q -c branch "$third"
echo 0.3.0 >VERSION
branch=$(commit branch)
git switch -q main
git merge -q -s ours --no-edit branch
merge=$(git rev-parse HEAD)

failed=0
expect() { # expect <name> <commit> <version>
  local got
  git switch -q --detach "$2"
  got=$("$script" main 2>&1) || got="failed: $got"
  if [ "$got" != "$3" ]; then echo "FAIL $1: want $3, got $got"; failed=1; fi
}
expect "the commit that sets it is X.Y.0" "$first" 0.1.0
expect "an unchanged version counts up" "$second" 0.1.1
expect "and up" "$third" 0.1.2
expect "a change of the file's mode resets nothing" "$same" 0.1.3
expect "a minor change is X.Y.0 at that commit" "$minor" 0.2.0
expect "and X.Y.1 at the next" "$after_minor" 0.2.1
expect "a major change is X.0.0 at that commit" "$major" 1.0.0
expect "a merge counts once, whatever it brings" "$merge" 1.0.1
expect "a commit off main says so, with its own X.Y.0" "$branch" 0.3.0+branch
git switch -q main
echo 1.0.2 >VERSION
git commit -q -am "a third number"
expect "a third number other than 0 is refused" HEAD "failed: version.sh: VERSION holds '1.0.2', not X.Y.0"
[ $failed = 0 ] && echo "version-test: ok"
exit $failed
