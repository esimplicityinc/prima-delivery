#!/usr/bin/env bats
#
# ground.sh against SPEC-013 and NFR-058. Each test builds a real git
# repository with a base and a head commit, so git diff and git ls-tree are the
# real ones. Test names start with their G-id from the SPEC-013 feature file.

# shellcheck disable=SC2030,SC2031,SC2034,SC2016,SC2153
# SC2030/31: each @test runs in its own subshell, so exported overrides never leak.
# SC2034: GROUNDING_IGNORE is exported by the helper's setup. SC2016: the single
# quotes hold text that must reach the script or the workflow grep unexpanded.
# SC2153: GROUND is the helper's script path, not a misspelt ground().
load ground_helper

# --- check a: changed nodes name a changed file ---------------------------------

@test "G01 a graph whose every node is backed by the diff passes" {
  put src/a.ts old
  put src/old.ts
  put infra/db.tf
  base_here
  put src/a.ts new
  drop src/old.ts
  head_here
  graph_of "$(node a modified src/a.ts)" "$(node old removed src/old.ts)" "$(node db unchanged infra/db.tf)"
  ground_fresh
  expect_grounded
  printf '%s\n' "${output}" | grep -qxF "PR Lens grounding checks passed."
}

@test "G02 a changed node that names no changed file fails check a" {
  local case delta files
  put src/a.ts old
  base_here
  put src/a.ts new
  head_here
  for case in "added src/b.ts" "modified" "removed src/a.ts.bak" "renamed src/a.ts"; do
    echo "case: ${case}"
    delta="${case%% *}"
    files="${case#"${delta}"}"
    # shellcheck disable=SC2086
    graph_of "$(node x "${delta}" ${files}) " "$(node a modified src/a.ts)"
    ground_fresh
    expect_ungrounded a 1
    printf '%s\n' "${output}" | grep -F "${WARNING_PREFIX} a:" | grep -qF '"x"'
  done
}

@test "G03 both sides of a rename count as changed" {
  put src/old.ts same
  base_here
  drop src/old.ts
  put src/new.ts same
  head_here
  graph_of "$(node old removed src/old.ts)" "$(node new added src/new.ts)"
  ground_fresh
  expect_grounded
}

@test "G04 the diff is taken against the merge base, not the base tip" {
  put src/a.ts old
  base_here
  local fork="${BASE_SHA}"
  "${REAL_GIT}" -C "${REPO_DIR}" checkout --quiet -b feature
  put src/a.ts new
  head_here
  "${REAL_GIT}" -C "${REPO_DIR}" checkout --quiet main
  put src/base-only.ts
  base_here
  [ "${BASE_SHA}" != "${fork}" ]
  graph_of "$(node a modified src/a.ts)"
  ground_fresh
  expect_grounded
  ! printf '%s\n' "${output}" | grep -qF base-only || { echo "base-only.ts was named: ${output}"; return 1; }
}

@test "G13 paths with spaces and non-ASCII bytes compare exactly" {
  local path
  put keep
  base_here
  for path in "src/my file.ts" "src/caf$(printf '\303\251')/$(printf '\346\227\245\346\234\254').ts"; do
    echo "case: ${path}"
    new_repo
    put keep
    base_here
    put "${path}"
    head_here
    graph_of "$(node x modified "${path}")"
    ground_fresh
    expect_grounded
  done
}

@test "G14 a missing or malformed delta fails check a" {
  local json
  put src/a.ts old
  base_here
  put src/a.ts new
  head_here
  for json in \
    '{"id":"x","files":[{"path":"src/a.ts"}]}' \
    '{"id":"x","delta":null,"files":[{"path":"src/a.ts"}]}' \
    '{"id":"x","delta":1,"files":[{"path":"src/a.ts"}]}' \
    '{"id":"x","delta":"MODIFIED","files":[{"path":"src/a.ts"}]}'; do
    echo "case: ${json}"
    graph_of "${json}"
    ground_fresh
    expect_ungrounded a 1
    printf '%s\n' "${output}" | grep -F "${WARNING_PREFIX} a:" | grep -qF '"x"'
  done
}

