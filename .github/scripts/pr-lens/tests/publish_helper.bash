# shellcheck shell=bash
# shellcheck disable=SC2034 # constants and state are read by publish.bats
#
# Helpers for publish.bats, loaded with `load publish_helper`.
# The remote is a local bare repo: a GIT_CONFIG_GLOBAL insteadOf rule maps the
# token-bearing github.com URL the script builds onto file://<bare>, so the
# script runs unmodified. tests/wrap/git logs every git call publish.sh makes.
# Assertions use `[ ]`, never `[[ ]]`: bash 3.2 does not stop a test on a
# failed `[[ ]]` that is not the last command.

TESTS_DIR="${BATS_TEST_DIRNAME}"
SCRIPT="${TESTS_DIR}/../publish.sh"
FIXTURES="${TESTS_DIR}/fixtures"
REAL_GIT="$(command -v git)"
REPO_SLUG="acme/widgets"
PR="7"
HEAD_FIXTURE="$(jq -r .head.sha "${FIXTURES}/pull.json")"
BRANCH="pr-lens-test-data"
DEFAULT_TOKEN="test-token-0000"
SVG_DARK="overview-dark-1a2b3c4d.svg"
SVG_LIGHT="overview-light-5e6f7a8b.svg"
RUN_FILE_RE='/([A-Za-z0-9_-]+\.svg|graph\.json|drawn\.graph\.json)$'
COMMIT_ID_RE='^[0-9a-f]{40}([0-9a-f]{24})?$'
REGULAR_FILE_MODE="100644"
PUSH_REMOTE_RE='x-access-token:[$][{]GITHUB_TOKEN[}]@github\.com/'
# NFR-046 clause 1: org, repo and default-value literals no port may carry.
NFR046_LITERALS='esimplicityinc|katalyst|content-portal|org-skills|platform-briefs|prima-delivery|practice-registry|tmsis-gate-demo|DATA_BRANCH:-|DISPOSITIONS_URL:-http'
URL_LITERAL_RE='https?://[^" )]+'

ws=""
bare=""
token=""
rc=0
seed_tip=""
outside_before=""

# Fresh workspace, remote and inputs. Tests that loop over inputs call it again.
new_workspace() { # [token]
  token="${1:-${DEFAULT_TOKEN}}"
  ws="$(mktemp -d "${BATS_TEST_TMPDIR}/ws.XXXXXX")"
  bare="${ws}/remote.git"
  seed_tip=""
  outside_before=""
  cat >"${ws}/gitconfig" <<CONFIG
[url "file://${bare}"]
  insteadOf = https://x-access-token:${token}@github.com/${REPO_SLUG}.git
[user]
  name = PR Lens Test
  email = pr-lens-test@example.test
[init]
  defaultBranch = main
CONFIG
  ws_git init --quiet --bare "${bare}"
  mkdir -p "${ws}/assets" "${ws}/in"
  printf '<svg xmlns="http://www.w3.org/2000/svg"><title>dark</title></svg>\n' >"${ws}/assets/${SVG_DARK}"
  printf '<svg xmlns="http://www.w3.org/2000/svg"><title>light</title></svg>\n' >"${ws}/assets/${SVG_LIGHT}"
  cp "${FIXTURES}/drawn.graph.json" "${FIXTURES}/manifest.json" "${ws}/assets/"
  printf 'not a render output\n' >"${ws}/assets/notes.txt"
  cp "${FIXTURES}/graph.json" "${ws}/in/analysis-output.json"
  : >"${ws}/github_output"
}

ws_git() {
  GIT_CONFIG_GLOBAL="${ws}/gitconfig" GIT_CONFIG_NOSYSTEM=1 HOME="${ws}" "${REAL_GIT}" "$@"
}
bare_git() { ws_git -C "${bare}" "$@"; }

