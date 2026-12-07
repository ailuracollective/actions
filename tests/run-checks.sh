#!/usr/bin/env bash
# Local harness for the pull-request-validation checks.
#
# Every check runs against the `gh` and `jq` stubs in tests/stubs/, so the whole gate is exercised
# without a network, a token, or a GitHub runner. The jq stub is deliberately not validated against
# real jq: if it ever disagrees with the runner, that shows up as a failing test, not a silent pass.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
STUBS="$ROOT/tests/stubs"
chmod +x "$STUBS/gh" "$STUBS/jq" "$STUBS/curl" "$STUBS/rust-code-analysis-cli" 2>/dev/null
original_path=$PATH
export PATH="$STUBS:$PATH"

passed=0
failed=0

group() { printf '\n%s\n' "$1"; }

ok() {
  passed=$((passed + 1))
  printf '  ok    %s\n' "$1"
}

bad() {
  failed=$((failed + 1))
  printf '  FAIL  %s\n' "$1"
  printf '          expected: %s\n' "$2"
  printf '          actual:   %s\n' "$3"
}

assert_eq() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi
}

assert_contains() { # <label> <needle> <haystack>
  case $3 in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "output containing: $2" "$(printf '%s' "$3" | head -c 400)" ;;
  esac
}

assert_not_contains() { # <label> <needle> <haystack>
  case $3 in
    *"$2"*) bad "$1" "output NOT containing: $2" "$(printf '%s' "$3" | head -c 400)" ;;
    *) ok "$1" ;;
  esac
}

setup() {
  RESULTS_DIR=$(mktemp -d)/results
  RUNNER_TEMP=$(mktemp -d)
  export RESULTS_DIR RUNNER_TEMP
  export GITHUB_STEP_SUMMARY="$RUNNER_TEMP/summary.md"
  : > "$GITHUB_STEP_SUMMARY"
  export GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_ACTION=opened
  export GH_REPO=owner/repo GH_TOKEN=stub-token
  export INPUT_TITLE_MIN=15 INPUT_TITLE_MAX=72
  export INPUT_TYPE_LABELS='feat,fix,docs,refactor,chore,style,perf,test,build,ci,revert,breaking-change'
  export INPUT_TITLE_TYPES=''
  export INPUT_BRANCH_TYPES='feat,fix,chore,docs,style,refactor,perf,test,build,ci,revert'
  export INPUT_TEMPLATE_DIR='.github/PULL_REQUEST_TEMPLATE'
  export INPUT_DEFAULT_TEMPLATE='.github/PULL_REQUEST_TEMPLATE.md'
  export INPUT_APPROVED_LABEL='status:approved'
  export INPUT_LINKED_ISSUE_SOURCES='github'
  export INPUT_LINEAR_APPROVED_LABEL='approved'
  export INPUT_AUTO_LABEL_NAME='status:needs-review'
  export INPUT_SKIP_ACTORS=''
  export INPUT_ENABLE_AUTO_LABEL=true
  export INPUT_COMMENT_AUTHOR='AiluraKitty'
  export PR_TITLE='' PR_BODY='' PR_LABELS='[]' HEAD_REF='' AUTHOR_LOGIN='' BASE_SHA=base1234
  export PR_BASE_SHA=base1234 EVENT_SHA=eventsha
  export ISSUE_NUMBER=''
  unset GH_STUB_ISSUE_EDIT GH_STUB_ISSUE_API GH_STUB_ISSUE_LABELS GH_STUB_REPO_ROOT
  unset LINEAR_API_KEY LINEAR_STUB_RESPONSE LINEAR_STUB_HTTP LINEAR_STUB_CAPTURE
  # The status comment's variables are unset, not blanked, because the shared report must publish
  # nothing at all when a run does not declare them: a blank PRV_ACTION is a manifest defect and is
  # reported as one, and a test that wanted silence would be testing the wrong thing.
  unset PRV_ACTION PRV_PUBLISH_COMMENT PRV_COMMENT_AUTHOR PR_NUMBER
  unset GITHUB_RUN_ID GITHUB_REPOSITORY GITHUB_SERVER_URL
  unset GH_STUB_COMMENTS_DIR GH_STUB_COMMENT_API GH_STUB_COMMENT_CAPTURE GH_STUB_COMMENT_PER_PAGE
  unset GH_STUB_LOGIN GH_STUB_LOGIN_API
  unset RCA_STUB_FAIL RCA_STUB_ERROR RCA_STUB_EXIT RCA_STUB_NO_OUTPUT RCA_STUB_FILES RCA_STUB_FILE_PREFIX
  unset RCA_STUB_COGNITIVE RCA_STUB_CYCLOMATIC RCA_STUB_SLOC RCA_STUB_MI RCA_STUB_EXTRA_JSON RCA_STUB_STDOUT
  export INPUT_PATHS='crates'
  export INPUT_EXCLUDES='**/target/**'
  export INPUT_COGNITIVE_THRESHOLD='150'
  export INPUT_CYCLOMATIC_THRESHOLD='200'
  export INPUT_SLOC_THRESHOLD='900'
  export INPUT_MAINTAINABILITY_THRESHOLD='-40'
  export INPUT_OUTPUT_DIR='target/rust-code-analysis'
  export INPUT_THRESHOLDS=''
  export INPUT_ENABLE_CACHE='true'
  unset CACHE_HIT CACHE_DIR
}

# A canned Linear GraphQL response for the given label names.
stub_linear() { # <label...>
  local file="$RUNNER_TEMP/linear.json"
  local labels='[]'
  local first=yes
  for label in "$@"; do
    if [ "$first" = yes ]; then labels="{\"name\":\"$label\"}"; first=no
    else labels="$labels,{\"name\":\"$label\"}"; fi
  done
  [ "$first" = yes ] || labels="[$labels]"
  printf '{"data":{"issue":{"identifier":"ENG-123","state":{"name":"In Progress"},"labels":{"nodes":%s}}}}' "$labels" > "$file"
  export LINEAR_STUB_RESPONSE="$file"
}

status_of() { # <check>
  if [ -f "$RESULTS_DIR/$1.status" ]; then cat "$RESULTS_DIR/$1.status"; else printf 'none'; fi
}

run_check() { # <check> — echoes combined output, returns the script's exit code
  # Check scripts live in the directory of the action that owns them, so a check name alone is not a
  # path. Resolved by search rather than a hardcoded map, so a new action registers a check just by
  # dropping a file in its own directory.
  local name=$1 path
  path=$(find "$ROOT" -name "$name.sh" -not -path '*/.git/*' -not -path '*/.atl/*' -not -path "$ROOT/odd/*" -print -quit)
  if [ -z "$path" ] && [ -f "$ROOT/$name/analysis.sh" ]; then
    path="$ROOT/$name/analysis.sh"
  fi
  if [ -z "$path" ]; then
    printf 'no script named %s.sh exists anywhere in the repository\n' "$name"
    return 127
  fi
  "$path" 2>&1
}

# The report is shared by every action and takes its check list from the environment, so the harness
# does the same: each action's own list, exactly as its manifest declares it.
report_for() { # <PRV_CHECKS> <PRV_LABELS> [PRV_TITLE] [PRV_NOTE]
  env RESULTS_DIR="$RESULTS_DIR" GITHUB_STEP_SUMMARY="$GITHUB_STEP_SUMMARY" \
    GITHUB_EVENT_NAME="$GITHUB_EVENT_NAME" \
    PRV_CHECKS="$1" PRV_LABELS="$2" PRV_TITLE="${3:-Validation}" PRV_NOTE="${4:-}" \
    bash "$ROOT/lib/report.sh" 2>&1
}

PRV_CHECK_LIST='linked-issue|type-label|pr-title-length|pr-title-conventional|pr-body-structure'
PRV_LABEL_LIST='Linked issue|Type label|Title length|Title is conventional|Body structure'
BRV_CHECK_LIST='branch-name'
BRV_LABEL_LIST='Branch name'

# The advisory the branch manifest passes, so the assertion covers what a consumer actually reads.
# shellcheck disable=SC2016  # backticks are literal text in the message, not a subshell
BRANCH_NOTE='This check runs on `opened` only. GitHub cannot rename a branch an open pull request points at, so `head.ref` is fixed for the life of the pull request.'

# A stubbed repository whose template directory holds a per-type template.
stub_repo() { # <type> <filename>  <body>
  local root
  root=$(mktemp -d)
  mkdir -p "$root/$INPUT_TEMPLATE_DIR"
  printf '%s\n' "$3" > "$root/$INPUT_TEMPLATE_DIR/$1.md"
  export GH_STUB_REPO_ROOT="$root"
}

DEFAULT_TEMPLATE_BODY='## Summary

Explain the change.

## Testing

Explain how it was tested.'

# ----------------------------------------------------------------------------------------------
# The sticky status comment, which the shared report publishes on top of the job summary.
#
# The store is a directory of files the `gh` stub serves, one file per comment, so a test can seed a
# comment with `printf`, count them without a JSON parser, and diff a body to prove it was rewritten
# rather than added. The calls log is what proves create-versus-update: a second comment and an
# update look identical on a pull request that already had one.
# ----------------------------------------------------------------------------------------------
comment_store() { printf '%s/comments' "$RUNNER_TEMP"; }

stub_comment() { # <id> <body>
  mkdir -p "$(comment_store)"
  printf '%s' "$2" > "$(comment_store)/$1.body"
}

# A comment exactly as an earlier run of an action would have left it.
stub_status_comment() { # <id> <action> <run_id> <body>
  stub_comment "$1" "$(printf '<!-- ailuracollective-actions:status action=%s run=%s -->\n\n%s' "$2" "$3" "$4")"
}

comment_body() { cat "$(comment_store)/$1.body" 2>/dev/null || true; }

# The ids in the store, newest first: GitHub hands out increasing ids, so that is the order the
# comments were created in, and the newest status comment for a key is the one a later run updates.
comment_ids() {
  local f
  for f in "$(comment_store)"/*.body; do
    [ -e "$f" ] || continue
    printf '%s\n' "${f##*/}"
  done | sed 's/\.body$//' | sort -rn
}

comment_count() { comment_ids | grep -c . || true; }
comment_calls() { cat "$GH_STUB_COMMENT_CAPTURE" 2>/dev/null || true; }

# The calls log spans every run since setup_comment, so a test that seeds the pull request with an
# earlier run has to forget those calls before asserting what the run under test did.
forget_comment_calls() { : > "$GH_STUB_COMMENT_CAPTURE"; }

# The pull request's own comment, in the body the report rendered: the newest status comment for
# `pull-request`, which is what a reader of the pull request is looking at, and which is the one the
# next run would go on to update.
our_comment() {
  local id
  for id in $(comment_ids); do
    case $(comment_body "$id") in
      *"action=$1 run="*) printf '%s' "$id"; return 0 ;;
    esac
  done
}

# One pull_request run of the shared report, with everything its manifest passes plus the runner
# defaults a status comment reads. Overrides come last, so a test can replace any default here — the
# event, the run id, or `PRV_ACTION=` to publish nothing at all.
pr_comment_run() { # [VAR=value...]
  env RESULTS_DIR="$RESULTS_DIR" GITHUB_STEP_SUMMARY="$GITHUB_STEP_SUMMARY" \
    GITHUB_EVENT_NAME=pull_request GITHUB_RUN_ID=1700000000 \
    GITHUB_REPOSITORY=owner/repo GITHUB_SERVER_URL=https://github.com \
    PRV_ACTION=pull-request PRV_COMMENT_AUTHOR=AiluraKitty PR_NUMBER=12 \
    PRV_CHECKS="$PRV_CHECK_LIST" PRV_LABELS="$PRV_LABEL_LIST" PRV_TITLE='Pull request policy' \
    "$@" bash "$ROOT/lib/report.sh" 2>&1
}

