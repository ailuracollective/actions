#!/usr/bin/env bash
# Read-only interface to the same validators used by the composite action.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
format=text
case "${1:-}" in
  --json) format=json; shift ;;
  --help) printf 'Usage: bash pull-request/preflight.sh [--json] (see pull-request/preflight.md)\n'; exit 0 ;;
esac
if [ "$#" -ne 0 ]; then printf 'Unknown preflight option\n' >&2; exit 2; fi
: "${GH_REPO:?Set GH_REPO to the destination owner/repo}" "${BASE_SHA:?Set BASE_SHA to the destination base commit}" "${AUTHOR_LOGIN:?Set AUTHOR_LOGIN}" "${PR_TITLE:?Set PR_TITLE}" "${PR_BODY?Set PR_BODY}" "${PR_LABELS:?Set PR_LABELS}" "${INPUT_APPROVED_LABEL:?Set the effective approved-label}" "${INPUT_TYPE_LABELS:?Set the effective type-labels}"
if ! [[ $GH_REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && $BASE_SHA =~ ^[a-fA-F0-9]{40}$ ]]; then
  printf 'Invalid destination repository or base SHA\n' >&2; exit 2
fi
if ! jq -e 'type == "array" and all(.[]; type == "object" and (.name | type == "string"))' <<< "$PR_LABELS" >/dev/null; then
  printf 'PR_LABELS must be a JSON array of objects with string names\n' >&2; exit 2
fi

export INPUT_SKIP_ACTORS="${INPUT_SKIP_ACTORS-}"
export INPUT_LINKED_ISSUE_SOURCES="${INPUT_LINKED_ISSUE_SOURCES-github}"
export INPUT_LINEAR_APPROVED_LABEL="${INPUT_LINEAR_APPROVED_LABEL-approved}"
export INPUT_TITLE_MIN="${INPUT_TITLE_MIN-15}" INPUT_TITLE_MAX="${INPUT_TITLE_MAX-72}"
export INPUT_TITLE_TYPES="${INPUT_TITLE_TYPES-}"
export INPUT_TEMPLATE_DIR="${INPUT_TEMPLATE_DIR-.github/PULL_REQUEST_TEMPLATE}"
export INPUT_DEFAULT_TEMPLATE="${INPUT_DEFAULT_TEMPLATE-.github/PULL_REQUEST_TEMPLATE.md}"
export GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_ACTION=opened
# Never use Actions runner temporary state or the comment publishing path.
RESULTS_DIR=$(mktemp -d)
export RESULTS_DIR
export RUNNER_TEMP="$RESULTS_DIR"
trap 'rm -rf -- "$RESULTS_DIR"' EXIT

append_check() {
  local id=$1 enabled=$2 source=$3 verdict detail
  if [ "$enabled" = false ]; then
    verdict=disabled
    detail='Not enabled in destination policy.'
  elif [ "$enabled" != true ]; then
    verdict=error
    detail='Effective enable flag must be true or false.'
  elif bash "$source" >"$RESULTS_DIR/$id.log" 2>&1 &&
       [ -f "$RESULTS_DIR/$id.status" ] && [ -s "$RESULTS_DIR/$id.msg" ]; then
    verdict=$(cat "$RESULTS_DIR/$id.status")
    detail=$(cat "$RESULTS_DIR/$id.msg")
    case "$verdict" in
      pass|fail|skip) ;;
      *) verdict=error; detail='Validator returned an unsupported status.' ;;
    esac
  else
    verdict=error
    detail='Validator did not produce a verdict; verify tooling and destination access.'
  fi
  jq -cn --arg id "$id" --arg status "$verdict" --arg message "$detail" '{id:$id,status:$status,message:$message}' >>"$RESULTS_DIR/report"
}

append_check linked-issue "${ENABLE_LINKED_ISSUE-true}" "$root/pull-request/linked-issue.sh"
append_check type-label "${ENABLE_TYPE_LABEL-true}" "$root/pull-request/type-label.sh"
append_check pr-title-length "${ENABLE_TITLE_LENGTH-true}" "$root/pull-request/pr-title-length.sh"
append_check pr-title-conventional "${ENABLE_TITLE_CONVENTIONAL-true}" "$root/pull-request/pr-title-conventional.sh"
append_check pr-body-structure "${ENABLE_BODY_STRUCTURE-true}" "$root/pull-request/pr-body-structure.sh"
# A consuming workflow declares whether the branch action applies. Do not assume it does.
if [ "${ENABLE_BRANCH_NAME-false}" != false ]; then
  append_check branch-name "${ENABLE_BRANCH_NAME}" "$root/branch-validation/branch-name.sh"
fi

json=$(jq -s '{
  schema_version: 1, checks: .,
  ok: (any(.[]; .status == "pass") and all(.[]; .status == "pass" or .status == "disabled"))
}' "$RESULTS_DIR/report")
if [ "$format" = json ]; then
  printf '%s\n' "$json"
else
  jq -r '.checks[] | "\(.status) \(.id): \(.message)"' <<<"$json"
fi
if jq -e '.ok' <<<"$json" >/dev/null; then exit 0; fi
if jq -e 'any(.checks[]; .status == "error")' <<<"$json" >/dev/null; then exit 2; fi
exit 1
