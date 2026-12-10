#!/usr/bin/env bash
#
# Checks the model's graph against the pull request's diff before anything is
# drawn, so an invented component never reaches a reviewer as a confident
# diagram (SPEC-013, NFR-058). bash, git and jq only: no model, no network.
#
# Env: GRAPH_FILE, BASE_SHA, HEAD_SHA, GROUNDING_IGNORE (newline-separated bash
# patterns). Optional: GROUNDING_IGNORE_EXTRA (more patterns), GITHUB_OUTPUT.
# Prints one ::warning:: per finding and writes grounded=true or grounded=false.
# shellcheck disable=SC2016 # the jq programs are single-quoted on purpose.
set -euo pipefail

SHA_RE='^([0-9a-f]{40}|[0-9a-f]{64})$'
WARNING_PREFIX='::warning::PR Lens grounding check'
COMMENT_MARK='#'
# A variable saved with CRLF line endings would otherwise match nothing.
CARRIAGE_RETURN=$'\r'

# Every graph shape the checks rely on, over the whole file read as a stream:
# jq judges only the last document otherwise, and an earlier one could carry
# anything. `validate` already guarantees it, so a miss is a workflow fault.
GRAPH_SHAPE='length == 1 and (.[0] | type == "object" and (.nodes | type) == "array"
  and all(.nodes[]; type == "object" and (.files == null or ((.files | type) == "array"
    and all(.files[]; type == "object" and (.path | type) == "string")))))'

# enc: a model string is JSON-encoded, then escaped as the runner unescapes
# annotation data, so it can neither add a line nor forge a workflow command.
JQ_DEFS='
  def enc: tojson | gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A");
  def list: split("\u0000")[:-1];
  def lookup: reduce .[] as $p ({}; .[$p] = true);
  def paths: (.files // []) | map(.path);
'

# Checks a and b, one line per finding.
NODE_FINDINGS='
  ($changed | list | lookup) as $diff
  | ($tree | list | lookup) as $head
  | .nodes[] | . as $n | .delta as $d
  | if ($d == "added" or $d == "modified" or $d == "removed") then
      if (paths | any(. as $p | $diff | has($p))) then empty
      else "\($prefix) a: node \($n.id | enc) (\($d)) names no file this pull request changed." end
    elif $d == "unchanged" then
      paths[] | select(. as $p | $head | has($p) | not)
      | "\($prefix) b: node \($n.id | enc) names \(. | enc), which does not exist at the head commit."
    else
      "\($prefix) a: node \($n.id | enc) has delta \($d | enc), which is not added, modified, removed or unchanged."
    end'

# Changed files no node names, NUL-terminated, for the ignore filter.
UNNAMED_FILES='
  ([.nodes[] | paths[]] | lookup) as $named
  | ($changed | list)[] | select(in($named) | not) | . + "\u0000"'

CHECK_C_FINDINGS='
  $survivors | list[]
  | "\($prefix) c: \(enc) changed but no node names it and no ignore pattern matches it."'

fail() {
  echo "::error::$1"
  exit 1
}

require_env() {
  local v
  for v in GRAPH_FILE BASE_SHA HEAD_SHA GROUNDING_IGNORE; do
    [ -n "${!v:-}" ] || fail "${v} is required"
  done
  for v in BASE_SHA HEAD_SHA; do
    [[ "${!v}" =~ ${SHA_RE} ]] || fail "${v} must be a full lowercase commit SHA."
  done
  if [ ! -s "${GRAPH_FILE}" ] || ! jq -se "${GRAPH_SHAPE}" "${GRAPH_FILE}" >/dev/null 2>&1; then
    fail "GRAPH_FILE must be one JSON document with a nodes array whose files each have a string path."
  fi
}

# Git's own error text can quote a path, so it is never shown.
write_git_lists() { # directory
  git diff --name-only --no-renames -z "${BASE_SHA}...${HEAD_SHA}" -- >"$1/changed" 2>/dev/null \
    || fail "git diff could not read the changed files between BASE_SHA and HEAD_SHA."
  git ls-tree -r -z --name-only "${HEAD_SHA}" >"$1/tree" 2>/dev/null \
    || fail "git ls-tree could not list the files at HEAD_SHA."
}

read_patterns() {
  local line
  patterns=()
  while IFS= read -r line; do
    line="${line%"${CARRIAGE_RETURN}"}"
    if [[ -z "${line}" || "${line}" == "${COMMENT_MARK}"* ]]; then continue; fi
    patterns+=("${line}")
  done <<<"${GROUNDING_IGNORE}"$'\n'"${GROUNDING_IGNORE_EXTRA:-}"
}

# The right side of == inside [[ ]] is a pattern: no filename expansion, no
# word splitting, never run as code. Bash 4.1 and later also read extglob forms there.
ignored() {
  local pattern
  for pattern in ${patterns[@]+"${patterns[@]}"}; do
    # shellcheck disable=SC2053
    if [[ "$1" == ${pattern} ]]; then return 0; fi
  done
  return 1
}

filter_ignored() { # reads NUL-terminated paths on stdin
  local path
  while IFS= read -r -d '' path; do
    ignored "${path}" || printf '%s\0' "${path}"
  done
}

verdict() { # true|false
  printf 'grounded=%s\n' "$1" >>"${GITHUB_OUTPUT:-/dev/null}"
}

# jq's own error text can quote a model string, so it is never shown.
run_jq() { # directory, then jq arguments
  local dir="$1"
  shift
  jq --arg prefix "${WARNING_PREFIX}" --rawfile changed "${dir}/changed" --rawfile tree "${dir}/tree" "$@" 2>/dev/null \
    || fail "jq could not read GRAPH_FILE."
}

main() {
  local work count
  require_env
  # Global, so the EXIT trap still sees it after main returns.
  WORK_DIR="$(mktemp -d)"
  trap 'rm -rf "${WORK_DIR}"' EXIT
  work="${WORK_DIR}"
  write_git_lists "${work}"
  read_patterns

  run_jq "${work}" -r "${JQ_DEFS}${NODE_FINDINGS}" "${GRAPH_FILE}" >"${work}/report"
  run_jq "${work}" -j "${JQ_DEFS}${UNNAMED_FILES}" "${GRAPH_FILE}" >"${work}/unnamed"
  filter_ignored <"${work}/unnamed" >"${work}/survivors"
  run_jq "${work}" -nr --rawfile survivors "${work}/survivors" "${JQ_DEFS}${CHECK_C_FINDINGS}" >>"${work}/report"

  count="$(grep -c '' "${work}/report" || true)"
  cat "${work}/report"
  if [ "${count}" -eq 0 ]; then
    echo "PR Lens grounding checks passed."
    verdict true
    return
  fi
  echo "PR Lens grounding checks failed: ${count} finding(s)."
  verdict false
}

main