# NAME=value sets a variable, -NAME unsets it.
apply_overrides() {
  local kv
  for kv in "$@"; do
    case "${kv}" in
      -*) unset "${kv#-}" ;;
      *) export "${kv?}" ;;
    esac
  done
}

publish_env() { # overrides...
  unset GIT_DIR GIT_WORK_TREE
  export HOME="${ws}" GIT_CONFIG_GLOBAL="${ws}/gitconfig" GIT_CONFIG_NOSYSTEM=1
  export REPO="${REPO_SLUG}" PR_NUMBER="${PR}" HEAD_SHA="${HEAD_FIXTURE}" DATA_BRANCH="${BRANCH}"
  export ASSETS_DIR="${ws}/assets" GRAPH_FILE="${ws}/in/analysis-output.json"
  export GITHUB_TOKEN="${token}" GITHUB_OUTPUT="${ws}/github_output"
  export SLEEP_LOG="${ws}/sleep.log" PATH="${TESTS_DIR}/wrap:${TESTS_DIR}/bin:${PATH}"
  export GIT_WRAP_REAL="${REAL_GIT}" GIT_WRAP_LOG="${ws}/git.log" GIT_WRAP_MODE=log
  export GIT_WRAP_BARE="${bare}" GIT_WRAP_BRANCH="${BRANCH}" GIT_WRAP_STATE="${ws}/raced"
  apply_overrides "$@"
}

# Runs publish.sh once; sets rc, and leaves stdout, stderr and all (both) in ws.
publish() { # overrides...
  rc=0
  (
    publish_env "$@"
    exec bash "${SCRIPT}"
  ) >"${ws}/stdout" 2>"${ws}/stderr" || rc=$?
  cat "${ws}/stdout" "${ws}/stderr" >"${ws}/all"
}

sha256() { # stdin -> hex digest
  if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | awk '{print $1}'
}

data_sha() { sed -n 's/^data_sha=//p' "${ws}/stdout" | tail -n 1; }
tip() { bare_git rev-parse --verify --quiet "refs/heads/${BRANCH}" || true; }
error_line() { grep '^::error::' "${ws}/all" | head -n 1; }
error_count() { grep -c '^::error::' "${ws}/all" || true; }
git_call_count() { # ERE; calls the git wrapper logged, 0 when it never ran
  if [ -f "${ws}/git.log" ]; then grep -cE -- "$1" "${ws}/git.log" || true; else echo 0; fi
}
sleeps() { if [ -f "${ws}/sleep.log" ]; then tr '\n' ' ' <"${ws}/sleep.log" | sed 's/ $//'; fi; }
run_dir() { printf 'pr/%s/%s' "${1:-${PR}}" "${2:-${HEAD_FIXTURE}}"; } # [pr] [head]
blob_sha256() { bare_git cat-file blob "$1:$2" | sha256; } # commit path
blob_mode() { bare_git ls-tree "$1" -- "$2" 2>/dev/null | awk '{print $1}'; } # commit path
file_sha256() { sha256 <"$1"; }
is_commit() { bare_git cat-file -e "$1^{commit}" 2>/dev/null; }
is_commit_id() { printf '%s' "$1" | grep -qE -- "${COMMIT_ID_RE}"; }
# True when the haystack holds the needle as plain text, not as a pattern.
mentions() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

# Fails the test with the values shown, since a bare `[ ]` prints nothing.
expect_eq() { # expected actual message
  [ "$1" = "$2" ] || {
    printf 'FAILED: %s\n  expected: [%s]\n  actual:   [%s]\n' "$3" "$1" "$2" >&2
    return 1
  }
}

expect_mentions() { # haystack needle message
  mentions "$1" "$2" || {
    printf 'FAILED: %s\n  needle:   [%s]\n  haystack: [%s]\n' "$3" "$2" "$1" >&2
    return 1
  }
}

expect_absent() { # haystack needle message
  mentions "$1" "$2" && {
    printf 'FAILED: %s\n  found:    [%s]\n' "$3" "$2" >&2
    return 1
  }
  return 0
}

