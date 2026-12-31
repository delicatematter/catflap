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
permissions:
  contents: read
jobs:
  a:
    if: \${{ $guard }}
    runs-on: catflap-linux
    steps:
      - uses: actions/checkout@0
        with:
          persist-credentials: false
      - run: make"

# passes <text> [<file name>]
passes() {
  rm -f "${dir:?}"/*
  printf '%s\n' "$1" >"$dir/${2:-w.yml}"
  "$here/check-runs-on.sh" "$dir" >/dev/null 2>&1
}
# refused <what> <text in good> <its replacement>
refused() {
  local bad=${good/"$2"/"$3"}
  [ "$bad" != "$good" ] || fail "changes nothing: $1"
  ! passes "$bad" || fail "passes: $1"
}

"$here/check-runs-on.sh" || fail 'refuses this repository'
passes "$good" || fail 'refuses a good workflow'
and="\${{ ($guard) && github.ref == 'refs/heads/main' }}"
anded=${good/"\${{ $guard }}"/"$and"}
passes "$anded" || fail 'refuses a guard with one more condition'
refused 'no guard' "    if: \${{ $guard }}
" ''
refused 'the guard in a comment' "if: \${{ $guard }}" "if: true # \${{ $guard }}"
refused 'a guard that something else opens' "\${{ $guard }}" "\${{ always() || $guard }}"
refused 'more that opens the guard' "\${{ $guard }}" "\${{ ($guard) && needs.a.outputs.b || true }}"
refused 'a parenthesis after the guard' "\${{ $guard }}" "\${{ ($guard) && always() }}"
refused 'more without parentheses around the guard' "\${{ $guard }}" "\${{ $guard && true }}"
refused 'a second expression after the guard' "\${{ $guard }}" "\${{ ($guard) && true }} \${{ true }}"
refused 'a guard that the next line opens' '    runs-on' '      || true
    runs-on'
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
refused 'no permissions' 'permissions:
  contents: read
' ''
refused 'a workflow that can write' 'contents: read' 'contents: write'
refused 'write-all' 'permissions:
  contents: read' 'permissions: write-all'
refused 'permissions on one line' 'permissions:
  contents: read' 'permissions: {contents: write}'
refused 'a quoted permission' 'contents: read' '"contents": write'
refused 'a quoted write' 'contents: read' 'contents: "write"'

# with <permission> [<job>]: a workflow that starts by hand, whose job has it
with() {
  local by_hand='  workflow_dispatch:' text=$good
  local job="  ${2:-a}:
    permissions:
      # a comment
      $1 # and another
"
  text=${text/'  pull_request:
  push:
    branches: [main]'/$by_hand}
  printf '%s' "${text/'  a:
'/$job}"
}
passes "$(with 'actions: read')" || fail 'refuses a job that reads'
job=$(with 'contents: write' release)
passes "$job" release.yml || fail 'refuses the release job'
! passes "$job" || fail 'passes: a release job in another workflow'
for right in id-token attestations; do
  passes "$(with "$right: write" attest)" release.yml || fail "refuses the attest job's $right"
  ! passes "$(with "$right: write" release)" release.yml || fail "passes: the release job with $right"
done
! passes "$(with 'contents: write' attest)" release.yml || fail 'passes: an attest job that writes contents'
! passes "$(with 'packages: write' release)" release.yml || fail 'passes: a release job that writes packages'
! passes "$(with 'contents: write' pack)" release.yml || fail 'passes: a pack job that writes'
! passes "$good" release.yml || fail 'passes: a release that a push starts'
[ $failed = 0 ] && echo 'check-runs-on-test: ok'
exit $failed