# --- check b: unchanged nodes name real files -----------------------------------

@test "G05 unchanged nodes are checked against the head commit" {
  local case words
  put infra/db.tf
  base_here
  put src/a.ts
  head_here
  for case in "true 0 infra/db.tf" "false 1 infra/gone.tf" "true 0"; do
    echo "case: ${case}"
    read -r -a words <<<"${case}"
    set -- "${words[@]}"
    graph_of "$(node ctx unchanged "${@:3}")" "$(node a added src/a.ts)"
    ground_fresh
    if [ "$1" = true ]; then expect_grounded; else expect_ungrounded b "$2"; fi
  done
}

@test "G15 an unchanged node naming a directory or an empty path fails check b" {
  local path
  put infra/db.tf
  base_here
  put src/a.ts
  head_here
  for path in infra . "" infra/; do
    echo "case: [${path}]"
    graph_of "$(node ctx unchanged "${path}")" "$(node a added src/a.ts)"
    ground_fresh
    expect_ungrounded b 1
  done
}

# --- check c: every changed file is drawn or ignored ----------------------------

@test "G06 a changed file no node names must match the ignore list" {
  local case file ignore expect
  for case in \
    "src/a.test.ts default true" \
    ".github/pr-lens-cli/package-lock.json default true" \
    "stack-tests/features/x.feature default true" \
    "src/b.ts default false" \
    "package-lock.json nothing-matches-this false"; do
    echo "case: ${case}"
    read -r file ignore expect <<<"${case}"
    new_repo
    put src/a.ts old
    base_here
    put src/a.ts new
    put "${file}"
    head_here
    graph_of "$(node a modified src/a.ts)"
    if [ "${ignore}" = default ]; then GROUNDING_IGNORE="$(default_ignore)"; else GROUNDING_IGNORE="${ignore}"; fi
    ground_fresh
    if [ "${expect}" = true ]; then expect_grounded; else expect_ungrounded c 1; fi
  done
}

@test "G16 the empty cases are defined" {
  put src/a.ts old
  put infra/db.tf
  base_here
  # an empty diff with only unchanged nodes is grounded
  head_here
  graph_of "$(node db unchanged infra/db.tf)"
  ground_fresh
  expect_grounded
  # an empty diff with a changed node fails check a
  graph_of "$(node x modified src/a.ts)"
  ground_fresh
  expect_ungrounded a 1 c 0
  # an empty nodes array gives one check c failure per changed file
  put src/a.ts new
  put src/b.ts
  head_here
  base_here_prev() { BASE_SHA="$("${REAL_GIT}" -C "${REPO_DIR}" rev-parse HEAD~1)"; export BASE_SHA; }
  base_here_prev
  graph_of
  ground_fresh
  expect_ungrounded c 2 a 0 b 0
  # and none when the ignore list covers every changed file
  GROUNDING_IGNORE="src/*"
  ground_fresh
  expect_grounded
}

@test "G07 every failure is reported, not only the first" {
  put keep
  base_here
  put src/c1.ts
  put src/c2.ts
  put src/c3.ts
  head_here
  graph_of "$(node x1 modified src/none1.ts)" "$(node x2 added src/none2.ts)" "$(node ctx unchanged infra/gone.tf)"
  ground_fresh
  expect_ungrounded a 2 b 1 c 3
  expect_eq 6 "$(count_lines '^::warning::' "${output}")" "warning lines"
  printf '%s\n' "${output}" | grep -qxF "PR Lens grounding checks failed: 6 finding(s)."
}