# True when the line names the relative path as a whole path, so "pr" is not
# taken for a prefix of "pr/7" or of the branch name.
names_path() { # line path
  local re="[[:space:]]$2([^/[:alnum:]]|\$)"
  printf '%s' "$1" | grep -qE -- "${re}"
}

# NFR-047: one ::error:: naming the input, exit 1, no git call, no ref, no output.
expect_fault() { # needle
  expect_eq 1 "${rc}" "publish.sh exit code on a fault"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  expect_mentions "$(error_line)" "$1" "::error:: names $1"
  expect_eq "" "$(bare_git for-each-ref)" "no ref on the remote"
  [ ! -s "${ws}/github_output" ] || { echo "FAILED: GITHUB_OUTPUT was written" >&2; return 1; }
  [ ! -e "${ws}/git.log" ] || { echo "FAILED: a git call ran before the entry checks" >&2; return 1; }
}

# NFR-050 clause 2: the commit adds or modifies only run-directory documents.
expect_confined() { # commit [pr] [head]
  local re stray
  re="^$(run_dir "${2:-}" "${3:-}")${RUN_FILE_RE}"
  is_commit "$1" || { echo "FAILED: [$1] is not a commit on the remote" >&2; return 1; }
  stray="$(bare_git show --name-only --format= "$1" | sed '/^$/d' | grep -vE "${re}" || true)"
  expect_eq "" "${stray}" "commit $1 touches only its run directory"
}

expect_documents_at() { # commit graph-input drawn-input [pr] [head]
  local dir
  dir="$(run_dir "${4:-}" "${5:-}")"
  expect_eq "$(file_sha256 "$2")" "$(blob_sha256 "$1" "${dir}/graph.json")" "graph.json at $1 equals GRAPH_FILE"
  expect_eq "$(file_sha256 "$3")" "$(blob_sha256 "$1" "${dir}/drawn.graph.json")" "drawn.graph.json at $1 equals the drawn input"
}

install_rejecting_hook() { # [text the denial quotes, such as the token]
  cat >"${bare}/hooks/pre-receive" <<HOOK
#!/bin/sh
echo rejected >>'${ws}/hook.count'
echo "denied: attempt \$(grep -c '' '${ws}/hook.count') for ${1:-nobody}" >&2
exit 1
HOOK
  chmod +x "${bare}/hooks/pre-receive"
}

# Lands one commit on DATA_BRANCH holding whatever the callback leaves in a
# scratch tree (the callback runs inside it) and records the tip as seed_tip.
# add -f keeps a planted ignore rule from hiding part of the seed itself, and
# safecrlf=false keeps a planted eol rule from warning about the seed.
seed_branch() { # callback [args...]
  local s="${ws}/seed"
  ws_git init --quiet "${s}"
  (cd "${s}" && "$@")
  ws_git -C "${s}" -c core.safecrlf=false add -f -A
  ws_git -C "${s}" commit --quiet -m "hostile seed"
  ws_git -C "${s}" push --quiet "file://${bare}" "HEAD:refs/heads/${BRANCH}"
  seed_tip="$(tip)"
}

seed_link() { mkdir -p "$(dirname "$1")" && ln -s "$2" "$1"; } # path target
seed_file() { mkdir -p "$(dirname "$1")" && printf '%b' "$2" >"$1"; } # path content
seed_decoy() { seed_file decoy/README 'decoy\n' && seed_link "$(run_dir)" ../../decoy; }
seed_directory_at_leaf() { seed_file "$(run_dir)/graph.json/inner" 'a directory where a document belongs\n'; }

seed_leaf_links() {
  local f
  for f in graph.json drawn.graph.json "${SVG_DARK}"; do
    seed_link "$(run_dir)/${f}" "${ws}/outside/victim.txt" || return 1
  done
}

