#!/usr/bin/env bash
# Check: run rust-code-analysis-cli over the configured paths and enforce the thresholds.
# Invoked as analysis.sh from this action's manifest. Records a verdict and always exits 0;
# lib/report.sh fails the job.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

prv_init rust-code-analysis

paths=${INPUT_PATHS:-crates}
excludes=${INPUT_EXCLUDES:-**/target/**}
out=${INPUT_OUTPUT_DIR:-target/rust-code-analysis}
cog=${INPUT_COGNITIVE_THRESHOLD:-150}
cyc=${INPUT_CYCLOMATIC_THRESHOLD:-200}
sloc=${INPUT_SLOC_THRESHOLD:-900}
mi=${INPUT_MAINTAINABILITY_THRESHOLD:--40}

if ! command -v rust-code-analysis-cli >/dev/null 2>&1; then
  prv_error 'rust-code-analysis-cli is not installed' \
    'rust-code-analysis-cli could not be found on PATH. Install it with `cargo install rust-code-analysis-cli --locked`.'
  prv_record fail 'rust-code-analysis-cli is not installed.'
  exit 0
fi

rm -rf "$out"
mkdir -p "$out"

path_args=()
for p in $(printf '%s' "$paths" | tr ',' ' '); do
  [ -n "$p" ] && path_args+=(-p "$p")
done
exclude_args=()
for x in $(printf '%s' "$excludes" | tr ',' ' '); do
  [ -n "$x" ] && exclude_args+=(-X "$x")
done

if ! rust-code-analysis-cli -m -O json --pr -o "$out" "${path_args[@]}" "${exclude_args[@]}" >/dev/null 2>&1; then
  prv_error 'rust-code-analysis-cli failed' 'rust-code-analysis-cli did not complete successfully.'
  prv_record fail 'rust-code-analysis-cli failed to run.'
  exit 0
fi

violations=0
details=''
while IFS= read -r -d '' file; do
  cognitive=$(jq -r '.metrics.cognitive.sum // 0' "$file")
  cyclomatic=$(jq -r '.metrics.cyclomatic.sum // 0' "$file")
  sloc_val=$(jq -r '.metrics.loc.sloc // 0' "$file")
  mi_val=$(jq -r '.metrics.mi.mi_original // 0' "$file")
  file_viol=''
  if awk "BEGIN {exit !($cognitive > $cog)}"; then file_viol="${file_viol} cognitive=${cognitive}>${cog}"; fi
  if awk "BEGIN {exit !($cyclomatic > $cyc)}"; then file_viol="${file_viol} cyclomatic=${cyclomatic}>${cyc}"; fi
  if awk "BEGIN {exit !($sloc_val > $sloc)}"; then file_viol="${file_viol} sloc=${sloc_val}>${sloc}"; fi
  if awk "BEGIN {exit !($mi_val < $mi)}"; then file_viol="${file_viol} maintainability=${mi_val}<${mi}"; fi
  if [ -n "$file_viol" ]; then
    violations=1
    details="${details} ${file}:${file_viol};"
  fi
done < <(find "$out" -name '*.json' -print0)

if [ "$violations" -ne 0 ]; then
  prv_record fail "Threshold violations:${details}"
  exit 0
fi

prv_record pass 'All configured thresholds passed.'