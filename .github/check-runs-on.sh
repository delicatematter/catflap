#!/bin/bash
# Fails unless every workflow keeps strangers' code off this project's self-hosted runners
# (docs/architecture/ci.md):
# - it starts only on `pull_request`, `push`, `schedule` or `workflow_dispatch`;
# - every job skips a fork's pull request, with exactly the `if:` line below, or with that
#   condition in parentheses and more that must also hold;
# - every job runs on exactly `catflap-linux`, `catflap-macos` or `catflap-macos-gpu`;
# - nothing can write, but for the jobs `release` and `attest` of release.yml, each with only what
#   it needs, and release.yml starts only by its schedule or by hand;
# - no checkout leaves its token in .git/config, where every later step can read it.
#
# Line-based, not a YAML parser, so it fails closed: it takes one layout, with job names indented
# by two spaces and their keys by four, and refuses the rest.
#   check-runs-on.sh [<folder>]
set -euo pipefail
cd "${1:-$(dirname "$0")/workflows}"
shopt -s nullglob
files=(*.yml *.yaml)
[ ${#files[@]} -gt 0 ] || { echo "no workflows found"; exit 1; }

for file in "${files[@]}"; do
  awk -v file="$file" -v q="'" '
  function refuse(why) { printf "::error::%s:%d: %s\n", file, NR, why; bad = 1 }
  function end_step() { if (checkout) refuse("the checkout before this line lacks persist-credentials: false"); checkout = 0 }
  function end_job() {
    end_step()
    if (job == "") return
    if (!runner) refuse("job " job " has no runs-on with one of our labels")
    if (!guard) refuse("job " job " would run for a fork")
    job = ""; runner = 0; guard = 0
  }
  BEGIN {
    may["release.yml release contents"] = may["release.yml attest id-token"] = may["release.yml attest attestations"] = 1
    fork = "github.event_name != " q "pull_request" q " || github.event.pull_request.head.repo.full_name == github.repository"
    ours = "    if: ${{ " fork " }}"
    ours_and = "    if: ${{ (" fork ") && "
    # No | and no parenthesis, so nothing here can open the guard.
    more = "^[A-Za-z0-9_./ " q "=&-]+ }}$"
  }
  /^ *(#.*)?$/ { next }
  /\t/ && /^[ \t]*\t/ { refuse("a tab"); next }
  # YAML would join a deeper line to the condition.
  condition && /^     / { refuse("a condition of more than one line") }
  { condition = part == "jobs:" && /^    if:/ }
  # The lines of a permissions: block, which a line indented no deeper ends.
  rights && match($0, /^ +/) && RLENGTH > rights {
    if ($0 ~ /^ +[a-z-]+: (read|none)( *#.*)?$/) next
    key = $1; sub(/:$/, "", key)
    if (!((file " " job " " key) in may) || $0 !~ /^ +[a-z-]+: write( *#.*)?$/) refuse("a permission that is not allowed")
    next
  }
  { rights = 0 }
  /^(    )?permissions:/ {
    if ($0 !~ /^ *permissions:( \{\}| read-all)?( *#.*)?$/) refuse("write permissions the way ci.yml does")
    rights = /^ / ? 4 : 1
    if (rights == 1) seen["permissions"]++
  }
  /^[^ ]/ {
    end_job(); part = ""
    if ($0 == "on:" || $0 == "jobs:") { part = $0; seen[$0]++ }
    else if ($0 !~ /^(name|permissions|concurrency|env|defaults|run-name):/) refuse("write this key the way ci.yml does")
    next
  }
  part == "on:" && !/^    / {
    if ($0 !~ /^  (pull_request|push|schedule|workflow_dispatch):( *#.*)?$/) refuse("an event that is not allowed")
    if (file == "release.yml" && $0 ~ /^  (pull_request|push):/) refuse("a release starts only by its schedule or by hand")
    next
  }
  part == "jobs:" && !/^    / {
    end_job()
    if ($0 ~ /^  [A-Za-z0-9_-]+:$/) { job = $1; sub(/:$/, "", job) } else refuse("not a job name indented by two spaces")
    next
  }
  part == "jobs:" && /^    [^ ]/ {
    if ($0 ~ /^    runs-on: catflap-(linux|macos|macos-gpu)$/) runner = 1
    else if ($0 == ours) guard = 1
    else if (index($0, ours_and) == 1 && substr($0, length(ours_and) + 1) ~ more) guard = 1
    else if ($0 !~ /^    (name|needs|permissions|environment|concurrency|outputs|env|defaults|timeout-minutes|container|services|steps):/) refuse("a job key that is not allowed")
  }
  part == "jobs:" && (/^ *- / || /^    [^ ]/) { end_step() }
  /actions\/checkout@/ { checkout = 1 }
  /^          persist-credentials: false( *#.*)?$/ { checkout = 0 }
  END {
    end_job()
    if (seen["on:"] != 1 || seen["jobs:"] != 1) refuse("needs one on: and one jobs:, each alone on its line")
    if (seen["permissions"] != 1) refuse("needs one permissions: for all its jobs")
    exit bad
  }' "$file" || failed=1
done
exit "${failed:-0}"