tree_digest() { # dir: each path under it, with the sha256 of each regular file
  (
    cd "$1" || exit 2
    find . | LC_ALL=C sort | while IFS= read -r f; do
      if [ -f "${f}" ] && [ ! -L "${f}" ]; then
        printf '%s %s\n' "${f}" "$(sha256 <"${f}")"
      else
        printf '%s\n' "${f}"
      fi
    done
  )
}

# A directory outside every clone, holding a file whose bytes must not change.
plant_outside() {
  mkdir -p "${ws}/outside"
  printf 'must stay as it is\n' >"${ws}/outside/victim.txt"
  outside_before="$(tree_digest "${ws}/outside")"
}

expect_outside_untouched() {
  expect_eq "${outside_before}" "$(tree_digest "${ws}/outside")" "nothing created or changed outside the clone"
}

# A non-directory on the data branch at pr, pr/N, the run directory or a
# document is refused after the fetch, before the commit, so the tip stays put.
expect_refused() { # relative path the ::error:: must name
  expect_eq 1 "${rc}" "publish.sh exit code over a hostile data branch"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  expect_mentions "$(error_line)" "${BRANCH}" "::error:: names DATA_BRANCH"
  names_path "$(error_line)" "$1" || { echo "FAILED: ::error:: does not name $1: [$(error_line)]" >&2; return 1; }
  expect_eq "${seed_tip}" "$(tip)" "the data branch ref is unchanged"
  [ ! -s "${ws}/github_output" ] || { echo "FAILED: GITHUB_OUTPUT was written" >&2; return 1; }
}

# The run lands on the seeded tip as regular files, byte for byte, whatever
# rules or links the seed planted.
expect_landed() {
  local sha dir f
  sha="$(data_sha)"
  dir="$(run_dir)"
  expect_eq 0 "${rc}" "publish.sh exit code over a seeded data branch"
  is_commit_id "${sha}" || { echo "FAILED: data_sha [${sha}] is not a commit id" >&2; return 1; }
  expect_eq "$(tip)" "${sha}" "data_sha is the tip"
  expect_eq "${seed_tip}" "$(bare_git log -1 --format=%P "${sha}" 2>/dev/null)" "the commit builds on the seeded tip"
  expect_confined "${sha}"
  for f in graph.json drawn.graph.json "${SVG_DARK}" "${SVG_LIGHT}"; do
    expect_eq "${REGULAR_FILE_MODE}" "$(blob_mode "${sha}" "${dir}/${f}")" "${f} is committed as a regular file"
  done
  expect_documents_at "${sha}" "${ws}/in/analysis-output.json" "${ws}/assets/drawn.graph.json"
  for f in "${SVG_DARK}" "${SVG_LIGHT}"; do
    expect_eq "$(file_sha256 "${ws}/assets/${f}")" "$(blob_sha256 "${sha}" "${dir}/${f}")" "${f} copied byte for byte"
  done
}

# NFR-046 clauses 1 and 2 over the script: no org or repo literal, and every
# URL literal is on the allowlist. Both grep statuses are checked, so an
# unreadable file cannot pass as a clean one.
expect_portable() { # script [ERE for one more allowed URL prefix after https://]
  local name="${1##*/}" allowed='github\.com/|prlens\.dev/' status=0 urls stray
  grep -qE -- "${NFR046_LITERALS}" "$1" || status=$?
  expect_eq 1 "${status}" "NFR-046 clause 1 grep over ${name} exits 1"
  if [ -n "${2:-}" ]; then allowed="${allowed}|$2"; fi
  urls="$(grep -oE -- "${URL_LITERAL_RE}" "$1")"
  [ -n "${urls}" ] || { echo "FAILED: ${name} has no URL literals to check" >&2; return 1; }
  status=0
  stray="$(printf '%s\n' "${urls}" | grep -vE -- "^https://(${allowed})")" || status=$?
  expect_eq 1 "${status}" "every URL literal in ${name} is allowlisted (stray: [${stray}])"
}
