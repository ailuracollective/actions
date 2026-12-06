# Read-only PR preflight

Run `bash pull-request/preflight.sh [--json]` from a trusted copy of the Actions
revision selected by the destination workflow. Do not run a copy from the PR
head. The entry point calls the same validators as the composite action; it
does not call its comment writer, update GitHub, or replace hosted checks.

Supply the proposed `PR_TITLE`, `PR_BODY`, `PR_LABELS` (JSON array of
`{"name":"..."}` objects), `AUTHOR_LOGIN`, destination `GH_REPO`, and `BASE_SHA`
(40-character base commit). Use authenticated `gh` with read access and real
`jq`. Supply the effective `INPUT_APPROVED_LABEL`, `INPUT_TYPE_LABELS`, and
any overrides from the trusted workflow. Optional inputs map directly to
the checks: `INPUT_TITLE_TYPES`, `INPUT_TITLE_MIN`, `INPUT_TITLE_MAX`,
`INPUT_TEMPLATE_DIR`, `INPUT_DEFAULT_TEMPLATE`, `INPUT_LINKED_ISSUE_SOURCES`,
`INPUT_LINEAR_APPROVED_LABEL`, and `INPUT_SKIP_ACTORS`. If Linear is enabled,
pass its read credential through the environment, never as a command argument.

The corresponding `ENABLE_LINKED_ISSUE`, `ENABLE_TYPE_LABEL`,
`ENABLE_TITLE_LENGTH`, `ENABLE_TITLE_CONVENTIONAL`, and `ENABLE_BODY_STRUCTURE`
switches default to `true`; run the branch validator only when applicable
using `ENABLE_BRANCH_NAME=true`, `INPUT_BRANCH_TYPES` and `HEAD_REF`.
Inputs that cannot be resolved safely should be reported as unsupported by
the caller, not silently replaced with defaults.

Exit 0 means all applicable checks passed. Exit 1 means a rejection or no
positive verdict (including skips). Exit 2 means invalid input or an
incomplete validator run. Version 1 JSON contains `schema_version`, `ok`
and ordered `checks` entries (`id`, `status`, `message`). A linked issue
missing its approval label requires a maintainer; this script never adds it.
