#!/bin/bash
# Tests check-runs-on.sh: ci.yml passes, and each way to let a stranger's code in fails.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
failed=0
fail() { echo "FAIL: $*"; failed=1; }

guard="github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository"
good="on:
  pull_request:
  push:
    branches: [main]
jobs:
  a:
    if: \${{ $guard }}
    runs-on: catflap-linux
    steps:
      - uses: actions/checkout@0
        with:
          persist-credentials: false
      - run: make"

passes() { printf '%s\n' "$1" >"$dir/w.yml"; "$here/check-runs-on.sh" "$dir" >/dev/null 2>&1; }
# refused <what> <text in good> <its replacement>
refused() {
  local bad=${good/"$2"/"$3"}
  [ "$bad" != "$good" ] || fail "changes nothing: $1"
  ! passes "$bad" || fail "passes: $1"
}

"$here/check-runs-on.sh" || fail 'refuses this repository'
passes "$good" || fail 'refuses a good workflow'
refused 'no guard' "    if: \${{ $guard }}
" ''
refused 'the guard in a comment' "if: \${{ $guard }}" "if: true # \${{ $guard }}"
refused 'a guard that something else opens' "\${{ $guard }}" "\${{ always() || $guard }}"
refused 'a hosted runner' catflap-linux ubuntu-latest
refused 'a list of runners' catflap-linux '[catflap-linux]'
refused 'a reusable workflow' 'runs-on: catflap-linux' 'uses: a/b/.github/workflows/c.yml@0'
refused 'a matrix' '    steps:' '    strategy:
      matrix: {}
    steps:'
refused 'pull_request_target' 'pull_request:' 'pull_request_target:'
refused 'issue_comment' 'push:' 'issue_comment:'
refused 'workflow_run' 'push:' 'workflow_run:'
refused 'events in a list' 'on:
  pull_request:' 'on: [pull_request, issue_comment]
x:'
refused 'a quoted key' 'jobs:' '"jobs":'
refused 'a space before the colon' 'jobs:' 'jobs :'
refused 'jobs on one line' 'jobs:' 'jobs: {b: {runs-on: ubuntu-latest}}'
refused 'a job indented by four' '  a:
' '    a:
'
refused 'a checkout that keeps its token' '          persist-credentials: false
' ''
refused 'a checkout setting in a comment' 'persist-credentials: false' '# persist-credentials: false'
[ $failed = 0 ] && echo 'check-runs-on-test: ok'
exit $failed
