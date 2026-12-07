#!/usr/bin/env bash
# Emits a stable cache key for the rust-code-analysis inputs and Rust source contents.
# Best-effort: on any error it emits no key, which disables cache for this run.
set -euo pipefail

# Only meaningful on pull_request, same as the analysis gate.
if [ "${GITHUB_EVENT_NAME:-}" != "pull_request" ]; then
  exit 0
fi

paths=${INPUT_PATHS:-crates}
excludes=${INPUT_EXCLUDES:-**/target/**}
out=${INPUT_OUTPUT_DIR:-target/rust-code-analysis}
cog=${INPUT_COGNITIVE_THRESHOLD:-150}
cyc=${INPUT_CYCLOMATIC_THRESHOLD:-200}
sloc=${INPUT_SLOC_THRESHOLD:-900}
mi=${INPUT_MAINTAINABILITY_THRESHOLD:--40}
custom=${INPUT_THRESHOLDS:-}

split_csv_space() {
  printf '%s\n' "$1" | tr ',' '\n' | tr '[:space:]' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d'
}

tmp=$(mktemp)
cleanup() { rm -f -- "$tmp" "$tmp.files"; }
trap cleanup EXIT

{
  printf 'version=1\n'
  printf 'paths=%s\n' "$paths"
  printf 'excludes=%s\n' "$excludes"
  printf 'output-dir=%s\n' "$out"
  printf 'cognitive=%s\n' "$cog"
  printf 'cyclomatic=%s\n' "$cyc"
  printf 'sloc=%s\n' "$sloc"
  printf 'mi=%s\n' "$mi"
  printf 'thresholds=%s\n' "$custom"
  if command -v rust-code-analysis-cli >/dev/null 2>&1; then
    rust-code-analysis-cli --version 2>/dev/null || true
  fi
} > "$tmp"

# Collect Rust source files under configured paths. Conservative: excludes not applied.
: > "$tmp.files"
while IFS= read -r p; do
  [ -n "$p" ] || continue
  if [ -f "$p" ]; then
    case "$p" in *.rs) printf '%s\n' "$p" >> "$tmp.files" ;; esac
  elif [ -d "$p" ]; then
    find "$p" -type f -name '*.rs' >> "$tmp.files" 2>/dev/null || true
  fi
done < <(split_csv_space "$paths")

if [ ! -s "$tmp.files" ]; then
  # No files to fingerprint; let analysis decide (it will skip/fail as appropriate).
  exit 0
fi

LC_ALL=C sort -u "$tmp.files" | while IFS= read -r f; do
  sha=$(sha256sum -- "$f" 2>/dev/null | awk '{print $1}')
  printf '%s  %s\n' "$sha" "$f"
done >> "$tmp"

key=$(sha256sum -- "$tmp" | awk '{print $1}')
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'key=rust-code-analysis-%s\n' "$key" >> "$GITHUB_OUTPUT"
fi