# Every assertion about a comment needs the store, and a run that finds no comment creates one, so
# the two are set up together rather than in each test.
setup_comment() { # [VAR=value...]
  GH_STUB_COMMENTS_DIR=$(comment_store)
  export GH_STUB_COMMENTS_DIR
  export GH_STUB_COMMENT_CAPTURE="$RUNNER_TEMP/comment-calls"
  export HEAD_REF='janedoe/feat/parser-fallback' AUTHOR_LOGIN='janedoe'
  run_check branch-name >/dev/null
  : > "$GH_STUB_COMMENT_CAPTURE"
}

# The PR policy's five verdicts for a pull request that satisfies all of them, so a comment test can
# assert on a table with content rather than on an empty one.
setup_compliant_pr() {
  setup
  export HEAD_REF='janedoe/feat/parser-fallback' AUTHOR_LOGIN='janedoe'
  export PR_TITLE='feat: add the parser fallback'
  export PR_BODY=$'## Summary\n\nAdded the parser fallback.\n\n## Testing\n\nRan the suite.\n\nCloses #12'
  export PR_LABELS='[{"name":"feat"}]'
  stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
  export GH_STUB_ISSUE_LABELS='status:approved'
  for check in linked-issue type-label pr-title-length pr-title-conventional pr-body-structure; do
    run_check "$check" >/dev/null
  done
}

# ===============================================================================================
group 'branch-name'
# ===============================================================================================
setup; export HEAD_REF='janedoe/feat/parser-fallback' AUTHOR_LOGIN='JaneDoe'
out=$(run_check branch-name)
assert_eq 'accepts <author>/<type>/<description>' pass "$(status_of branch-name)"
assert_eq 'exits 0 so report.sh alone fails the job' 0 "$?"

setup; export HEAD_REF='feat/parser-fallback' AUTHOR_LOGIN='janedoe'
out=$(run_check branch-name)
assert_eq 'rejects a branch with no author segment' fail "$(status_of branch-name)"
assert_contains 'names the expected shape' 'janedoe/feat/parser-fallback' "$out"

setup; export HEAD_REF='bob/feat/parser-fallback' AUTHOR_LOGIN='janedoe'
out=$(run_check branch-name)
assert_eq 'rejects a branch owned by someone else' fail "$(status_of branch-name)"
assert_contains 'names the PR author' 'pull request author' "$out"

setup; export HEAD_REF='janedoe/breaking-change/x' AUTHOR_LOGIN='janedoe'
run_check branch-name >/dev/null
assert_eq 'breaking-change is NOT an accepted branch type' fail "$(status_of branch-name)"

setup; export HEAD_REF='janedoe/feat/x' AUTHOR_LOGIN='janedoe' GITHUB_EVENT_ACTION=synchronize
run_check branch-name >/dev/null
assert_eq 'skips on anything but opened' skip "$(status_of branch-name)"

# ===============================================================================================
group 'linked-issue'
# ===============================================================================================
setup; export PR_BODY='Closes #12'
export GH_STUB_ISSUE_LABELS='status:approved'
run_check linked-issue >/dev/null
assert_eq 'accepts a Closes #N pointing at an approved issue' pass "$(status_of linked-issue)"

setup; export PR_BODY='Fixes #12'; export GH_STUB_ISSUE_LABELS='status:approved'
run_check linked-issue >/dev/null
assert_eq 'accepts Fixes as a closing keyword' pass "$(status_of linked-issue)"

setup; export PR_BODY='Some description with no reference.'
run_check linked-issue >/dev/null
assert_eq 'rejects a body with no closing keyword' fail "$(status_of linked-issue)"

setup; export PR_BODY='Refs #12'
out=$(run_check linked-issue)
assert_eq 'rejects a bare Refs #N' fail "$(status_of linked-issue)"
assert_contains "says 'Refs' never closes" 'never closes' "$out"

setup; export PR_BODY='Closes #12'; export GH_STUB_ISSUE_LABELS='bug,status:needs-review'
run_check linked-issue >/dev/null
assert_eq 'rejects an unapproved linked issue' fail "$(status_of linked-issue)"

setup; export PR_BODY='Closes #12'; export GH_STUB_ISSUE_API=missing
run_check linked-issue >/dev/null
assert_eq 'rejects a linked issue that cannot be read' fail "$(status_of linked-issue)"

setup; export PR_BODY='Closes #12'; export GITHUB_EVENT_NAME=issues
run_check linked-issue >/dev/null
assert_eq 'skips on the issues stream' skip "$(status_of linked-issue)"

# -----------------------------------------------------------------------------------------------
group 'linked-issue: Linear'
# -----------------------------------------------------------------------------------------------
# `linear` is absent from the default `linked-issue-sources`, so a Linear reference must be refused
# with an explanation rather than silently accepted or misread as a GitHub issue.
setup; export PR_BODY='Closes ENG-123'
out=$(run_check linked-issue)
assert_eq 'refuses a Linear reference when linear is not enabled' fail "$(status_of linked-issue)"
assert_contains 'names the input to change' 'linked-issue-sources' "$out"

setup; export PR_BODY='Closes #12'; export INPUT_LINKED_ISSUE_SOURCES='linear'
out=$(run_check linked-issue)
assert_eq 'refuses a GitHub reference when github is not enabled' fail "$(status_of linked-issue)"
assert_contains 'names the input to change' 'linked-issue-sources' "$out"

setup; export PR_BODY='Closes ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
out=$(run_check linked-issue)
assert_eq 'an absent key is a configuration defect, not a skip' fail "$(status_of linked-issue)"
assert_contains 'names the missing secret' 'LINEAR_API_KEY' "$out"
assert_contains 'explains the fork case' 'fork' "$out"
assert_contains 'tells the caller how to pass it' 'env:' "$out"

setup; export PR_BODY='Closes ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub LINEAR_STUB_CAPTURE="$RUNNER_TEMP/payload.json"
stub_linear approved
out=$(run_check linked-issue)
assert_eq 'accepts a Linear issue carrying the approved label' pass "$(status_of linked-issue)"

# The identifier comes from a pull request body, so it must travel as a GraphQL variable and never be
# spliced into the query text. Inlined, a body could inject query syntax.
payload=$(cat "$RUNNER_TEMP/payload.json" 2>/dev/null || true)
assert_contains 'the identifier travels as a GraphQL variable' '"id":"ENG-123"' "$payload"
assert_not_contains 'the query text carries no interpolated identifier' 'issue(id: \"ENG-123\")' "$payload"
assert_contains 'the query declares the variable' 'String!' "$payload"

setup; export PR_BODY='Closes ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub
stub_linear bug needs-triage
out=$(run_check linked-issue)
assert_eq 'rejects a Linear issue without the approved label' fail "$(status_of linked-issue)"
assert_contains 'lists the labels it does carry' 'bug,needs-triage' "$out"

setup; export PR_BODY='Closes ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub
stub_linear Approved
run_check linked-issue >/dev/null
assert_eq 'matches the Linear label case-insensitively' pass "$(status_of linked-issue)"

setup; export PR_BODY='Closes ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub
out=$(run_check linked-issue)
assert_eq 'rejects a Linear issue that does not exist' fail "$(status_of linked-issue)"
assert_contains 'blames the identifier or the key access' 'may not exist' "$out"

setup; export PR_BODY='Closes ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub LINEAR_STUB_HTTP=401
out=$(run_check linked-issue)
assert_eq 'an HTTP 401 is a configuration defect' fail "$(status_of linked-issue)"
assert_contains 'blames the key' 'LINEAR_API_KEY is invalid' "$out"

setup; export PR_BODY='Closes ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub LINEAR_STUB_HTTP=000
out=$(run_check linked-issue)
assert_eq 'an unreachable Linear is a failure' fail "$(status_of linked-issue)"
assert_contains 'names the host' 'api.linear.app' "$out"

setup; export PR_BODY='Closes ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub INPUT_LINEAR_APPROVED_LABEL='ready-for-dev'
stub_linear 'ready-for-dev'
run_check linked-issue >/dev/null
assert_eq 'honours a custom linear-approved-label' pass "$(status_of linked-issue)"

# `Refs` must not satisfy the gate for Linear either, or the keyword is meaningless in that world.
setup; export PR_BODY='Refs ENG-123' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub
out=$(run_check linked-issue)
assert_eq 'rejects a bare Refs for Linear too' fail "$(status_of linked-issue)"
assert_contains 'explains that Refs never closes' 'never closes' "$out"

setup; export PR_BODY=$'Closes #12\n\nAlso see ENG-9' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export GH_STUB_ISSUE_LABELS='status:approved'
run_check linked-issue >/dev/null
assert_eq 'resolves the first closing reference' pass "$(status_of linked-issue)"

setup; export PR_BODY=$'Closes ENG-9\n\nAlso see #12' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export LINEAR_API_KEY=lin_api_stub
out=$(run_check linked-issue)
assert_eq 'honours reference order across both sources' fail "$(status_of linked-issue)"
assert_contains 'and it was the Linear one' 'ENG-9' "$out"

setup; export PR_BODY='Closes #12' INPUT_LINKED_ISSUE_SOURCES='github,linear'
export GH_STUB_ISSUE_LABELS='status:approved'
run_check linked-issue >/dev/null
assert_eq 'enabling Linear does not change GitHub issue handling' pass "$(status_of linked-issue)"

# ===============================================================================================
group 'type-label'
# ===============================================================================================
setup; export PR_LABELS='[{"name":"feat"}]'
run_check type-label >/dev/null
assert_eq 'accepts exactly one type label' pass "$(status_of type-label)"

setup; export PR_LABELS='[{"name":"FEAT"}]'
run_check type-label >/dev/null
assert_eq 'matches case-insensitively, as GitHub label names require' pass "$(status_of type-label)"

setup; export PR_LABELS='[{"name":"status:approved"},{"name":"feat"}]'
run_check type-label >/dev/null
assert_eq 'ignores labels outside the type set' pass "$(status_of type-label)"

setup; export PR_LABELS='[{"name":"status:approved"}]'
run_check type-label >/dev/null
assert_eq 'rejects zero type labels' fail "$(status_of type-label)"

setup; export PR_LABELS='[{"name":"feat"},{"name":"fix"}]'
run_check type-label >/dev/null
assert_eq 'rejects more than one type label' fail "$(status_of type-label)"
assert_contains 'names both offending labels' 'feat, fix' "$(cat "$RESULTS_DIR/type-label.msg")"

# ===============================================================================================
group 'pr-title-length'
# ===============================================================================================
setup; export PR_TITLE='feat: add x-counter directive'
run_check pr-title-length >/dev/null
assert_eq 'accepts a title inside the window' pass "$(status_of pr-title-length)"

setup; export PR_TITLE='fix: x'
run_check pr-title-length >/dev/null
assert_eq 'rejects a title below the minimum' fail "$(status_of pr-title-length)"