@test "G17 a graph whose nodes or paths have the wrong type is a workflow fault" {
  local json
  put keep
  base_here
  put src/a.ts
  head_here
  for json in \
    '{"nodes":[{"id":"x","delta":"modified","files":[{"path":7}]}]}' \
    '{"nodes":[{"id":"x","delta":"modified","files":[{}]}]}' \
    '{"nodes":[{"id":"x","delta":"modified","files":"src/a.ts"}]}' \
    '{"nodes":[{"id":"x","delta":"modified","files":false}]}' \
    '{"nodes":["x"]}' \
    $'{"nodes":[{"id":"x","delta":"added","files":"zz-model-text"}]}\n{"nodes":[{"id":"a","delta":"added","files":[{"path":"src/a.ts"}]}]}'; do
    echo "case: ${json}"
    raw_graph "${json}"
    ground_fresh
    expect_fault GRAPH_FILE
    expect_eq 0 "$(count_lines 'zz-model-text|jq: ' "${output}")" "lines carrying jq's own error text"
  done
}

# --- hostile model strings and faults -------------------------------------------

@test "G08 a model-sourced id or path cannot forge a workflow command" {
  local line
  put keep
  base_here
  put src/a.ts
  head_here
  graph_of \
    "$(node $'x\n::error::forged' unchanged 'y%0A::set-output name=grounded::true')" \
    "$(node 'n%0Aq' modified src/nothing.ts)" \
    "$(node ok added src/a.ts)"
  ground_fresh
  expect_ungrounded a 1 b 1 c 0
  while IFS= read -r line; do
    case "${line}" in
      "::"*) case "${line}" in "${WARNING_PREFIX}"*) ;; *) echo "stray workflow command: ${line}"; return 1 ;; esac ;;
      "PR Lens grounding checks failed: 2 finding(s).") ;;
      *) echo "unexpected line: ${line}"; return 1 ;;
    esac
  done <<<"${output}"
  printf '%s\n' "${output}" | grep -qF '"x\n::error::forged"'
  printf '%s\n' "${output}" | grep -qF '"y%250A::set-output name=grounded::true"'
  printf '%s\n' "${output}" | grep -qF '"n%250Aq"'
  ! printf '%s\n' "${output}" | grep -qF '%0A' || { echo "an unescaped %0A is in the output: ${output}"; return 1; }
}

@test "G09 a workflow fault fails the step before any verdict" {
  local case
  put keep
  base_here
  put src/a.ts
  head_here
  graph_of "$(node a added src/a.ts)"

  expect_fault_with() { # what, then env assignments and one expected text
    local expected="$1"
    shift
    : >"${GITHUB_OUTPUT}"
    run env "$@" bash -c 'cd "$1" && exec bash "$2"' _ "${REPO_DIR}" "${GROUND}"
    expect_fault "${expected}"
  }

  for case in GRAPH_FILE GROUNDING_IGNORE BASE_SHA HEAD_SHA; do
    echo "case: ${case} unset"
    expect_fault_with "::error::${case} is required" -u "${case}"
    echo "case: ${case} empty"
    expect_fault_with "::error::${case} is required" "${case}="
  done
  echo "case: BASE_SHA main"
  expect_fault_with BASE_SHA BASE_SHA=main
  echo "case: HEAD_SHA 39 hex"
  expect_fault_with HEAD_SHA "HEAD_SHA=${HEAD_SHA%?}"
  echo "case: GRAPH_FILE not json"
  printf 'not json\n' >"${BATS_TEST_TMPDIR}/bad.json"
  expect_fault_with GRAPH_FILE "GRAPH_FILE=${BATS_TEST_TMPDIR}/bad.json"
  echo "case: GRAPH_FILE no nodes array"
  printf '{"title":"x"}\n' >"${BATS_TEST_TMPDIR}/bad.json"
  expect_fault_with GRAPH_FILE "GRAPH_FILE=${BATS_TEST_TMPDIR}/bad.json"
  echo "case: GRAPH_FILE missing"
  expect_fault_with GRAPH_FILE "GRAPH_FILE=${BATS_TEST_TMPDIR}/absent.json"
  echo "case: GRAPH_FILE empty"
  : >"${BATS_TEST_TMPDIR}/bad.json"
  expect_fault_with GRAPH_FILE "GRAPH_FILE=${BATS_TEST_TMPDIR}/bad.json"
  echo "case: HEAD_SHA names a commit the repository lacks"
  expect_fault_with "git diff" "HEAD_SHA=$(printf '1%.0s' $(seq 1 40))"
  ! printf '%s\n' "${output}" | grep -qiE 'fatal|bad object|unknown revision' || { echo "git's own message leaked: ${output}"; return 1; }
}

