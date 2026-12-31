#!/bin/bash
# Usage: version.sh [main ref, default origin/main]
# Prints the version of the checked-out commit (docs/release.md). On main's first-parent line:
# X.Y.N, where X.Y.0 is what VERSION holds and N counts the commits after the newest one that
# changed it. Off it (a branch): X.Y.0+branch, as its place among main's counts is not known.
# Needs main's full history in the checkout.
set -euo pipefail
main=${1:-origin/main}

fail() { echo "version.sh: $*" >&2; exit 1; }

[ "$(git rev-parse --is-shallow-repository)" = false ] || fail "a shallow clone cannot count (fetch-depth: 0)"

# What VERSION holds at <commit>; empty where there is none.
value() { git show "$1:VERSION" 2>/dev/null || true; }

head=$(git rev-parse HEAD)
own=$(value "$head")
[[ $own =~ ^[0-9]+\.[0-9]+\.0$ ]] || fail "VERSION holds '$own', not X.Y.0"

# Not grep -q: it would close the pipe early, and pipefail reads rev-list's SIGPIPE as no match.
if ! git rev-list --first-parent "$main" | grep -x "$head" >/dev/null; then
  echo "$own+branch"
  exit 0
fi

# The log also names a commit that changed only the file's mode; the value decides.
for commit in $(git log --first-parent --format=%H "$head" -- VERSION); do
  if [ "$(value "$commit")" != "$(value "$commit^")" ]; then
    echo "${own%.0}.$(git rev-list --first-parent --count "$commit..$head")"
    exit 0
  fi
done
fail "no commit on main sets VERSION"