setup; PR_TITLE=$(printf 'feat: %s' "$(printf 'x%.0s' $(seq 1 90))"); export PR_TITLE
run_check pr-title-length >/dev/null
assert_eq 'rejects a title above the maximum' fail "$(status_of pr-title-length)"

setup; export PR_TITLE='   '
run_check pr-title-length >/dev/null
assert_eq 'rejects a whitespace-only title' fail "$(status_of pr-title-length)"

# The whole point of `LC_ALL=C.UTF-8`: without it `wc -m` counts bytes and a 30-character
# Spanish title measures 38 and is wrongly rejected.
setup; export PR_TITLE='fix: corrección de acentos'
export INPUT_TITLE_MAX=30
out=$(run_check pr-title-length)
assert_eq 'counts characters, not bytes, for a non-ASCII title' pass "$(status_of pr-title-length)"

# ===============================================================================================
group 'pr-title-conventional'
# ===============================================================================================
setup; export PR_TITLE='feat: add x-counter directive'
run_check pr-title-conventional >/dev/null
assert_eq 'accepts a bare Conventional Commit' pass "$(status_of pr-title-conventional)"

setup; export PR_TITLE='refactor(core)!: split the parser module'
run_check pr-title-conventional >/dev/null
assert_eq 'accepts a scope and a breaking marker' pass "$(status_of pr-title-conventional)"

setup; export PR_TITLE='FEAT: shout at the parser'
run_check pr-title-conventional >/dev/null
assert_eq 'accepts an upper-case type' pass "$(status_of pr-title-conventional)"

# Without the newline guard this passes on its first line, because `.` does not match a newline in
# `grep -E` and `$` anchors per line.
setup; export PR_TITLE='feat: valid first line
feat: smuggled second line'
out=$(run_check pr-title-conventional)
assert_eq 'rejects a multi-line title' fail "$(status_of pr-title-conventional)"
assert_contains 'names the single-line rule' 'single line' "$out"

setup; export PR_TITLE='feat add the counter'
run_check pr-title-conventional >/dev/null
assert_eq 'rejects a missing colon' fail "$(status_of pr-title-conventional)"

setup; export PR_TITLE='feat( ): add the counter'
run_check pr-title-conventional >/dev/null
assert_eq 'rejects an empty scope' fail "$(status_of pr-title-conventional)"

setup; export PR_TITLE='nope: add the counter'
out=$(run_check pr-title-conventional)
assert_eq 'rejects an unknown type' fail "$(status_of pr-title-conventional)"
assert_contains 'hints at the real breaking type' "not 'breaking'" "$out"

setup; export PR_TITLE='feat:'
run_check pr-title-conventional >/dev/null
assert_eq 'rejects a type with no description' fail "$(status_of pr-title-conventional)"

# ===============================================================================================
group 'pr-body-structure'
# ===============================================================================================
# Every case sets PR_TITLE, because the template is resolved from the title's type, not from a label.
setup; export PR_TITLE='feat: add the counter'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
export PR_BODY=$'## Summary\n\nSomething.\n\n## Testing\n\nRan the suite.'
run_check pr-body-structure >/dev/null
assert_eq 'accepts a body carrying every declared section' pass "$(status_of pr-body-structure)"

setup; export PR_TITLE='feat: add the counter'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
export PR_BODY=$'## Summary\n\nSomething.'
out=$(run_check pr-body-structure)
assert_eq 'rejects a body missing a declared section' fail "$(status_of pr-body-structure)"
assert_contains 'names the missing section' 'testing' "$out"

setup; export PR_TITLE='feat: add the counter'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
export PR_BODY='Just a flat description with no headings.'
run_check pr-body-structure >/dev/null
assert_eq 'rejects a body with no headings at all' fail "$(status_of pr-body-structure)"

setup; export PR_TITLE='feat: add the counter'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
export PR_BODY=$'## Summary\n\n## Testing'
run_check pr-body-structure >/dev/null
assert_eq 'compares headings case-insensitively and ignoring blanks' pass "$(status_of pr-body-structure)"

setup; export PR_TITLE='feat: add the counter'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
export PR_BODY=$'## Summary\n\n## Testing\n\n## Changelog'
run_check pr-body-structure >/dev/null
assert_eq 'ignores sections the template does not declare' pass "$(status_of pr-body-structure)"

# Dedicated template wins; this is the rule that lets a new type need no registration anywhere.
setup; export PR_TITLE='fix: correct the accents'
stub_repo fix 'fix.md' '## Root cause

## Fix'
printf '%s\n' "$DEFAULT_TEMPLATE_BODY" > "$GH_STUB_REPO_ROOT/$INPUT_DEFAULT_TEMPLATE"
export PR_BODY=$'## Root cause\n\n## Fix'
run_check pr-body-structure >/dev/null
assert_eq 'prefers the dedicated template over the default' pass "$(status_of pr-body-structure)"

setup; export PR_TITLE='style: reindent the block'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
printf '%s\n' "$DEFAULT_TEMPLATE_BODY" > "$GH_STUB_REPO_ROOT/$INPUT_DEFAULT_TEMPLATE"
export PR_BODY=$'## Summary\n\n## Testing'
run_check pr-body-structure >/dev/null
assert_eq 'falls back to the default template for an unlisted type' pass "$(status_of pr-body-structure)"

# A scoped title names the same type, so it resolves the same template.
setup; export PR_TITLE='fix(core)!: correct the accents'
stub_repo fix 'fix.md' '## Root cause

## Fix'
export PR_BODY=$'## Root cause\n\n## Fix'
run_check pr-body-structure >/dev/null
assert_eq 'strips the scope and the breaking marker to find the type' pass "$(status_of pr-body-structure)"

# An upper-case type is matched case-insensitively, and the template is looked up lowercased.
setup; export PR_TITLE='FEAT: shout at the parser'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
export PR_BODY=$'## Summary\n\n## Testing'
run_check pr-body-structure >/dev/null
assert_eq 'resolves the template from an upper-case type' pass "$(status_of pr-body-structure)"

# Counts what is MISSING. It used to count what the template DECLARES.
setup; export PR_TITLE='feat: add the counter'
stub_repo feat 'feat.md' "$(printf '## Alpha\n\n## Beta\n\n## Gamma')"
export PR_BODY=$'## Alpha\n\n## Gamma'
run_check pr-body-structure >/dev/null
assert_contains 'counts the sections missing, not the sections declared' \
  'The body is missing 1 required section of 3' "$(cat "$RESULTS_DIR"/*)"

setup; export PR_TITLE='feat: add the counter'
stub_repo feat 'feat.md' 'no headings at all here'
out=$(run_check pr-body-structure)
assert_eq 'reports a template declaring no sections as a config defect' fail "$(status_of pr-body-structure)"
assert_contains 'blames the configuration, not the pull request' 'Nothing about this pull request is at fault' "$out"

setup; export PR_TITLE='feat: add the counter'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
GH_STUB_REPO_ROOT=$(mktemp -d); export GH_STUB_REPO_ROOT   # the template is simply absent now
out=$(run_check pr-body-structure)
assert_eq 'reports a missing template as a config defect' fail "$(status_of pr-body-structure)"
assert_contains 'names the missing template' 'type template not found' "$out"

# The template no longer depends on the labels, so a title the grammar check rejects is the only
# reason to skip. `pr-title-conventional` owns that failure; a pass here would claim a validation
# that never happened.
setup; export PR_TITLE='nope: add the counter'
run_check pr-body-structure >/dev/null
assert_eq 'skips, rather than passes, when the title names no allowed type' skip "$(status_of pr-body-structure)"
assert_contains 'says which check owns the failure' 'title-convention' "$(cat "$RESULTS_DIR/pr-body-structure.msg")"

setup; export PR_TITLE='no colon here'
run_check pr-body-structure >/dev/null
assert_eq 'skips when the title carries no type at all' skip "$(status_of pr-body-structure)"

# The whole reason `title-types` exists: the labels name a coarse family and the templates are named
# for the twelve Conventional Commit types. Both checks read their own set and both pass.
setup; export INPUT_TYPE_LABELS='type/feature,type/bug,type/task'
export INPUT_TITLE_TYPES='feat,fix,chore,docs,style,refactor,perf,test,build,ci,revert,breaking-change'
export PR_TITLE='fix: correct the accents'
export PR_LABELS='[{"name":"type/bug"}]'
stub_repo fix 'fix.md' '## Root cause

## Fix'
export PR_BODY=$'## Root cause\n\n## Fix'
run_check pr-body-structure >/dev/null
assert_eq 'resolves a bare template name from a prefixed type label' pass "$(status_of pr-body-structure)"
run_check type-label >/dev/null
assert_eq 'and the label check accepts the prefixed label' pass "$(status_of type-label)"

setup; export INPUT_TYPE_LABELS='type/feature,type/bug,type/task'
export INPUT_TITLE_TYPES='feat,fix,chore,docs,style,refactor,perf,test,build,ci,revert,breaking-change'
export PR_TITLE='fix: correct the accents'
export PR_LABELS='[{"name":"fix"}]'
out=$(run_check type-label)
assert_eq 'and a bare label is reported as no type label' fail "$(status_of type-label)"
assert_contains 'names the prefixed family it wants instead' 'type/bug' "$out"

# Falling back to `type-labels` is what keeps a consumer with one vocabulary working unchanged.
setup; export INPUT_TYPE_LABELS='feat,fix,docs'
unset INPUT_TITLE_TYPES
export PR_TITLE='docs: explain the parser'
stub_repo docs 'docs.md' '## Why

## What changed'
export PR_BODY=$'## Why\n\n## What changed'
run_check pr-body-structure >/dev/null
assert_eq 'falls back to type-labels when title-types is empty' pass "$(status_of pr-body-structure)"

# A configured type becomes a URL path segment. Without the guard, `../` in `title-types` would let a
# misconfigured input read any path in the consuming repository.
setup; export INPUT_TITLE_TYPES='feat,../../etc/passwd'
export PR_TITLE='../../etc/passwd: x'
out=$(run_check pr-body-structure)
assert_eq 'rejects a type that could escape the template directory' fail "$(status_of pr-body-structure)"
assert_contains 'blames the configuration, not the pull request' 'Nothing about this pull request is at fault' "$out"

setup; export GITHUB_EVENT_NAME=issues
run_check pr-body-structure >/dev/null
assert_eq 'skips on the issues stream' skip "$(status_of pr-body-structure)"

# ===============================================================================================
group 'auto-label'
# ===============================================================================================
setup; export GITHUB_EVENT_NAME=issues GITHUB_EVENT_ACTION=opened ISSUE_NUMBER=7
run_check auto-label >/dev/null
assert_eq 'labels a newly opened issue' pass "$(status_of auto-label)"

# `action == opened` also matches a pull request being opened, where `github.event.issue.number`
# does not exist. The gate is what stops the check from reading an empty context.
setup; export GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_ACTION=opened
run_check auto-label >/dev/null
assert_eq 'skips a pull_request opened event' skip "$(status_of auto-label)"

setup; export GITHUB_EVENT_NAME=issues GITHUB_EVENT_ACTION=labeled ISSUE_NUMBER=7
run_check auto-label >/dev/null
assert_eq 'skips an issues event that is not opened' skip "$(status_of auto-label)"