@test "G18 a hostile path in the graph or the diff is only ever data" {
  local path
  for path in "-rf" "--output=pwned" ":(glob)src/*.ts" ":!src/a.ts" $'src/a\nb.ts' '$(touch pwned).ts'; do
    echo "case: [${path}]"
    new_repo
    put keep
    base_here
    put "${path}"
    head_here
    graph_of "$(node x modified "${path}")"
    ground_fresh
    expect_grounded
    expect_not_in_git_args "${path}"
    [ ! -e "${REPO_DIR}/pwned" ]
  done
  ! grep -qE '(^|[^[:alnum:]_])eval([^[:alnum:]_]|$)' "${GROUND}" || { echo "ground.sh uses eval"; return 1; }
}

@test "G19 an ignore pattern is data, never code and never a filename expansion" {
  local case file ignore expect
  for case in "x|src/* x|false" "b.ts|*|true" 'b.ts|$(touch pwned)|false' 'b.ts|`touch pwned`|false' "b.ts|# *|false" "#b.ts|#*|false"; do
    echo "case: ${case}"
    IFS='|' read -r file ignore expect <<<"${case}"
    new_repo
    put src/a.ts old
    base_here
    put src/a.ts new
    put "${file}"
    head_here
    graph_of "$(node a modified src/a.ts)"
    GROUNDING_IGNORE="${ignore}"
    ground_fresh
    if [ "${expect}" = true ]; then expect_grounded; else expect_ungrounded c 1; fi
    [ ! -e "${REPO_DIR}/pwned" ]
  done
}

@test "G20 a repository extends the ignore list with a variable and no code change" {
  extra_case() { # file extra expect (extra "<unset>" leaves the variable unset)
    echo "case: file=[$1] extra=[$2] expect=$3"
    new_repo
    put src/a.ts old
    base_here
    put src/a.ts new
    put "$1"
    head_here
    graph_of "$(node a modified src/a.ts)"
    if [ "$2" = "<unset>" ]; then unset GROUNDING_IGNORE_EXTRA; else export GROUNDING_IGNORE_EXTRA="$2"; fi
    ground_fresh
    if [ "$3" = true ]; then expect_grounded; else expect_ungrounded c 1; fi
  }
  extra_case spec/a_spec.rb "<unset>" false
  extra_case spec/a_spec.rb "" false
  extra_case spec/a_spec.rb "spec/*" true
  extra_case spec/a_spec.rb $'other/*\nspec/*' true
  extra_case src/b.ts "spec/*" false
  extra_case package-lock.json "spec/*" true
  extra_case q/b.ts $'q/*\r\nspec/*\r' true
}

@test "G21 only the grounded verdict reaches GITHUB_OUTPUT" {
  put keep
  base_here
  put src/a.ts
  head_here
  graph_of "$(node $'x\ngrounded=true' modified src/none.ts)" "$(node a added src/a.ts)"
  ground_fresh
  expect_ungrounded a 1
  expect_eq 1 "$(wc -l <"${GITHUB_OUTPUT}" | tr -d ' ')" "lines in GITHUB_OUTPUT"
}

@test "G10 the checks call no model and touch no network" {
  put src/a.ts old
  base_here
  put src/a.ts new
  head_here
  graph_of "$(node a modified src/a.ts)"
  ground_fresh
  expect_grounded
  graph_of "$(node x modified src/none.ts)"
  ground_fresh
  expect_ungrounded a 1
  [ -s "${GIT_SPY_SUBCOMMANDS}" ]
  expect_eq 0 "$(count_lines "^(${NETWORK_SUBCOMMANDS})\$" "$(cat "${GIT_SPY_SUBCOMMANDS}")")" "network git subcommands"
  # Command position only: the warning texts say "node" in plain English.
  ! grep -qE '(^|[;&|(]|[$][(])[[:space:]]*(curl|wget|gh|node)[[:space:]]' "${GROUND}" || { echo "ground.sh calls a network or model tool"; return 1; }
}

