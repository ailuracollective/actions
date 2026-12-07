#!/usr/bin/env bash
# Check: run rust-code-analysis-cli over the configured paths and enforce the thresholds.
# Invoked as analysis.sh from this action's manifest. Records a verdict and always exits 0;
# lib/report.sh fails the job.
set -euo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

prv_init rust-code-analysis
prv_gate 'pull_request' || exit 0

if [ "${INPUT_ENABLE_CACHE:-true}" = "true" ] && [ "${CACHE_HIT:-false}" = "true" ]; then
  prv_record skip 'No effective changes in Rust sources/inputs (cache hit); analysis skipped.'
  exit 0
fi

paths=${INPUT_PATHS:-crates}
excludes=${INPUT_EXCLUDES:-**/target/**}
out=${INPUT_OUTPUT_DIR:-target/rust-code-analysis}
cog=${INPUT_COGNITIVE_THRESHOLD:-150}
cyc=${INPUT_CYCLOMATIC_THRESHOLD:-200}
sloc=${INPUT_SLOC_THRESHOLD:-900}
mi=${INPUT_MAINTAINABILITY_THRESHOLD:--40}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    prv_error "$1 is not installed" "$1 could not be found on PATH. $2"
    prv_record fail "$1 is not installed."
    exit 0
  fi
}

require_number() {
  local name=$1 value=$2
  if ! printf '%s' "$value" | grep -qE '^-?[0-9]+([.][0-9]+)?$'; then
    prv_error "Invalid $name threshold" "The value '$value' is not a number. Fix: set '$name' to a numeric threshold."
    prv_record fail "Invalid $name threshold: '$value' is not numeric."
    exit 0
  fi
}

require_cmd jq 'Install jq so the analysis results can be read.'
require_cmd awk 'Install awk so the analysis thresholds can be compared.'
require_cmd rust-code-analysis-cli 'Install it with: cargo install rust-code-analysis-cli --locked'

require_number cognitive-threshold "$cog"
require_number cyclomatic-threshold "$cyc"
require_number sloc-threshold "$sloc"
require_number maintainability-threshold "$mi"

custom_exprs=()
custom_ops=()
custom_values=()
custom_labels=()
while IFS= read -r line; do
  [ -n "$line" ] || continue
  # Format: <json-path> <max|min> <number>
  # shellcheck disable=SC2206
  parts=($line)
  if [ "${#parts[@]}" -ne 3 ]; then
    prv_error 'Invalid thresholds entry' "Each thresholds line must be: <json-path> <max|min> <number>. Got: '$line'"
    prv_record fail "Invalid thresholds entry: '$line'."
    exit 0
  fi
  cpath=${parts[0]}
  cop=${parts[1]}
  cval=${parts[2]}
  case "$cpath" in
    .* ) ;;
    * ) cpath=".$cpath" ;;
  esac
  if ! printf '%s' "$cpath" | grep -qE '^\.[A-Za-z_][A-Za-z0-9_.]*$'; then
    prv_error 'Invalid thresholds path' "Metric path '$cpath' is not a safe jq path."
    prv_record fail "Invalid thresholds path: '$cpath'."
    exit 0
  fi
  case "$cop" in
    max|min) ;;
    *) prv_error 'Invalid thresholds operator' "Operator must be max or min, got '$cop' in '$line'."
       prv_record fail "Invalid thresholds operator '$cop' in '$line'."
       exit 0 ;;
  esac
  require_number "thresholds ($cpath $cop)" "$cval"
  custom_exprs+=("$cpath // null")
  custom_ops+=("$cop")
  custom_values+=("$cval")
  custom_labels+=("${cpath#.metrics.}")
done < <(printf '%s\n' "${INPUT_THRESHOLDS:-}" | tr ',' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d')

split_csv_space() {
  # Accept comma- or whitespace-separated input, one element per line, without glob expansion.
  # Trailing newline ensures the last line is read by `while IFS= read -r`.
  printf '%s\n' "$1" | tr ',' '\n' | tr '[:space:]' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d'
}

path_args=()
missing_paths=()
has_paths=0
while IFS= read -r p; do
  [ -n "$p" ] || continue
  has_paths=1
  path_args+=(-p "$p")
  if [ ! -e "$p" ]; then
    missing_paths+=("$p")
  fi
done < <(split_csv_space "$paths")

if [ "$has_paths" -eq 0 ]; then
  prv_error 'No paths configured' 'The paths input is empty. Fix: set paths to at least one file or directory to analyse.'
  prv_record fail 'No paths configured.'
  exit 0
fi

if [ "${#missing_paths[@]}" -gt 0 ]; then
  missing=$(printf '%s, ' "${missing_paths[@]}")
  missing=${missing%, }
  prv_error 'Configured path not found' "These paths do not exist: $missing. Fix: set paths to existing files/directories (relative to the workspace root) and make sure the repository is checked out before this action runs."
  prv_record fail "Configured path not found: $missing."
  exit 0
fi

exclude_args=()
while IFS= read -r x; do
  [ -n "$x" ] || continue
  exclude_args+=(-X "$x")
done < <(split_csv_space "$excludes")

# Fast path: skip the expensive CLI run when there are clearly no Rust sources under the configured
# paths. This is conservative (excludes are not applied here) to avoid false skips.
has_rs=0
for arg in "${path_args[@]}"; do
  if [ "$arg" = "-p" ]; then continue; fi
  if [ -f "$arg" ]; then
    case "$arg" in
      *.rs) has_rs=1; break ;;
    esac
  elif [ -d "$arg" ]; then
    if find "$arg" -type f -name '*.rs' -print -quit | grep -q .; then
      has_rs=1
      break
    fi
  fi
done
if [ "$has_rs" -eq 0 ]; then
  prv_record skip "No Rust source files (.rs) found under configured paths. Analysis skipped."
  exit 0
fi

rm -rf -- "$out"
mkdir -p "$out"

cli_log=$(mktemp)
if ! rust-code-analysis-cli -m -O json --pr -o "$out" "${path_args[@]}" "${exclude_args[@]}" >"$cli_log" 2>&1; then
  detail=$(tail -c 2000 "$cli_log" | tr '\n' ' ' | tr -d '\r' | sed -E -e 's/[[:space:]]+/ /g' -e 's/^ //' -e 's/ $//')
  [ -n "$detail" ] || detail='no output captured'
  prv_error 'rust-code-analysis-cli failed' "rust-code-analysis-cli did not complete successfully. Output (tail): $detail"
  prv_record fail "rust-code-analysis-cli failed to run. Output (tail): $detail"
  rm -f -- "$cli_log"
  exit 0
fi
rm -f -- "$cli_log"

json_files=()
while IFS= read -r -d '' file; do
  json_files+=("$file")
done < <(find "$out" -type f -name '*.json' -print0)

if [ "${#json_files[@]}" -eq 0 ]; then
  prv_error 'No metrics produced' "rust-code-analysis-cli completed but produced no JSON metrics under '$out'. Check paths/excludes and that the tool version supports the configured options."
  prv_record fail "No metrics JSON files were produced under '$out'."
  exit 0
fi

metric_number() {
  # Prints the numeric value, or prints nothing and returns 3 when the metric is absent.
  # Returns 1 when the metric exists but is not numeric (schema/data error).
  local file=$1 expr=$2 label=$3
  local value
  value=$(jq -r "$expr" < "$file" 2>/dev/null) || value=''
  if [ -z "$value" ] || [ "$value" = "null" ]; then
    return 3
  fi
  if ! printf '%s' "$value" | grep -qE '^-?[0-9]+([.][0-9]+)?$'; then
    printf '%s\n' "metric '$label' is not numeric in $(basename "$file") (value: '$value')"
    return 1
  fi
  printf '%s\n' "$value"
  return 0
}

check_metric_max() { # <file> <expr> <label> <threshold> <display> <result_var_name>
  local file=$1 expr=$2 label=$3 threshold=$4 display=$5
  local value rc
  value=$(metric_number "$file" "$expr" "$label") && rc=0 || rc=$?
  if [ "$rc" -eq 3 ]; then
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    prv_error 'Unreadable metrics' "$value"
    prv_record fail "Unreadable metrics: $value"
    exit 0
  fi
  checked_metrics=$((checked_metrics + 1))
  if awk "BEGIN {exit !($value > $threshold)}"; then
    file_viol="${file_viol} ${display}=${value}>${threshold}"
  fi
}

check_metric_min() { # <file> <expr> <label> <threshold> <display>
  local file=$1 expr=$2 label=$3 threshold=$4 display=$5
  local value rc
  value=$(metric_number "$file" "$expr" "$label") && rc=0 || rc=$?
  if [ "$rc" -eq 3 ]; then
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    prv_error 'Unreadable metrics' "$value"
    prv_record fail "Unreadable metrics: $value"
    exit 0
  fi
  checked_metrics=$((checked_metrics + 1))
  if awk "BEGIN {exit !($value < $threshold)}"; then
    file_viol="${file_viol} ${display}=${value}<${threshold}"
  fi
}

violations=0
details=''
analyzed=0
checked_metrics=0
for file in "${json_files[@]}"; do
  analyzed=$((analyzed + 1))
  file_viol=''
  rel=$(basename "$file")

  # Default checks (backward compatible). Metrics absent in a given JSON object are skipped so the
  # action works with rust-code-analysis outputs that don't carry every metric.
  check_metric_max "$file" '.metrics.cognitive.sum // null' 'cognitive.sum' "$cog" 'cognitive'
  check_metric_max "$file" '.metrics.cyclomatic.sum // null' 'cyclomatic.sum' "$cyc" 'cyclomatic'
  check_metric_max "$file" '.metrics.loc.sloc // null' 'loc.sloc' "$sloc" 'sloc'
  check_metric_min "$file" '.metrics.mi.mi_original // null' 'mi.mi_original' "$mi" 'maintainability'

  i=0
  while [ "$i" -lt "${#custom_exprs[@]}" ]; do
    if [ "${custom_ops[$i]}" = "max" ]; then
      check_metric_max "$file" "${custom_exprs[$i]}" "${custom_labels[$i]}" "${custom_values[$i]}" "${custom_labels[$i]}"
    else
      check_metric_min "$file" "${custom_exprs[$i]}" "${custom_labels[$i]}" "${custom_values[$i]}" "${custom_labels[$i]}"
    fi
    i=$((i + 1))
  done

  if [ -n "$file_viol" ]; then
    violations=1
    details="${details} ${rel}:${file_viol};"
  fi
done

if [ "$checked_metrics" -eq 0 ]; then
  prv_error 'No known metrics found' "JSON metrics were produced, but none of the configured metrics were present in the ${analyzed} file(s). Check the tool output format and threshold configuration."
  prv_record fail "No configured metrics were found in ${analyzed} JSON metric file(s)."
  exit 0
fi

if [ "$violations" -ne 0 ]; then
  prv_record fail "Threshold violations in ${analyzed} file(s):${details}"
  exit 0
fi

if [ "${INPUT_ENABLE_CACHE:-true}" = "true" ] && [ -n "${CACHE_DIR:-}" ]; then
  mkdir -p -- "$CACHE_DIR"
  printf 'pass\n' > "$CACHE_DIR/pass"
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'save_cache=true\n' >> "$GITHUB_OUTPUT"
fi
prv_record pass "All configured thresholds passed (${analyzed} JSON metric file(s) analysed, ${checked_metrics} metric check(s) evaluated)."
