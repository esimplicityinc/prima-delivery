# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154
# SC2034: constants are read by ground.bats. SC2154: bats sets status and output.
#
# Helpers for ground.bats, loaded with `load ground_helper`. Every test builds a
# real git repository with a base commit and a head commit, so git diff and
# git ls-tree are the real ones. tests/wrap/ground/git logs every git call.
# Assertions use `[ ]`, never `[[ ]]`: bash 3.2 does not stop a test on a
# failed `[[ ]]` that is not the last command.

TESTS_DIR="${BATS_TEST_DIRNAME}"
GROUND="${TESTS_DIR}/../ground.sh"
WORKFLOW="${TESTS_DIR}/../../../workflows/pr-lens.yml"
REAL_GIT="$(command -v git)"
SLOW_LIMIT_SECONDS=30
LARGE_DIFF_FILES=1000
LARGE_GRAPH_NODES=300
NETWORK_SUBCOMMANDS='fetch|ls-remote|push|clone|pull'
WARNING_PREFIX="::warning::PR Lens grounding check"

REPO_DIR=""

setup() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
  export GIT_SPY_REAL="${REAL_GIT}" GIT_SPY_ARGS="${BATS_TEST_TMPDIR}/git.args" GIT_SPY_SUBCOMMANDS="${BATS_TEST_TMPDIR}/git.subcommands"
  export PATH="${TESTS_DIR}/wrap/ground:${PATH}"
  export GRAPH_FILE="${BATS_TEST_TMPDIR}/graph.json" GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/github_output"
  export GROUNDING_IGNORE
  GROUNDING_IGNORE="$(default_ignore)"
  unset GROUNDING_IGNORE_EXTRA
  new_repo
}

# The default list lives in the workflow, so the tests use what ships.
default_ignore() {
  awk '/^  PR_LENS_GROUNDING_IGNORE: \|-$/ { on = 1; next } on && /^    / { sub(/^    /, ""); print; next } on { exit }' "${WORKFLOW}"
}

# --- repository -----------------------------------------------------------------

new_repo() {
  REPO_DIR="$(mktemp -d "${BATS_TEST_TMPDIR}/repo.XXXXXX")"
  "${REAL_GIT}" -C "${REPO_DIR}" init --quiet
  "${REAL_GIT}" -C "${REPO_DIR}" checkout --quiet -b main
  put zzz
  : >"${GIT_SPY_ARGS}"
  : >"${GIT_SPY_SUBCOMMANDS}"
}

put() { # path [content]
  mkdir -p "$(dirname "${REPO_DIR}/$1")"
  printf '%s\n' "${2:-content of $1}" >"${REPO_DIR}/$1"
}

drop() { rm -f "${REPO_DIR}/$1"; }

snapshot() { # message
  "${REAL_GIT}" -C "${REPO_DIR}" add -A
  "${REAL_GIT}" -C "${REPO_DIR}" commit --quiet --allow-empty -m "$1"
  "${REAL_GIT}" -C "${REPO_DIR}" rev-parse HEAD
}

base_here() { BASE_SHA="$(snapshot base)"; export BASE_SHA; }
head_here() { HEAD_SHA="$(snapshot head)"; export HEAD_SHA; }

# --- graph ----------------------------------------------------------------------

node() { # id delta [path...]
  local id="$1" delta="$2"
  shift 2
  jq -nc --arg id "${id}" --arg d "${delta}" '{id: $id, delta: $d, files: ($ARGS.positional | map({path: .}))}' --args -- "$@"
}

graph_of() { printf '%s\n' "$@" | jq -nc '{nodes: [inputs]}' >"${GRAPH_FILE}"; }

raw_graph() { printf '%s\n' "$1" >"${GRAPH_FILE}"; }

# --- running and asserting ------------------------------------------------------

ground() { (cd "${REPO_DIR}" && bash "${GROUND}"); }

ground_fresh() { # run, with a clean output file
  : >"${GITHUB_OUTPUT}"
  run ground
}

count_lines() { printf '%s\n' "$2" | grep -cE -- "$1" || true; }

warnings_of() { count_lines "^${WARNING_PREFIX} $1:" "${output}"; }

expect_eq() { # expected actual what
  if [ "$1" != "$2" ]; then
    echo "expected [$1] for $3, got [$2]"
    return 1
  fi
}

expect_verdict() { # true|false
  expect_eq "grounded=$1" "$(cat "${GITHUB_OUTPUT}")" "GITHUB_OUTPUT"
}

expect_grounded() {
  [ "${status}" -eq 0 ] || { echo "exit ${status}: ${output}"; return 1; }
  expect_verdict true
  expect_eq 0 "$(count_lines '^::warning::' "${output}")" "warning lines"
}

expect_ungrounded() { # [check letter and count pairs: a 1 b 0 c 2]
  [ "${status}" -eq 0 ] || { echo "exit ${status}: ${output}"; return 1; }
  expect_verdict false
  while [ "$#" -gt 1 ]; do
    expect_eq "$2" "$(warnings_of "$1")" "check $1 warnings"
    shift 2
  done
}

# Exactly one ::error::, naming what the caller says, and no verdict.
expect_fault() { # text the error line must contain
  [ "${status}" -eq 1 ] || { echo "expected exit 1, got ${status}: ${output}"; return 1; }
  expect_eq 1 "$(count_lines '^::error::' "${output}")" "::error:: lines"
  expect_eq 0 "$(count_lines '^::warning::' "${output}")" "::warning:: lines"
  printf '%s\n' "${output}" | grep -F '::error::' | grep -qF -- "$1" || { echo "::error:: line lacks [$1]: ${output}"; return 1; }
  [ ! -s "${GITHUB_OUTPUT}" ] || { echo "GITHUB_OUTPUT is not empty: $(cat "${GITHUB_OUTPUT}")"; return 1; }
}

# True when no git call had this exact argument.
expect_not_in_git_args() { # value
  jq -e -n --rawfile log "${GIT_SPY_ARGS}" --arg v "$1" '($log | split("\u0000")) | index($v) == null' >/dev/null \
    || { echo "git was handed the argument [$1]"; return 1; }
}