setup; export GITHUB_EVENT_NAME=issues GITHUB_EVENT_ACTION=opened ISSUE_NUMBER=7
export GH_STUB_ISSUE_EDIT=403
out=$(run_check auto-label)
assert_eq 'reports a refused token as a failure' fail "$(status_of auto-label)"
assert_contains 'names the missing grant' "issues: write" "$out"
assert_contains 'offers the opt-out' 'enable-auto-label' "$out"

setup; export GITHUB_EVENT_NAME=issues GITHUB_EVENT_ACTION=opened ISSUE_NUMBER=7
export GH_STUB_ISSUE_EDIT=fail
out=$(run_check auto-label)
assert_eq 'a label that does not exist is a skip, not a failure' skip "$(status_of auto-label)"
assert_contains 'warns rather than failing' 'warning::' "$out"

# ===============================================================================================
group 'skip-actors: the exemption list'
# ===============================================================================================
# The whole point: dependabot[bot] branches are `dependabot/npm_and_yarn/pkg-1.2.3`, which fails both
# the type regex and the ownership comparison. No configurable prefix can fix the second one, so the
# exemption is the mechanism.
setup; export HEAD_REF='dependabot/npm_and_yarn/pkg-1.2.3' AUTHOR_LOGIN='dependabot[bot]'
export INPUT_SKIP_ACTORS='dependabot[bot]'
run_check branch-name >/dev/null
assert_eq 'an exempt author skips instead of failing' skip "$(status_of branch-name)"
assert_contains 'the skip names the exempt actor' 'dependabot[bot]' "$(cat "$RESULTS_DIR/branch-name.msg")"

# A skip is not a pass: it counts as a non-failure, so a required status is still satisfied, but the
# summary must not claim the check validated anything.
setup; export HEAD_REF='dependabot/npm_and_yarn/pkg-1.2.3' AUTHOR_LOGIN='dependabot[bot]'
export INPUT_SKIP_ACTORS='dependabot[bot]'
run_check branch-name >/dev/null
report_for "$BRV_CHECK_LIST" "$BRV_LABEL_LIST" 'Branch validation' >/dev/null
assert_eq 'an exempt actor still satisfies a required status' 0 "$?"
assert_contains 'the summary calls it skipped, not passed' 'skipped' "$(cat "$GITHUB_STEP_SUMMARY")"
assert_not_contains 'and does not claim it was validated' '1 checks passed' "$(cat "$GITHUB_STEP_SUMMARY")"

# GitHub logins are case-insensitive, and so is this list.
setup; export HEAD_REF='dependabot/npm_and_yarn/pkg-1.2.3' AUTHOR_LOGIN='DependaBot[BOT]'
export INPUT_SKIP_ACTORS='dependabot[bot]'
run_check branch-name >/dev/null
assert_eq 'a differently cased login still matches' skip "$(status_of branch-name)"

setup; export HEAD_REF='dependabot/npm_and_yarn/pkg-1.2.3' AUTHOR_LOGIN='dependabot[bot]'
export INPUT_SKIP_ACTORS='DependaBot[BOT]'
run_check branch-name >/dev/null
assert_eq 'a differently cased list entry still matches' skip "$(status_of branch-name)"

# The substring trap. `bot` is a list entry a careless maintainer would write; it must not exempt
# `robotics-team`, and neither must `dependabot` exempt `dependabot-malicious-fork`.
setup; export HEAD_REF='robotics-team/feat/x' AUTHOR_LOGIN='robotics-team'
export INPUT_SKIP_ACTORS='bot'
run_check branch-name >/dev/null
assert_eq 'a list of bot does NOT exempt robotics-team' pass "$(status_of branch-name)"

setup; export HEAD_REF='dependabot-malicious-fork/feat/x' AUTHOR_LOGIN='dependabot-malicious-fork'
export INPUT_SKIP_ACTORS='dependabot'
run_check branch-name >/dev/null
assert_eq 'a list of dependabot does NOT exempt dependabot-malicious-fork' pass "$(status_of branch-name)"

# Whitespace around entries is tolerated; the entry itself is still whole-string.
setup; export HEAD_REF='dependabot/npm_and_yarn/pkg-1.2.3' AUTHOR_LOGIN='dependabot[bot]'
export INPUT_SKIP_ACTORS=' janedoe , dependabot[bot] , robotics-team '
run_check branch-name >/dev/null
assert_eq 'a padded multi-entry list matches only its own entry' skip "$(status_of branch-name)"

# The exemption is action-wide, so all five PR checks honour it, and each records the named skip.
setup; export AUTHOR_LOGIN='dependabot[bot]' INPUT_SKIP_ACTORS='dependabot[bot]'
export PR_TITLE='nope' PR_BODY='Refs #12' PR_LABELS='[]'
for check in linked-issue type-label pr-title-length pr-title-conventional pr-body-structure; do
  run_check "$check" >/dev/null
  assert_eq "the exempt actor skips $check" skip "$(status_of "$check")"
done
assert_contains 'each skip names the actor' 'dependabot[bot]' "$(cat "$RESULTS_DIR"/*.msg)"

# The regression guard: the default is empty, so an author nobody listed is validated exactly as
# before. Both directions are asserted, because "exempts nobody" must not become "exempts everyone".
setup; export HEAD_REF='robotics-team/feat/x' AUTHOR_LOGIN='robotics-team'
run_check branch-name >/dev/null
assert_eq 'an empty list exempts nobody' pass "$(status_of branch-name)"

setup; export HEAD_REF='wrong-shape' AUTHOR_LOGIN='janedoe' INPUT_SKIP_ACTORS='   ,  ,'
run_check branch-name >/dev/null
assert_eq 'a whitespace-only list exempts nobody either' fail "$(status_of branch-name)"

# The gate comes first: an exempt author on an event the check does not run is still the gate's skip,
# and neither skip can mask the other.
setup; export HEAD_REF='wrong-shape' AUTHOR_LOGIN='dependabot[bot]' INPUT_SKIP_ACTORS='dependabot[bot]'
export GITHUB_EVENT_ACTION=synchronize
out=$(run_check branch-name)
assert_eq 'the event gate is decided before the exemption' skip "$(status_of branch-name)"
assert_contains 'and the gate owns the message' 'Not applicable' "$(cat "$RESULTS_DIR/branch-name.msg")"

# ===============================================================================================
group 'report: aggregation'
# ===============================================================================================
# One bad pull request that breaks several checks at once. The behaviour the composite conversion
# exists for: a single check status must not cost the author one push per defect.
setup
export HEAD_REF='wrong-shape' AUTHOR_LOGIN='janedoe'
export PR_TITLE='nope' PR_BODY='Refs #12' PR_LABELS='[{"name":"feat"}]'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
for check in auto-label branch-name linked-issue type-label pr-title-length pr-title-conventional pr-body-structure; do
  run_check "$check" >/dev/null
done
for check in auto-label branch-name linked-issue type-label pr-title-length pr-title-conventional pr-body-structure; do
  if [ "$(status_of "$check")" = none ]; then
    bad "every check records a verdict ($check)" "a status" "none"
  else
    ok "every check records a verdict ($check)"
  fi
done
assert_eq 'branch-name failed' fail "$(status_of branch-name)"
assert_eq 'linked-issue failed' fail "$(status_of linked-issue)"
assert_eq 'type-label passed' pass "$(status_of type-label)"
assert_eq 'pr-title-length failed' fail "$(status_of pr-title-length)"
assert_eq 'pr-title-conventional failed' fail "$(status_of pr-title-conventional)"
assert_eq 'auto-label skipped on a pull_request event' skip "$(status_of auto-label)"

# The report is per action, so the PR policy sees only its own five checks and the branch validation
# action only its one. That separation is the point of the split, so it is asserted rather than assumed.
report_for "$PRV_CHECK_LIST" "$PRV_LABEL_LIST" 'Pull request policy' >/dev/null
code=$?
assert_eq 'the PR policy report fails the job' 1 "$code"
summary=$(cat "$GITHUB_STEP_SUMMARY")
assert_contains 'the summary is titled for the action' 'Pull request policy' "$summary"
assert_contains 'the summary names a failing check' 'Linked issue' "$summary"
assert_contains 'the summary renders a table' '| --- | --- | --- |' "$summary"
assert_contains 'the summary tells the author to fix everything at once' 'one push at a time' "$summary"
assert_not_contains 'the PR report omits the branch check' 'Branch name' "$summary"

setup
export HEAD_REF='wrong-shape' AUTHOR_LOGIN='janedoe'
run_check branch-name >/dev/null
report_for "$BRV_CHECK_LIST" "$BRV_LABEL_LIST" 'Branch validation' "$BRANCH_NOTE" >/dev/null
code=$?
assert_eq 'the branch validation report fails on its own single check' 1 "$code"
summary=$(cat "$GITHUB_STEP_SUMMARY")
assert_contains 'the branch summary is titled for the action' 'Branch validation' "$summary"
assert_contains 'the branch note explains the opened-only gate' 'opened' "$summary"
assert_not_contains 'the branch report does not list the PR checks' 'Linked issue' "$summary"

# A pull request that satisfies everything, to prove the gate can actually open.
setup
export HEAD_REF='janedoe/feat/parser-fallback' AUTHOR_LOGIN='janedoe'
export PR_TITLE='feat: add the parser fallback'
export PR_BODY=$'## Summary\n\nAdded the parser fallback.\n\n## Testing\n\nRan the suite.\n\nCloses #12'
export PR_LABELS='[{"name":"feat"}]'
stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
export GH_STUB_ISSUE_LABELS='status:approved'
# All seven, including auto-label: on a pull_request event it records `skip`, exactly as the action runs it.
for check in auto-label branch-name linked-issue type-label pr-title-length pr-title-conventional pr-body-structure; do
  run_check "$check" >/dev/null
done
report_for "$PRV_CHECK_LIST" "$PRV_LABEL_LIST" 'Pull request policy' >/dev/null
code=$?
assert_eq 'the PR policy report passes a compliant pull request' 0 "$code"
assert_contains 'the summary reports success' 'checks passed' "$(cat "$GITHUB_STEP_SUMMARY")"

