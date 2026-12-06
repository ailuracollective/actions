#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cat >"$tmp/gh" <<'GH'
#!/usr/bin/env bash
set -eu
[ "$1" = api ] || exit 91
shift
if [ "$1" = -H ]; then shift 2; fi
case "$1" in
  repos/ailura/fixture/issues/12) printf '%s\n' "${FIXTURE_APPROVAL:-status:ready}" ;;
  repos/ailura/fixture/contents/*)
    printf '## Linked issue\n\n## Summary\n\n## Verification\n'
    ;;
  *) exit 92 ;;
esac
for arg in "$@"; do
  case "$arg" in POST|PUT|PATCH|DELETE|--method|-X) exit 93 ;; esac
done
GH
chmod +x "$tmp/gh"
export PATH="$tmp:$PATH"
export GH_REPO=ailura/fixture BASE_SHA=aaaaaaaabbbbbbbbccccccccddddddddeeeeeeee
export AUTHOR_LOGIN=agent PR_TITLE='feat: verify all proposed pull request metadata'
export INPUT_APPROVED_LABEL=status:ready INPUT_TYPE_LABELS=type:feature,type:bug INPUT_TITLE_TYPES=feat,fix
export PR_BODY=$'## Linked issue\n\nCloses #12\n\n## Summary\n\nWork\n\n## Verification\n\nTests'
export PR_LABELS='[{"name":"type:feature"}]'
run() { bash "$root/pull-request/preflight.sh" --json; }
success=$(run)
jq -e '.schema_version == 1 and .ok and (.checks | length == 5)' <<<"$success" >/dev/null
rc=0
bad=$(PR_LABELS='[]' PR_BODY='Refs #12' run) || rc=$?
[ "$rc" -eq 1 ]
jq -e '([.checks[] | select(.status == "fail") | .id] | sort) == ["linked-issue","pr-body-structure","type-label"]' <<<"$bad" >/dev/null
rc=0
bad=$(FIXTURE_APPROVAL=status:needs-review PR_LABELS='[{"name":"type:feature"},{"name":"type:bug"}]' run) || rc=$?
[ "$rc" -eq 1 ]
jq -e 'any(.checks[]; .id == "linked-issue" and .status == "fail" and (.message | contains("status:ready"))) and any(.checks[]; .id == "type-label" and .status == "fail")' <<<"$bad" >/dev/null
rc=0
skipped=$(INPUT_SKIP_ACTORS=agent run) || rc=$?
[ "$rc" -eq 1 ]
jq -e '(.ok | not) and all(.checks[]; .status == "skip")' <<<"$skipped" >/dev/null
rc=0
error=$(ENABLE_TITLE_LENGTH=unknown run) || rc=$?
[ "$rc" -eq 2 ]
jq -e 'any(.checks[]; .status == "error")' <<<"$error" >/dev/null
printf 'Preflight regression cases passed.\n'