@test "G11 the checks are fast on a large change" {
  local i start
  put keep
  base_here
  for ((i = 0; i < LARGE_DIFF_FILES - 100; i++)); do put "src/f${i}.ts"; done
  for ((i = 0; i < 100; i++)); do put "src/t${i}.test.ts"; done
  head_here
  : >"${BATS_TEST_TMPDIR}/nodes"
  for ((i = 0; i < LARGE_GRAPH_NODES; i++)); do
    node "n${i}" added "src/f$((3 * i)).ts" "src/f$((3 * i + 1)).ts" "src/f$((3 * i + 2)).ts" >>"${BATS_TEST_TMPDIR}/nodes"
  done
  jq -sc '{nodes: .}' "${BATS_TEST_TMPDIR}/nodes" >"${GRAPH_FILE}"
  start="${SECONDS}"
  ground_fresh
  expect_grounded
  [ $((SECONDS - start)) -lt "${SLOW_LIMIT_SECONDS}" ] || { echo "took $((SECONDS - start)) s"; return 1; }
}

# --- the workflow and the script keep to the trust boundary ---------------------

@test "G12 the workflow wires the gate inside the trust boundary" {
  local validate ground render draw_perms
  validate="$(grep -n 'name: Validate the graph' "${WORKFLOW}" | cut -d: -f1)"
  ground="$(grep -n 'id: ground' "${WORKFLOW}" | cut -d: -f1)"
  render="$(grep -n 'name: Render the diagrams' "${WORKFLOW}" | cut -d: -f1)"
  [ -n "${validate}" ] && [ -n "${ground}" ] && [ -n "${render}" ]
  [ "${validate}" -lt "${ground}" ] && [ "${ground}" -lt "${render}" ]
  grep -qF 'GROUNDING_IGNORE: ${{ env.PR_LENS_GROUNDING_IGNORE }}' "${WORKFLOW}"
  grep -qF 'GROUNDING_IGNORE_EXTRA: ${{ env.PR_LENS_GROUNDING_IGNORE_EXTRA }}' "${WORKFLOW}"
  grep -qF 'PR_LENS_GROUNDING_IGNORE_EXTRA: ${{ vars.PR_LENS_GROUNDING_IGNORE_EXTRA }}' "${WORKFLOW}"
  grep -qF 'grounded: ${{ steps.ground.outputs.grounded }}' "${WORKFLOW}"
  expect_eq 2 "$(grep -cF "if: steps.ground.outputs.grounded == 'true'" "${WORKFLOW}")" "render and upload conditions"
  expect_eq 2 "$(grep -cF "if: needs.draw.outputs.grounded == 'true'" "${WORKFLOW}")" "download and publish conditions"
  grep -qF 'GROUNDED: ${{ needs.draw.outputs.grounded }}' "${WORKFLOW}"
  grep -qF 'RUN_ID: ${{ github.run_id }}' "${WORKFLOW}"
  draw_perms="$(awk '/^  draw:/ { on = 1 } /^  publish:/ { on = 0 } on && /^    permissions:/ { p = 1; next } p && /^      / { print; next } p { exit }' "${WORKFLOW}")"
  expect_eq "      contents: read" "${draw_perms}" "draw permissions"
  grep -qF 'contents: write' "${WORKFLOW}"
  grep -qF 'pull-requests: write' "${WORKFLOW}"
  ! grep -qE 'package-lock|go\.sum|\*\.lock|\*\.test\.|esimplicityinc|katalyst|github\.com/' "${GROUND}" || { echo "ground.sh holds a pattern or an org, repo or URL literal"; return 1; }
}