# ===============================================================================================
group 'report: a check that records nothing'
# ===============================================================================================
setup
rm -f "$RESULTS_DIR"/*.status 2>/dev/null
out=$(report_for "$BRV_CHECK_LIST" "$BRV_LABEL_LIST" 'Branch validation')
code=$?
assert_eq 'the report fails when a check recorded no verdict' 1 "$code"
assert_contains 'and names it as a crash, not a pass' 'did not complete' "$out"
assert_contains 'the missing check is still listed' 'Branch name' "$(cat "$GITHUB_STEP_SUMMARY")"

# A report with no check list at all is a defect in the action, not a verdict about the pull request,
# and it must say so rather than reporting an empty, passing table.
setup; run_check branch-name >/dev/null
out=$(env RESULTS_DIR="$RESULTS_DIR" GITHUB_STEP_SUMMARY="$GITHUB_STEP_SUMMARY" bash "$ROOT/lib/report.sh" 2>&1)
code=$?
assert_eq 'a report with no check list exits non-zero' 1 "$code"
assert_contains 'and blames the action, not the pull request' 'Nothing about the pull request is at fault' "$out"

# An unwritable job summary is a silent failure of the one thing this action guarantees, so it says
# so and names the cause. This ran as a `[ -n … ] &&` guard for the life of the repository and wrote
# no summary on any real run, because the manifests blanked the variable.
setup; export HEAD_REF='janedoe/feat/parser-fallback' AUTHOR_LOGIN='JaneDoe'; run_check branch-name >/dev/null
out=$(env RESULTS_DIR="$RESULTS_DIR" GITHUB_STEP_SUMMARY='' \
  PRV_CHECKS="$BRV_CHECK_LIST" PRV_LABELS="$BRV_LABEL_LIST" PRV_TITLE='Branch validation' \
  bash "$ROOT/lib/report.sh" 2>&1)
code=$?
assert_eq 'a report with no summary path still renders' 0 "$code"
assert_contains 'it warns rather than dropping the summary quietly' 'No job summary was written' "$out"
assert_contains 'and names the mistake that causes it' 'GITHUB_STEP_SUMMARY' "$out"
assert_contains 'pointing at the manifest line to delete' 'remove any' "$out"
assert_contains 'while the table still reaches the step log' '| ✅ | Branch name |' "$out"

# A path that exists but cannot be appended to is the other half: the write fails, so the report
# must not have called itself done.
setup; export HEAD_REF='janedoe/feat/parser-fallback' AUTHOR_LOGIN='JaneDoe'; run_check branch-name >/dev/null
out=$(env RESULTS_DIR="$RESULTS_DIR" GITHUB_STEP_SUMMARY="$RUNNER_TEMP/no-such-dir/summary.md" \
  PRV_CHECKS="$BRV_CHECK_LIST" PRV_LABELS="$BRV_LABEL_LIST" PRV_TITLE='Branch validation' \
  bash "$ROOT/lib/report.sh" 2>&1)
code=$?
assert_eq 'a report with an unwritable summary path still renders' 0 "$code"
assert_contains 'it warns that the summary could not be written' 'could not be written' "$out"

# Parallel lists that do not line up would silently mislabel every row.
setup; run_check branch-name >/dev/null
out=$(report_for 'branch-name|type-label' 'Branch name')
code=$?
assert_eq 'mismatched check and label lists exit non-zero' 1 "$code"
assert_contains 'and say so explicitly' 'parallel' "$out"

# ===============================================================================================
group 'report: the sticky status comment'
# ===============================================================================================
# The job summary is only where somebody is looking while they are looking at the run. The same
# report is therefore published into the pull request conversation, once per action and edited in
# place on every later run. The cases below are the properties that make it a status board instead of
# one comment per push: it finds its own comment again, it never touches anyone else's, and a failure
# to comment never becomes a failure of the pull request.

# The first run of an action on a pull request finds no comment of its own, so it creates one.
setup_compliant_pr; setup_comment
out=$(pr_comment_run)
code=$?
assert_eq 'a first run posts a comment and passes the pull request' 0 "$code"
assert_eq 'and the pull request gains exactly one comment' 1 "$(comment_count)"
body=$(comment_body "$(our_comment pull-request)")
assert_eq 'whose first line is the marker that identifies this action' \
  '<!-- ailuracollective-actions:status action=pull-request run=1700000000 -->' "$(printf '%s' "$body" | head -n1)"
assert_contains 'and which carries every verdict' '| ✅ | Linked issue |' "$body"
assert_contains 'with the summary line a reader acts on' 'All 5 checks passed' "$body"
assert_contains 'and a link to the run it came from' \
  '[Workflow run](https://github.com/owner/repo/actions/runs/1700000000)' "$body"
assert_contains 'the run says what it published' 'Status comment posted on pull request #12.' "$out"

# The second run has to edit the first run's comment. A pull request that gains one comment per push is
# unreadable within a week, and the calls log is the only thing that tells the two apart.
setup_compliant_pr; setup_comment
pr_comment_run >/dev/null
forget_comment_calls
out=$(pr_comment_run GITHUB_RUN_ID=1700000001)
code=$?
assert_eq 'a second run still passes the pull request' 0 "$code"
assert_eq 'and adds no second comment' 1 "$(comment_count)"
assert_contains 'it updates the existing comment' 'PATCH' "$(comment_calls)"
assert_not_contains 'rather than posting another' 'POST' "$(comment_calls)"
assert_contains 'and the comment now names the run that wrote it' 'run=1700000001 -->' \
  "$(comment_body "$(our_comment pull-request)")"
assert_contains 'the run says what it published' 'Status comment updated on pull request #12.' "$out"

# A pull request with more comments than fit in one page of the API response still has to find its own
# comment: reading only the first page would post a copy on every run, which is the one thing the
# marker exists to prevent.
setup_compliant_pr; setup_comment
stub_comment 1 'Looks good to me.'
stub_comment 2 'Rebased onto main.'
stub_comment 3 'Unrelated review.'
pr_comment_run >/dev/null
assert_eq 'a pull request with several comments still gets one' 4 "$(comment_count)"
forget_comment_calls
out=$(pr_comment_run GITHUB_RUN_ID=1700000001 GH_STUB_COMMENT_PER_PAGE=1)
assert_eq 'and a later run adds none' 4 "$(comment_count)"
assert_contains 'because the lookup reads past the first page' 'PATCH' "$(comment_calls)"
assert_not_contains 'instead of posting a duplicate' 'POST' "$(comment_calls)"

# The marker names the action, so each action has its own comment and no run can overwrite another's.
# Two actions run in separate jobs on the same pull request, which is the case this protects.
setup_compliant_pr; setup_comment
stub_status_comment 1 'pull-request' 1699999999 'All 5 checks passed'
stub_status_comment 2 'branch-validation' 1699999999 'Branch name passed.'
before=$(comment_body 1)
forget_comment_calls
out=$(pr_comment_run PRV_ACTION=branch-validation PRV_CHECKS=branch-name PRV_LABELS='Branch name' GITHUB_RUN_ID=1700000001)
assert_eq 'one comment per action, never a second for either' 2 "$(comment_count)"
assert_contains 'marked with its own key and the newer run' '<!-- ailuracollective-actions:status action=branch-validation run=1700000001 -->' \
  "$(comment_body "$(our_comment branch-validation)")"
assert_eq "and the other action's comment is left exactly as it was" "$before" "$(comment_body 1)"
assert_not_contains 'it writes only to the comment its own marker names' 'issues/comments/1' "$(comment_calls)"
assert_contains 'the one it did claim' 'issues/comments/2' "$(comment_calls)"

# A contributor quoting the marker — say, an earlier run's comment pasted into a reply — must not have
# it overwritten with our table. Only a comment this module wrote *starts* with the marker, so that is
# what is matched, and everything else on the pull request is left exactly as it was.
setup_compliant_pr; setup_comment
stub_comment 1 'Looks good to me.'
stub_comment 2 'Why did the parser fallback need a second regex? I saw

<!-- ailuracollective-actions:status action=pull-request run=1700000000 -->

quoted here and it looked odd.'
out=$(pr_comment_run)
code=$?
assert_eq 'a quoted marker does not fail the run' 0 "$code"
assert_eq 'and gets a status comment of its own rather than a rewrite' 3 "$(comment_count)"
assert_eq 'the run leaves the review it found alone' 'Looks good to me.' "$(comment_body 1)"
assert_contains 'and the question that quoted the marker' 'second regex' "$(comment_body 2)"
assert_contains 'while the real status comment is the newest one' '| ✅ | Linked issue |' \
  "$(comment_body "$(our_comment pull-request)")"

# A comment that claims the marker but carries no run id is not one we wrote — or is one that was
# deleted mid-run. Either way the pull request must not be left without a status, so it is replaced.
setup_compliant_pr; setup_comment
stub_comment 1 '<!-- ailuracollective-actions:status action=pull-request run=unknown -->

All 5 checks passed'
pr_comment_run >/dev/null
assert_eq 'an unreadable run id yields a fresh status comment' 2 "$(comment_count)"
assert_contains 'that names the run that wrote it' 'run=1700000000 -->' \
  "$(comment_body "$(our_comment pull-request)")"

# An issue has no pull request conversation to comment in, so the same report publishes nothing there.
setup_compliant_pr; setup_comment
out=$(pr_comment_run GITHUB_EVENT_NAME=issues)
code=$?
assert_eq 'the issues stream still reports normally' 0 "$code"
assert_eq 'and makes no comment API call at all' '' "$(comment_calls)"

# A refused token is the common case: the checks read with a token somebody was happy to grant read
# access to, and nothing told the consumer that commenting needs write. It is a warning, not a gate.
setup_compliant_pr; setup_comment
out=$(pr_comment_run GH_STUB_COMMENT_API=403)
code=$?
assert_eq 'a refused token does not fail a compliant pull request' 0 "$code"
assert_contains 'it warns' 'warning::' "$out"
assert_contains 'naming the permission to add' 'pull-requests: write' "$out"
assert_contains 'and offering the opt-out' 'enable-status-comment: false' "$out"
assert_contains 'and explaining the fork case no permission can widen' 'fork' "$out"
assert_contains 'the job summary is still the reporting this action guarantees' '| ✅ | Linked issue |' \
  "$(cat "$GITHUB_STEP_SUMMARY")"

# Any other failure is quoted rather than guessed at, and still changes nothing about the verdict.
setup_compliant_pr; setup_comment
export HEAD_REF='wrong-shape' AUTHOR_LOGIN='janedoe'
run_check branch-name >/dev/null
rm -f "$RESULTS_DIR/branch-name.status"
out=$(pr_comment_run GH_STUB_COMMENT_API=fail GITHUB_RUN_ID=1700000001 PRV_CHECKS='branch-name' PRV_LABELS='Branch name')
code=$?
assert_eq 'an API failure does not pass a pull request that failed its checks' 1 "$code"
assert_contains 'it quotes what the API said' 'HTTP 500' "$out"
assert_eq 'and no comment was left behind' 0 "$(comment_count)"

# Run ids only increase, so a run that finishes late must leave a newer result in place. Publishing
# the outdated one would make the status board lie about the current state of the pull request.
setup_compliant_pr; setup_comment
stub_status_comment 1 'pull-request' 1700000005 'All 5 checks passed'
before=$(comment_body 1)
out=$(pr_comment_run GITHUB_RUN_ID=1700000001)
code=$?
assert_eq 'a run older than the comment it found passes' 0 "$code"
assert_contains 'and says why it stood aside' 'newer run' "$out"
assert_eq 'the newer comment is untouched' "$before" "$(comment_body 1)"
assert_not_contains 'and nothing was written' 'PATCH' "$(comment_calls)"

# A comment is authored by the owner of the token that writes it, so the identity has to be held to
# something: the workflow's own token would write as `github-actions[bot]`, which belongs to nobody
# who can edit or delete what it posted. The account is read with `gh api user`, which is the only
# place GitHub answers that question.
setup_compliant_pr; setup_comment
export GH_STUB_LOGIN='github-actions[bot]'
out=$(pr_comment_run)
code=$?
assert_eq 'a token that is not AiluraKitty does not fail the pull request' 0 "$code"
assert_contains 'it warns' 'warning::' "$out"
assert_contains 'naming the identity the token actually has' 'github-actions[bot]' "$out"
assert_contains 'and the one it has to be' 'AiluraKitty' "$out"
assert_contains 'with the input that would accept it' 'comment-author: github-actions[bot]' "$out"
assert_eq 'and publishes nothing at all' '' "$(comment_calls)"
assert_eq 'so the pull request gains no comment' 0 "$(comment_count)"
assert_contains 'while the job summary is still written' '| ✅ | Linked issue |' "$(cat "$GITHUB_STEP_SUMMARY")"

# The organisation's own token does publish, and the login is matched case-insensitively because
# GitHub logins are: `AiluraKitty` and `ailurakatty` are one account.
setup_compliant_pr; setup_comment
export GH_STUB_LOGIN='ailurakitty'
out=$(pr_comment_run PRV_COMMENT_AUTHOR='AiluraKitty')
assert_eq 'the right token publishes' 1 "$(comment_count)"
assert_not_contains 'regardless of how the login is cased' 'No status comment published' "$out"

# A consumer that wants a different account can name it, and gets exactly that account's comment.
setup_compliant_pr; setup_comment
export GH_STUB_LOGIN='another-bot'
out=$(pr_comment_run PRV_COMMENT_AUTHOR='another-bot')
assert_eq 'a configured account is honoured' 1 "$(comment_count)"
assert_not_contains 'and nothing warns about it' 'No status comment published' "$out"

# An identity that cannot be read is not an identity that matched: a token whose owner is unknown
# must not be assumed to be the right one.
setup_compliant_pr; setup_comment
export GH_STUB_LOGIN_API=fail
out=$(pr_comment_run)
code=$?
assert_eq 'an unreadable identity does not fail the pull request' 0 "$code"
assert_contains 'it warns rather than posting under an unknown author' 'identity of the token could not be read' "$out"
assert_eq 'and publishes nothing' 0 "$(comment_count)"

# No expected identity at all is a report step that forgot an input, not a licence to post as anyone.
setup_compliant_pr; setup_comment
out=$(pr_comment_run PRV_COMMENT_AUTHOR=)
code=$?
assert_eq 'a missing author does not fail the pull request' 0 "$code"
assert_contains 'it names the variable to set' 'PRV_COMMENT_AUTHOR' "$out"
assert_eq 'and publishes nothing' 0 "$(comment_count)"

# The opt-out is a manifest input rather than an inference from a refused token: a consumer who does
# not want a comment should not also have to read a warning telling them to grant one.
setup_compliant_pr; setup_comment
out=$(pr_comment_run PRV_PUBLISH_COMMENT=false)
code=$?
assert_eq 'opting out still passes the pull request' 0 "$code"
assert_eq 'and makes no API call at all' '' "$(comment_calls)"

# A report step that forgot to declare an action key is a workflow defect, and is reported as one
# rather than quietly publishing a comment nobody can later identify or update.
setup_compliant_pr; setup_comment
out=$(pr_comment_run PRV_ACTION=)
code=$?
assert_eq 'a missing action key does not fail the pull request' 0 "$code"
assert_contains 'it warns' 'warning::' "$out"
assert_contains 'naming the variable to set' 'PRV_ACTION' "$out"
assert_eq 'and makes no API call at all' '' "$(comment_calls)"

# The key is spliced into the marker, so a key that is not a plain word would make the comment
# impossible to match later.
setup_comment
out=$(pr_comment_run PRV_ACTION='pull request')
assert_contains 'an unmatchable action key is refused' 'is not a plain action key' "$out"
assert_eq 'and still makes no API call' '' "$(comment_calls)"

# Without a run id this run cannot be ordered against the comment it found, so a slower run could
# overwrite a newer result — the reason the guard exists.
setup_comment
out=$(pr_comment_run GITHUB_RUN_ID=)
assert_contains 'a missing run id is refused by name' 'GITHUB_RUN_ID' "$out"
assert_eq 'and still makes no API call' '' "$(comment_calls)"

# PR_NUMBER is not a runner default, so a manifest that forgets it has to be told how to pass it.
setup_comment
out=$(pr_comment_run PR_NUMBER=)
assert_contains 'a missing pull request number is refused by name' 'PR_NUMBER' "$out"
assert_eq 'and still makes no API call' '' "$(comment_calls)"

# The link is built from runner defaults rather than from a manifest, so a run without them gets a
# complete comment instead of a broken link or a refusal.
setup_compliant_pr; setup_comment
pr_comment_run GITHUB_SERVER_URL= GITHUB_REPOSITORY= >/dev/null
body=$(comment_body "$(our_comment pull-request)")
assert_not_contains 'no run link is invented' '[Workflow run](' "$body"
assert_contains 'while the comment itself is complete' 'All 5 checks passed' "$body"

# A failing pull request is the case a status board exists for: its comment has to say so.
setup_compliant_pr; setup_comment
rm -f "$RESULTS_DIR/type-label.status"
out=$(pr_comment_run)
code=$?
assert_eq 'a pull request that fails a check still fails the job' 1 "$code"
body=$(comment_body "$(our_comment pull-request)")
assert_contains 'and its comment names the failed check' '| 🚨 | Type label |' "$body"
assert_contains 'with the count a reader needs' '**1 of 5 checks failed.**' "$body"

# ===============================================================================================
group 'pull-request-template (the standalone action)'
# ===============================================================================================
# pull-request-template used to be 138 lines of inline bash that the harness never executed: its only
# mention was a YAML parse check. It now delegates to pull-request-template/resolve.sh, which is exercised here
# directly, so the rule it shares with pr-body-structure is actually verified.
run_template() { # <type> [VAR=value...]
  local type=$1
  shift
  # `env` so the VAR=value arguments are applied as environment rather than run as a command.
  env GITHUB_OUTPUT="$RUNNER_TEMP/out.txt" INPUT_TYPE="$type" "$@" bash "$ROOT/pull-request-template/resolve.sh" 2>&1
}
output_of() { grep -m1 "^$1=" "$RUNNER_TEMP/out.txt" 2>/dev/null | cut -d= -f2-; }

setup; stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
out=$(run_template feat)
assert_eq 'resolves a dedicated template' 'dedicated' "$(output_of source)"
assert_eq 'reports it as found' 'true' "$(output_of found)"
assert_eq 'resolves the dedicated path' '.github/PULL_REQUEST_TEMPLATE/feat.md' "$(output_of path)"
assert_eq 'reports the ref it read' 'base1234' "$(output_of ref)"

# `chore` has no dedicated file in the stub repo, so this exercises the fallback rather than the
# rule that was already asserted above.
setup; stub_repo fix 'fix.md' '## Root cause'
printf '%s\n' "$DEFAULT_TEMPLATE_BODY" > "$GH_STUB_REPO_ROOT/$INPUT_DEFAULT_TEMPLATE"
out=$(run_template chore)
assert_eq 'falls back to the default template' 'default' "$(output_of source)"
assert_eq 'and still reports found' 'true' "$(output_of found)"
assert_eq 'and names the default path' "$INPUT_DEFAULT_TEMPLATE" "$(output_of path)"

# The ref chain is the safety property, so each rung is asserted rather than described.
setup; stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
out=$(run_template feat EVENT_SHA=eventsha PR_BASE_SHA='')
assert_eq 'falls back to the event sha outside a pull request' 'eventsha' "$(output_of ref)"

setup; stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
out=$(run_template feat EVENT_SHA=eventsha PR_BASE_SHA=basesha)
assert_eq 'prefers the PR base sha over the event sha' 'basesha' "$(output_of ref)"
setup; stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
out=$(run_template feat EVENT_SHA=eventsha PR_BASE_SHA=basesha INPUT_REF=explicitref)
assert_eq 'an explicit ref wins over both' 'explicitref' "$(output_of ref)"

setup; GH_STUB_REPO_ROOT=$(mktemp -d); export GH_STUB_REPO_ROOT
out=$(run_template feat)
assert_eq 'a missing template is not found' 'false' "$(output_of found)"
assert_eq 'and its file output is empty' '' "$(output_of file)"
assert_eq 'and the source is honestly none' 'none' "$(output_of source)"
assert_contains 'warns without failing' 'warning::' "$out"

setup; GH_STUB_REPO_ROOT=$(mktemp -d); export GH_STUB_REPO_ROOT
out=$(run_template feat INPUT_FAIL_ON_MISSING=true)
assert_eq 'fail-on-missing exits non-zero' 1 "$?"
assert_contains 'and says so as an error' 'error::' "$out"

# A type is a URL path segment, so `../` must be refused before it reaches a URL. This is the check
# the PR policy relies on, and prv_template_resolve is what both surfaces now share.
setup; stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
out=$(run_template '../../../etc/passwd')
assert_eq 'a traversing type exits non-zero' 1 "$?"
assert_contains 'and is refused by name' 'cannot be used as a template name' "$out"
assert_eq 'and writes no path' '' "$(output_of path)"

setup; stub_repo feat 'feat.md' "$DEFAULT_TEMPLATE_BODY"
out=$(run_template FEAT)
assert_eq 'the type is case-folded' '.github/PULL_REQUEST_TEMPLATE/feat.md' "$(output_of path)"

# ===============================================================================================
group 'manifest'
# ===============================================================================================
# Actions are DISCOVERED, never listed. The convention is one directory per action at the repository
# root, so a consumer writes `ailuracollective/actions/<name>@v1` rather than a doubled
# `actions/actions/<name>@v1`, and adding an action needs no edit here. The root manifest is
# discovered too: it is the index the four actions are listed under, and it must stay one.
#
# The manifest is also the one file `bash -n` cannot check, and a stray `: ` inside an unquoted
# description is a YAML parse error that only surfaces on a runner. PyYAML caught exactly that here.
#
# Not sorted: the root manifest leads, on its own, because it is the listing the whole hub is
# reached through and the rest are the actions it indexes. `sort` would mix the two together.
mapfile -t manifests < <(
  { [ -f "$ROOT/action.yml" ] && printf 'action.yml\n'; find "$ROOT" -mindepth 2 -maxdepth 2 -name 'action.yml' | sed "s|^$ROOT/||" | sort; }
)
# An `if`, not `[ … ] && ok … || bad …`: a non-zero `ok` would also run the `||` branch.
# GitHub builds at most one listing per repository, and only from the root manifest, so its absence
# is a missing listing rather than a virtue.
if [ -f "$ROOT/action.yml" ]; then
  ok 'a root action.yml exists: the repository has one Marketplace listing'
else
  bad 'a root action.yml exists: the repository has one Marketplace listing' 'action.yml at the root' 'absent'
fi
# Derived, not pinned. A hardcoded count here would fail the moment another action lands, which is
# the brittleness this layout is meant to remove.
dir_actions=$(printf '%s\n' "${manifests[@]}" | grep -v '^action\.yml$' | grep -c . || true)
if [ "$dir_actions" -ge 1 ]; then
  ok "directory actions discovered: $dir_actions"
else
  bad 'at least one directory action is discovered' '>= 1' "$dir_actions"
fi
# Passed through the environment rather than interpolated: ${arr[*]@Q} produces shell-quoted
# fragments that become single-character Python strings, not a list.
PRV_MANIFESTS=$(printf '%s\n' "${manifests[@]}"); export PRV_MANIFESTS

if python3 -c 'import yaml' 2>/dev/null; then
  for manifest in "${manifests[@]}"; do
    if detail=$(PRV_ROOT="$ROOT" PRV_MANIFEST="$manifest" python3 -c "
import os, yaml
d = yaml.safe_load(open(os.path.join(os.environ['PRV_ROOT'], os.environ['PRV_MANIFEST'])))
steps = d['runs'].get('steps', [])
assert d.get('name'), 'no name'
assert d.get('description'), 'no description'
assert d.get('author'), 'no author'
assert d['runs']['using'] == 'composite', d['runs'].get('using')
for s in steps:
    if s.get('uses'):
        assert not s.get('run'), 'a uses step must not also declare run'
    else:
        assert s.get('run'), 'a step has no run and no uses'
        assert s.get('shell') == 'bash', 'a step does not declare shell: bash'
print(len(d.get('inputs', {})), len(steps))
" 2>&1); then
      ok "parses: $manifest ($detail inputs, steps)"
    else
      bad "parses: $manifest" "valid composite action" "$(printf '%s' "$detail" | tail -2)"
    fi
  done

  # The root manifest is the listing, not a gate. An index that grew inputs, or a step that invoked
  # a script, or a second step, would be an action wearing a costume, and the listing would start
  # advertising a check the four actions are the ones to perform.
  if index_problem=$(PRV_ROOT="$ROOT" python3 -c "
import os, yaml
path = os.path.join(os.environ['PRV_ROOT'], 'action.yml')
d = yaml.safe_load(open(path))
problems = []
if d.get('inputs'):
    problems.append('declares %d input(s)' % len(d['inputs']))
steps = d['runs'].get('steps', [])
if len(steps) != 1:
    problems.append('declares %d steps' % len(steps))
for s in steps:
    if 'action_path' in (s.get('run') or ''):
        problems.append('a step invokes a script through github.action_path')
print('; '.join(problems))
" 2>&1); then
    :
  else
    index_problem="the root manifest could not be parsed: $index_problem"
  fi
  assert_eq 'the root manifest is an index: it declares no inputs and runs no check' '' "$index_problem"

  # Every step that runs a check must be able to survive its own failure, or aggregation is dead:
  # a non-zero step aborts every step after it, including the report. It is asserted on every
  # discovered manifest.
  # Only an action that reports has something to protect: a single-step action like pull-request-template has
  # no later step to skip, so continue-on-error there would only hide its own failure.
  coe=$(PRV_ROOT="$ROOT" python3 -c "
import os, yaml
root = os.environ['PRV_ROOT']
bad = []
for rel in os.environ['PRV_MANIFESTS'].splitlines():
    if not rel:
        continue
    d = yaml.safe_load(open(os.path.join(root, rel)))
    base = os.path.dirname(rel)
    steps = d['runs'].get('steps', [])
    if not any(s.get('if') == 'always()' for s in steps):
        continue
    for s in steps:
        if 'action_path' in (s.get('run') or '') and s.get('if') != 'always()' and not s.get('continue-on-error'):
            bad.append(base + '/' + str(s.get('name')))
print('|'.join(bad))
")
  assert_eq 'every check step in every action declares continue-on-error' '' "$coe"

  # Publishing the sticky comment is the only write any of these actions makes, so it is the only one
  # that should ever be handed a token with the power to write. A manifest that wired the report's
  # `GH_TOKEN` straight to `github-token` would force a consumer to choose between an organisation
  # account posting the comment and five check scripts holding that account's token, and the second
  # is the one nobody would notice choosing.
  #
  # `comment-token` falls back to `github-token`, so the fallback keeps a token-less consumer
  # working; what is forbidden is the report sharing the checks' token unconditionally.
  tokens=$(PRV_ROOT="$ROOT" python3 -c "
import os, yaml
root = os.environ['PRV_ROOT']
bad = []
for rel in os.environ['PRV_MANIFESTS'].splitlines():
    if not rel:
        continue
    d = yaml.safe_load(open(os.path.join(root, rel)))
    name = os.path.dirname(rel)
    for s in d['runs'].get('steps', []):
        env = (s.get('env') or {}).get('GH_TOKEN')
        # Only the report carries PRV_ACTION; a check step's GH_TOKEN is a read token and is fine.
        if not (s.get('env') or {}).get('PRV_ACTION'):
            continue
        if env != '\${{ inputs.comment-token || inputs.github-token }}':
            bad.append('%s: %s' % (name, env))
print('|'.join(bad))
")
  assert_eq 'the report step publishes with comment-token, falling back to github-token' '' "$tokens"

  # An input nothing reads is a promise the manifest does not keep, and `comment-token` is only
  # worth declaring if it is optional — a required one would be a breaking change for every consumer
  # already calling this action with the inputs it had.
  unpublished=$(PRV_ROOT="$ROOT" python3 -c "
import os, yaml
root = os.environ['PRV_ROOT']
bad = []
for rel in os.environ['PRV_MANIFESTS'].splitlines():
    if not rel:
        continue
    d = yaml.safe_load(open(os.path.join(root, rel)))
    spec = (d.get('inputs') or {}).get('comment-token')
    if not spec:
        continue
    if spec.get('required') or spec.get('default') != '':
        bad.append('%s: required=%r default=%r' % (os.path.dirname(rel), spec.get('required'), spec.get('default')))
print('|'.join(bad))
")
  assert_eq 'comment-token is declared optional with an empty default, so it costs no consumer anything' '' "$unpublished"

  # A runner default belongs to the runner, and re-declaring one that a script reads from the
  # environment breaks the script rather than documenting anything. `GITHUB_STEP_SUMMARY` is the
  # case that cost this repository its job summary: all three report steps declared
  # `GITHUB_STEP_SUMMARY: ${{ env.GITHUB_STEP_SUMMARY }}`, the `env` context holds only the
  # workflow's own variables rather than the runner's defaults, so the expression resolved to an
  # empty string and replaced the path GitHub had set. The table reached the log and no job summary
  # anywhere, silently, for the life of the repository.
  #
  # Scoped to the defaults a step's own script reads from `env`. Re-declaring one to pass it through
  # a context expression is the defect; a step that genuinely needs to set a different value, like
  # `GITHUB_EVENT_NAME` on a workflow that triggers on more than one event, is legitimate.
  # `${{ env.X }}` for a `GITHUB_*` name is the tell: it is the only spelling that cannot resolve.
  runner_defaults=$(PRV_ROOT="$ROOT" python3 -c "
import os, re, yaml
root = os.environ['PRV_ROOT']
# Documented defaults GitHub sets in every step's environment. GITHUB_STEP_SUMMARY is the one this
# asserts about by name below; the rest are here so the next instance is caught by this list.
defaults = ('GITHUB_ACTION', 'GITHUB_ACTION_PATH', 'GITHUB_ACTION_REPOSITORY', 'GITHUB_ACTIONS',
            'GITHUB_ACTOR', 'GITHUB_API_URL', 'GITHUB_BASE_REF', 'GITHUB_ENV', 'GITHUB_EVENT_NAME',
            'GITHUB_EVENT_PATH', 'GITHUB_GRAPHQL_URL', 'GITHUB_HEAD_REF', 'GITHUB_JOB',
            'GITHUB_OUTPUT', 'GITHUB_PATH', 'GITHUB_REF', 'GITHUB_REF_NAME', 'GITHUB_REF_PROTECTED',
            'GITHUB_REF_TYPE', 'GITHUB_REPOSITORY', 'GITHUB_REPOSITORY_ID', 'GITHUB_REPOSITORY_OWNER',
            'GITHUB_RETENTION_DAYS', 'GITHUB_RUN_ATTEMPT', 'GITHUB_RUN_ID', 'GITHUB_RUN_NUMBER',
            'GITHUB_SERVER_URL', 'GITHUB_SHA', 'GITHUB_STEP_SUMMARY', 'GITHUB_TRIGGERING_ACTOR',
            'GITHUB_WORKFLOW', 'GITHUB_WORKFLOW_REF', 'GITHUB_WORKFLOW_SHA', 'GITHUB_WORKSPACE')
bad = []
for rel in os.environ['PRV_MANIFESTS'].splitlines():
    if not rel:
        continue
    d = yaml.safe_load(open(os.path.join(root, rel)))
    for s in d['runs'].get('steps', []):
        for name, value in (s.get('env') or {}).items():
            if name not in defaults:
                continue
            # An assignment that reads the same name back out of the env context is the blanking one.
            if re.search(r'\\\$\{\{\s*env\.%s\s*\}\}' % re.escape(name), str(value)):
                bad.append('%s/%s: %s' % (os.path.dirname(rel), s.get('name'), name))
print('|'.join(sorted(bad)))
")
  assert_eq 'no step re-declares a runner default by reading it back out of the env context' '' "$runner_defaults"

  # Every script a step invokes must exist, or the step fails on a missing file at run time. This
  # covers an action reaching into ../lib, the one filesystem assumption nothing else exercises.
  #
  # The pattern must match the two closing braces of `${{ ... }}`. An earlier version looked for a
  # single `}`, matched nothing, and passed vacuously while verifying zero paths.
  # Collected first, counted in THIS shell: a `while read` fed by process substitution runs in a
  # subshell, so a counter incremented inside it would always read back as zero.
  paths=$(PRV_ROOT="$ROOT" python3 -c "
import os, re, yaml
root = os.environ['PRV_ROOT']
for rel in os.environ['PRV_MANIFESTS'].splitlines():
    if not rel:
        continue
    manifest = os.path.join(root, rel)
    d = yaml.safe_load(open(manifest))
    base = os.path.dirname(manifest)
    for s in d['runs'].get('steps', []):
        m = re.search(r'action_path\s*\}\}\s*/(\S+)', s.get('run') or '')
        if m:
            print(os.path.normpath(os.path.join(base, m.group(1))))
