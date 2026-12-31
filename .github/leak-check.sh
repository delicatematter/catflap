#!/bin/bash
# Refuses an email address, a home folder, a private network address or a secret in what GitHub
# shows. It says which and where, never the text: a run's log is as public.
#   leak-check.sh text <name>            reads stdin; <name> is what the message calls it
#   leak-check.sh commits <rev-list arguments>  their messages, people and added lines
#   leak-check.sh pull-request           the one that started this run
#   leak-check.sh files                  the tracked files
set -euo pipefail
export LC_ALL=C
failed=0
in_file=false
# Not ours to change, or it spells what this check refuses: other projects' code and texts, the
# ranges the relay refuses, and the test's samples.
skipped=(':!relay/third_party' ':!relay/go.sum' ':!licenses' ':!relay/deny' ':!.github/leak-check-test.sh')
# What a file may hold: the guest's own network, and the addresses its probes dial.
guest='s#(^|[^0-9.])(192\.168\.127\.[0-9]{1,3}|10\.0\.0\.1|100\.100\.100\.100|169\.254\.169\.254)($|[^0-9])#\1range\3#g
s#(^|[^0-9a-z:])fe80::1($|[^0-9a-f:])#\1range\2#g'

octet='(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])'
v4="(10\\.$octet|192\\.168|172\\.(1[6-9]|2[0-9]|3[01])|100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])|169\\.254)\\.$octet\\.$octet"
secret='-----BEGIN ([A-Z]+ )*PRIVATE KEY|AGE-SECRET-KEY-1[0-9A-Z]{50}|gh[pousr]_[A-Za-z0-9]{30}|github_pat_[A-Za-z0-9_]{40}|sk-ant-[A-Za-z0-9_-]{30}|(AKIA|ASIA)[0-9A-Z]{16}|xox[abeoprs]-[A-Za-z0-9-]{20}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{20}'

# refuse <name> <what> <pattern> [<allowed>] < text
refuse() {
  local found code=0
  found=$(grep -aoiE -e "$3") || code=$?
  # 1 is no match; more is a grep that failed.
  [ "$code" -le 1 ] || exit "$code"
  [ -n "$found" ] || return 0
  code=0
  found=$(grep -aviE -e "${4:-^$}" <<<"$found") || code=$?
  [ "$code" -le 1 ] || exit "$code"
  [ -n "$found" ] || return 0
  failed=1
  echo "$1 holds $2" >&2
}

text() {
  local body
  body=$(cat)
  # A web link may have /Users/ in its path.
  refuse "$1" 'a home folder with a user name: write ~' \
    '/Users/+[a-z0-9][a-z0-9._-]*|(^|[^a-z0-9_./-]|file://)/home/[a-z0-9][a-z0-9._-]*|[a-z]:\\+Users\\+[a-z0-9._-]+' \
    '[/\](runner|shared|user|username|name|you|me|example)$' < <(sed -E 's#https?://[^[:space:]]*#link#g' <<<"$body")
  # A picture's double-size name and a systemd unit look like addresses.
  refuse "$1" 'an email address: use a noreply one, or example.com' \
    '[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}' \
    '^(noreply|no-reply|git)@|@users\.noreply\.github\.com$|[@.]example\.(com|org|net)$|\.(example|test|invalid|png|jpg|webp|svg|service)$|@(api\.github|pipelines\.actions)' <<<"$body"
  # The ranges themselves are public knowledge. They go first: a match would take the space that
  # the address after it needs.
  body=$(sed -E 's#(^|[^0-9.])(10\.0\.0\.0/8|172\.16\.0\.0/12|192\.168\.0\.0/16|100\.64\.0\.0/10|169\.254\.0\.0/16)#\1range#g
    s#(^|[^0-9a-z:])(fc00::/7|fd00::/8|fe80::/10)#\1range#g' <<<"$body")
  # Twice: one match takes the space that the next one needs.
  ! $in_file || body=$(sed -E -e "$guest" -e "$guest" <<<"$body")
  refuse "$1" 'a private network address: use 192.0.2.1 or 2001:db8::1' \
    "(^|[^0-9.])$v4(/[0-9]+)?([^0-9.]|\\.[^0-9]|\\.?$)|(^|[^0-9a-z:])(f[cd][0-9a-f]{2}|fe80):[0-9a-f:]*:[0-9a-f]*(/[0-9]+)?" <<<"$body"
  refuse "$1" 'a secret' "$secret" <<<"$body"
}

commits() {
  local sha shas message people added
  shas=$(git rev-list "$@")
  for sha in $shas; do
    message=$(git log -1 --format=%B "$sha")
    people=$(git log -1 --format='%an%n%ae%n%cn%n%ce' "$sha")
    # A line that a later commit removes stays readable. -m: a merge can add lines of its own.
    added=$(git show -m --format= --unified=0 --no-color --no-ext-diff --no-textconv "$sha" -- . "${skipped[@]}" |
      sed -n -e '/^+++ /d' -e 's/^+//p')
    text "the message of commit ${sha:0:9}" <<<"$message"
    text "the author or committer of commit ${sha:0:9}" <<<"$people"
    in_file=true
    text "a file in commit ${sha:0:9}" <<<"$added"
    in_file=false
  done
}

pull_request() {
  local found
  # perl, since the CI image has no jq. Not from `env:`, which the log prints.
  found=$(perl -MJSON::PP -CO -0777 -ne \
    'print map { ($_ // "") . "\n" } @{JSON::PP->new->decode($_)->{pull_request}}{qw(title body)}' "$GITHUB_EVENT_PATH")
  text "the pull request's title or body" <<<"$found"
}

# In batches: the bash of macOS crashes when one process reads them all.
files() {
  git ls-files -z -- . "${skipped[@]}" | xargs -0 -n 20 -P 4 "$0" batch || failed=1
}

batch() {
  local path
  in_file=true
  for path; do
    text "$path" < <(tr -d '\0' <"$path")
  done
}

case ${1:-} in
  text) text "$2" ;;
  commits) shift; commits "$@" ;;
  pull-request) pull_request ;;
  files) files ;;
  batch) shift; batch "$@" ;; # files runs this
  *) echo "usage: leak-check.sh text <name> | commits <range> | pull-request | files" >&2; exit 2 ;;
esac
exit $failed