")
  step_total=$(PRV_ROOT="$ROOT" python3 -c "
import os, yaml
root = os.environ['PRV_ROOT']
total = 0
for rel in os.environ['PRV_MANIFESTS'].splitlines():
    if not rel:
        continue
    # Only the steps that invoke a script: the index runs inline, and a step that runs nothing
    # external has no path for the existence check to resolve.
    for s in yaml.safe_load(open(os.path.join(root, rel)))['runs'].get('steps', []):
        if 'action_path' in (s.get('run') or ''):
            total += 1
print(total)
")
  resolved_count=$(printf '%s' "$paths" | grep -c . || true)
  assert_eq 'the path pattern matched one script per invoking step' "$step_total" "$resolved_count"

  missing=''
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    [ -f "$path" ] || missing="$missing ${path#"$ROOT"/}"
  done <<< "$paths"
  assert_eq 'every script a step invokes exists' '' "$missing"

  # The ownership rule, enforced rather than audited by hand:
  #   - a module in lib/ must be consumed by at least two actions, or it is not shared and belongs
  #     inside the one action that uses it;
  #   - a script only one action runs must live in that action's own directory.
  # Measured from real references only: a `source` line in a script, or a `run:` line in a manifest.
  # A bare grep over the tree would count a module's own name in its own comments.
  ownership=$(PRV_ROOT="$ROOT" python3 -c "
import os, re, yaml
root = os.environ['PRV_ROOT']
rels = [r for r in os.environ['PRV_MANIFESTS'].splitlines() if r]
problems = []
lib_dir = os.path.join(root, 'lib')

def runs(manifest):
    # the scripts a manifest actually invokes, as repo-relative paths
    base = os.path.dirname(manifest)
    out = []
    for s in yaml.safe_load(open(manifest))['runs'].get('steps', []):
        m = re.search(r'action_path\s*\}\}\s*/(\S+)', s.get('run') or '')
        if m:
            out.append(os.path.normpath(os.path.join(base, m.group(1))))
    return out

def sourced(scripts):
    # the lib modules a script pulls in
    out = set()
    for path in scripts:
        for line in open(path):
            m = re.match(r'^source .*?([A-Za-z0-9._-]+\.sh)', line)
            if m:
                out.add(m.group(1))
    return out

script_owners = {}
lib_consumers = {}
for rel in rels:
    manifest = os.path.join(root, rel)
    own = runs(manifest)
    for path in own:
        script_owners.setdefault(path, set()).add(rel)
        # A lib module can be consumed two ways: sourced by a check, or invoked directly as a step
        # (lib/report.sh, which is a shared report rather than a sourced helper). Both count.
        if os.path.dirname(path) == lib_dir:
            lib_consumers.setdefault(os.path.basename(path), set()).add(rel)
    for mod in sourced(own):
        if os.path.isfile(os.path.join(lib_dir, mod)):
            lib_consumers.setdefault(mod, set()).add(rel)

# Rule 1: a lib module needs more than one consumer to earn its place at the root.
for mod in sorted(os.listdir(lib_dir)):
    n = len(lib_consumers.get(mod, ()))
    if n < 2:
        problems.append('lib/%s has %d consumer(s); move it inside the action that uses it' % (mod, n))

# Rule 2: a script one action runs must sit in that action's own directory.
for path, owners in sorted(script_owners.items()):
    if len(owners) > 1:
        continue
    owner = next(iter(owners))
    if os.path.dirname(path) != os.path.dirname(os.path.join(root, owner)):
        problems.append('%s is run only by %s but lives elsewhere' % (path, owner))

print('|'.join(problems))
")
  assert_eq 'every lib module has 2+ consumers and every exclusive script sits in its own action' '' "$ownership"
else
  printf '  skip  PyYAML not installed; the manifests were not parsed\n'
fi

# ===============================================================================================
group 'marketplace metadata'
# ===============================================================================================
# The rules GitHub enforces before it will list an action. They are not optional polish: a missing
# `branding` key means the action cannot be published at all, and the rest are hard rejections.
# A list of categories and an icon exclusion list are copied into the manifests as comments, so this
# assertion is the part that keeps the two from drifting.
mkt=$(PRV_ROOT="$ROOT" python3 -c "
import os, yaml
root = os.environ['PRV_ROOT']
rels = [r for r in os.environ['PRV_MANIFESTS'].splitlines() if r]
COLORS = {'white','black','yellow','blue','green','orange','red','purple','gray-dark'}
CATEGORIES = {
    'testing','code quality','formatting','linting tools','monitoring','code analysis','chat',
    'dependencies','containers','database','files and directories','images and artwork','input',
    'integration','licensing','mail and messaging','mobile','other','project management','publishing',
    'security','seo','text processing','utility','version control','workflow automation',
}
BANNED_ICONS = {
    'coffee','columns','divide-circle','divide-square','divide','frown','hexagon','key','meh',
    'mouse-pointer','smile','tool','x-octagon',
}
owner = 'ailuracollective'
problems, names, seen = [], [], set()
for rel in rels:
    d = yaml.safe_load(open(os.path.join(root, rel)))
    name, desc = d.get('name', ''), d.get('description', '')
    label = '%s: %s' % (rel, name)
    names.append((label, name))
    if not name or not name[0].isupper():
        problems.append(label + ' name must begin with a capital letter')
    if name.lower() in CATEGORIES:
        problems.append(label + ' name collides with a Marketplace category')
    if name.lower() == owner:
        problems.append(label + ' name must not match the publishing owner')
    if name in seen:
        problems.append(label + ' duplicates another action name in this repository')
    seen.add(name)
    if not desc or not desc[0].isupper():
        problems.append(label + ' description must begin with a capital letter')
    # Under 125 characters. The Marketplace rejects a longer one at publish time, which is the worst
    # place to find out: the submission is already filled in when the error appears.
    flat = ' '.join(desc.split())
    if len(flat) >= 125:
        problems.append(label + ' description is %d characters; must be under 125' % len(flat))
    b = d.get('branding')
    if not b:
        problems.append(label + ' has no branding; it cannot be listed in the Marketplace')
        continue
    if b.get('color') not in COLORS:
        problems.append(label + ' branding.color must be one of %s, got %r' % (sorted(COLORS), b.get('color')))
    icon = b.get('icon')
    if not icon:
        problems.append(label + ' branding.icon is missing')
    elif icon in BANNED_ICONS:
        problems.append(label + ' branding.icon %r is on the excluded list' % icon)
print('|'.join(problems))
")
  assert_eq 'every action satisfies the Marketplace metadata rules' '' "$mkt"


# ===============================================================================================
group 'rust-code-analysis'
# ===============================================================================================
# The harness runs the real script against a stubbed rust-code-analysis-cli on PATH.
# Each case builds a tiny workspace with .rs files so the preflight behaves like a checked-out repo.

setup_rust_workspace() {
  WORKSPACE="$RUNNER_TEMP/workspace"
  mkdir -p "$WORKSPACE/crates/src"
  cat > "$WORKSPACE/crates/src/lib.rs" <<'RS'
pub fn hello() -> &'static str { "hi" }
RS
  export INPUT_PATHS="$WORKSPACE/crates"
  export INPUT_OUTPUT_DIR="$RUNNER_TEMP/out"
}

setup; setup_rust_workspace; export GITHUB_EVENT_NAME=push
run_check rust-code-analysis >/dev/null
assert_eq 'skips when the event is not pull_request' skip "$(status_of rust-code-analysis)"

setup; setup_rust_workspace; export INPUT_PATHS="$RUNNER_TEMP/does-not-exist"
out=$(run_check rust-code-analysis)
assert_eq 'fails when a configured path does not exist' fail "$(status_of rust-code-analysis)"
assert_contains 'names the missing path' 'does-not-exist' "$out"

setup; export WORKSPACE="$RUNNER_TEMP/workspace"; mkdir -p "$WORKSPACE/crates"
export INPUT_PATHS="$WORKSPACE/crates"; export INPUT_OUTPUT_DIR="$RUNNER_TEMP/out"
out=$(run_check rust-code-analysis)
assert_eq 'skips when no Rust source files are found' skip "$(status_of rust-code-analysis)"
assert_contains 'explains the skip' 'No Rust source files' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export RCA_STUB_FAIL=1; export RCA_STUB_ERROR='boom detail'
out=$(run_check rust-code-analysis)
assert_eq 'fails when rust-code-analysis-cli fails' fail "$(status_of rust-code-analysis)"
assert_contains 'captures cli output tail' 'boom detail' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export RCA_STUB_NO_OUTPUT=1
out=$(run_check rust-code-analysis)
assert_eq 'fails when no JSON metrics are produced' fail "$(status_of rust-code-analysis)"
assert_contains 'reports missing metrics output' 'No metrics JSON files were produced' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export RCA_STUB_FILES=0; export RCA_STUB_EXTRA_JSON='{"metrics":{"cognitive":{"sum":1},"cyclomatic":{"sum":1},"loc":{"sloc":1},"mi":{}}}'
out=$(run_check rust-code-analysis)
assert_eq 'skips a missing metric when other configured metrics are present' pass "$(status_of rust-code-analysis)"

setup; setup_rust_workspace; export RCA_STUB_FILES=0; export RCA_STUB_EXTRA_JSON='{"metrics":{"cognitive":{"sum":"oops"},"cyclomatic":{"sum":1},"loc":{"sloc":1},"mi":{"mi_original":100}}}'
out=$(run_check rust-code-analysis)
assert_eq 'fails when a present metric is not numeric' fail "$(status_of rust-code-analysis)"
assert_contains 'names the non-numeric metric' 'cognitive.sum' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export RCA_STUB_FILES=0; export RCA_STUB_EXTRA_JSON='{"metrics":{"halstead":{"bugs":0.1}}}'
out=$(run_check rust-code-analysis)
assert_eq 'fails when no configured metrics are found in any JSON' fail "$(status_of rust-code-analysis)"
assert_contains 'explains missing configured metrics' 'No configured metrics were found' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export RCA_STUB_COGNITIVE=999
out=$(run_check rust-code-analysis)
assert_eq 'fails when a threshold is exceeded' fail "$(status_of rust-code-analysis)"
assert_contains 'reports the violation' 'cognitive=999>150' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export RCA_STUB_FILES=2
out=$(run_check rust-code-analysis)
assert_eq 'passes when all thresholds are within limits' pass "$(status_of rust-code-analysis)"
assert_contains 'reports analysed file count' '2 JSON metric file(s) analysed' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export INPUT_COGNITIVE_THRESHOLD='nope'
out=$(run_check rust-code-analysis)
assert_eq 'fails on a non-numeric threshold' fail "$(status_of rust-code-analysis)"
assert_contains 'names the invalid threshold' 'cognitive-threshold' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export INPUT_PATHS="  $WORKSPACE/crates  ,  "
out=$(run_check rust-code-analysis)
assert_eq 'accepts trimmed comma/space separated paths' pass "$(status_of rust-code-analysis)"

setup; setup_rust_workspace; export RCA_STUB_FILES=0; export RCA_STUB_EXTRA_JSON='{"metrics":{"cognitive":{"sum":1},"cyclomatic":{"sum":1},"loc":{"sloc":1},"mi":{"mi_original":100},"halstead":{"bugs":9}}}'
export INPUT_THRESHOLDS='.metrics.halstead.bugs max 2'
out=$(run_check rust-code-analysis)
assert_eq 'supports custom metric thresholds (any metric path)' fail "$(status_of rust-code-analysis)"
assert_contains 'reports the custom metric violation' 'halstead.bugs=9>2' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export CACHE_HIT=true; export CACHE_DIR="$RUNNER_TEMP/cache"
out=$(run_check rust-code-analysis)
assert_eq 'skips when cache hit reports no effective changes' skip "$(status_of rust-code-analysis)"
assert_contains 'explains cache hit' 'cache hit' "$(cat "$RESULTS_DIR/rust-code-analysis.msg")"

setup; setup_rust_workspace; export CACHE_HIT=true; export INPUT_ENABLE_CACHE=false; export CACHE_DIR="$RUNNER_TEMP/cache"
out=$(run_check rust-code-analysis)
assert_eq 'does not skip on cache hit when cache is disabled' pass "$(status_of rust-code-analysis)"

setup; setup_rust_workspace; export CACHE_DIR="$RUNNER_TEMP/cache"
out=$(run_check rust-code-analysis)
assert_eq 'passes and writes cache marker' pass "$(status_of rust-code-analysis)"
assert_eq 'writes cache pass marker' 'pass' "$(cat "$CACHE_DIR/pass")"
# ===============================================================================================
group 'syntax of every script'
# ===============================================================================================
# Every script must parse, and they are discovered rather than listed. `bash -n` stops at a `source`
# line without reading the file, so lib/ is included too; an earlier version globbed directories the
# multi-action layout had removed, matched nothing, and silently checked one file of twelve.
mapfile -t all_scripts < <(
  find "$ROOT" -name '*.sh' \
    -not -path '*/.git/*' -not -path '*/.atl/*' -not -path "$ROOT/odd/*" -print \
    | sed "s|^$ROOT/||" | sort
)
for script in "${all_scripts[@]}"; do
  if bash -n "$ROOT/$script" 2>/dev/null; then
    ok "bash -n $script"
  else
    bad "bash -n $script" "clean parse" "$(bash -n "$ROOT/$script" 2>&1 | head -3)"
  fi
done

# ===============================================================================================
if PATH="$original_path" bash "$ROOT/tests/preflight.sh"; then
  ok "read-only PR preflight"
else
  bad "read-only PR preflight" "passing fixture checks" "preflight tests failed"
fi
printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
