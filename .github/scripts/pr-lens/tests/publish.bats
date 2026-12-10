#!/usr/bin/env bats
# shellcheck disable=SC2154 # ws and rc are set by publish_helper.bash
#
# publish.sh against SPEC-009 and NFR-046 to NFR-050. The data branch is shared
# by every run of every pull request, so its tree is untrusted input just like
# the documents: the hostile-branch tests seed it before the run.

load publish_helper

setup() {
  new_workspace
}

# --- entry checks: one ::error::, exit 1, no git call -------------------------

@test "T01 T02 T20 a required variable that is unset or empty fails naming that variable" {
  local v form
  for v in REPO PR_NUMBER HEAD_SHA DATA_BRANCH ASSETS_DIR GRAPH_FILE GITHUB_TOKEN; do
    for form in "-${v}" "${v}="; do
      new_workspace
      publish "${form}"
      expect_fault "::error::${v} is required"
    done
  done
}

@test "T03 GRAPH_FILE pointing at a missing path or a directory fails with the path" {
  local p
  for p in missing.json in; do
    new_workspace
    publish "GRAPH_FILE=${ws}/${p}"
    expect_fault "${ws}/${p}"
  done
}

@test "T04 an empty GRAPH_FILE fails with the path" {
  : >"${ws}/in/analysis-output.json"
  publish
  expect_fault "${ws}/in/analysis-output.json"
}

@test "T05 a missing drawn.graph.json fails with the path" {
  rm "${ws}/assets/drawn.graph.json"
  publish
  expect_fault "${ws}/assets/drawn.graph.json"
}

@test "T06 an empty drawn.graph.json fails with the path" {
  : >"${ws}/assets/drawn.graph.json"
  publish
  expect_fault "${ws}/assets/drawn.graph.json"
}

@test "T19 an assets directory with no SVGs fails" {
  rm "${ws}/assets/"*.svg
  publish
  expect_fault "::error::No SVGs in ${ws}/assets; nothing to publish."
}

@test "T07 a malformed PR_NUMBER fails" {
  local v
  for v in 12a -7 ../7 "7/../../x" " 7" 7x; do
    new_workspace
    publish "PR_NUMBER=${v}"
    expect_fault PR_NUMBER
  done
}

@test "T08 a malformed HEAD_SHA fails" {
  local v
  for v in "${HEAD_FIXTURE%?}" "${HEAD_FIXTURE}0" "$(printf '%s' "${HEAD_FIXTURE}" | tr 'a-f' 'A-F')" \
    "../../../.github" "${HEAD_FIXTURE}0123456789" "g${HEAD_FIXTURE#?}"; do
    new_workspace
    publish "HEAD_SHA=${v}"
    expect_fault HEAD_SHA
  done
}

@test "T08 a 64-hex HEAD_SHA is accepted and its documents stay in their run directory" {
  local long="${HEAD_FIXTURE}0123456789abcdef01234567"
  publish "HEAD_SHA=${long}"
  expect_eq 0 "${rc}" "publish.sh exit code with a 64-hex HEAD_SHA"
  expect_confined "$(data_sha)" "${PR}" "${long}"
  expect_documents_at "$(data_sha)" "${ws}/in/analysis-output.json" "${ws}/assets/drawn.graph.json" "${PR}" "${long}"
}

@test "T37 a DATA_BRANCH that git would read as an option, a refspec or two words fails and runs nothing" {
  local v pwned="${BATS_TEST_TMPDIR}/PWNED"
  for v in "--upload-pack=touch ${pwned}" "-${BRANCH}" "+${BRANCH}" "pr lens"; do
    rm -f "${pwned}"
    new_workspace
    publish "DATA_BRANCH=${v}"
    expect_fault DATA_BRANCH
    [ ! -e "${pwned}" ]
  done
}

@test "T37 a DATA_BRANCH shape that git refuses as a ref name fails before any git call" {
  local v
  for v in a..b a//b a/.hidden a.lock a/ a.; do
    new_workspace
    publish "DATA_BRANCH=${v}"
    expect_fault DATA_BRANCH
  done
}

# --- inputs that could carry the copy somewhere else --------------------------

@test "T09 a symlinked GRAPH_FILE is rejected" {
  mv "${ws}/in/analysis-output.json" "${ws}/in/real.json"
  ln -s "${ws}/in/real.json" "${ws}/in/analysis-output.json"
  publish
  expect_fault "${ws}/in/analysis-output.json"
}

@test "T09 a symlinked drawn.graph.json is rejected" {
  mv "${ws}/assets/drawn.graph.json" "${ws}/in/drawn.real.json"
  ln -s "${ws}/in/drawn.real.json" "${ws}/assets/drawn.graph.json"
  publish
  expect_fault "${ws}/assets/drawn.graph.json"
}

@test "T10 a symlinked SVG pointing at the token-bearing git config is rejected" {
  rm "${ws}/assets/${SVG_LIGHT}"
  ln -s "${ws}/gitconfig" "${ws}/assets/${SVG_LIGHT}"
  publish
  expect_fault "${SVG_LIGHT}"
}

@test "T36 a GRAPH_FILE with a second hard link is rejected" {
  rm "${ws}/in/analysis-output.json"
  ln "${ws}/gitconfig" "${ws}/in/analysis-output.json"
  publish
  expect_fault GRAPH_FILE
  expect_mentions "$(error_line)" "${ws}/in/analysis-output.json" "::error:: carries the path"
}

@test "T36 a drawn.graph.json with a second hard link is rejected" {
  ln "${ws}/assets/drawn.graph.json" "${ws}/in/drawn.second-name.json"
  publish
  expect_fault "${ws}/assets/drawn.graph.json"
}

@test "T38 an SVG with a second hard link is rejected" {
  rm "${ws}/assets/${SVG_LIGHT}"
  ln "${ws}/gitconfig" "${ws}/assets/${SVG_LIGHT}"
  publish
  expect_fault "${SVG_LIGHT}"
}

# --- publishing -----------------------------------------------------------------

@test "T11 T39 the first publish on an absent branch creates an orphan commit holding only the SVGs and both documents" {
  local sha dir expected actual
  publish
  expect_eq 0 "${rc}" "publish.sh exit code"
  sha="$(data_sha)"
  dir="$(run_dir)"
  is_commit_id "${sha}"
  expect_eq "data_sha=${sha}" "$(cat "${ws}/github_output")" "GITHUB_OUTPUT carries data_sha"
  expect_eq "$(tip)" "${sha}" "data_sha is the branch tip"
  expect_eq "PR Lens: #${PR} at ${HEAD_FIXTURE}" "$(bare_git log -1 --format=%s "${sha}")" "commit message"
  expect_eq "" "$(bare_git log -1 --format=%P "${sha}")" "first publish is an orphan commit"
  expected="$(printf '%s\n' "${dir}/${SVG_DARK}" "${dir}/${SVG_LIGHT}" "${dir}/graph.json" "${dir}/drawn.graph.json" | sort)"
  actual="$(bare_git show --name-only --format= "${sha}" | sed '/^$/d' | sort)"
  expect_eq "${expected}" "${actual}" "commit lists exactly the SVGs and both documents"
  expect_confined "${sha}"
  expect_documents_at "${sha}" "${ws}/in/analysis-output.json" "${ws}/assets/drawn.graph.json"
  expect_eq "$(file_sha256 "${ws}/assets/${SVG_DARK}")" "$(blob_sha256 "${sha}" "${dir}/${SVG_DARK}")" "SVG copied byte for byte"
}

@test "T12 a rerun with unchanged inputs adds no commit and reports the same data_sha" {
  local first count
  publish
  first="$(data_sha)"
  count="$(bare_git rev-list --count "refs/heads/${BRANCH}")"
  : >"${ws}/github_output"
  publish
  expect_eq 0 "${rc}" "second publish.sh exit code"
  expect_eq "${count}" "$(bare_git rev-list --count "refs/heads/${BRANCH}")" "no new commit"
  expect_eq "${first}" "$(data_sha)" "data_sha is unchanged"
  expect_eq "$(tip)" "$(data_sha)" "data_sha is the tip"
  expect_mentions "$(cat "${ws}/stdout")" "This render is already published at ${first}." "already-published message"
  expect_eq "data_sha=${first}" "$(cat "${ws}/github_output")" "GITHUB_OUTPUT carries data_sha"
}

@test "T13 a rerun at the same head with new documents leaves the earlier data_sha serving the earlier documents" {
  local first g1 d1 second dir
  publish
  first="$(data_sha)"
  dir="$(run_dir)"
  g1="$(file_sha256 "${ws}/in/analysis-output.json")"
  d1="$(file_sha256 "${ws}/assets/drawn.graph.json")"
  printf '{"views":[{"id":"overview","title":"Second render"}]}\n' >"${ws}/in/analysis-output.json"
  printf '{"summary":"second","views":[{"id":"overview","title":"Second render"}]}\n' >"${ws}/assets/drawn.graph.json"
  printf '<svg xmlns="http://www.w3.org/2000/svg"><title>second</title></svg>\n' >"${ws}/assets/overview-dark-0f1e2d3c.svg"
  publish
  expect_eq 0 "${rc}" "publish.sh exit code at the same head with new documents"
  second="$(data_sha)"
  [ "${second}" != "${first}" ]
  expect_eq "${g1}" "$(blob_sha256 "${first}" "${dir}/graph.json")" "first data_sha still serves the first graph.json"
  expect_eq "${d1}" "$(blob_sha256 "${first}" "${dir}/drawn.graph.json")" "first data_sha still serves the first drawn.graph.json"
  expect_documents_at "${second}" "${ws}/in/analysis-output.json" "${ws}/assets/drawn.graph.json"
  bare_git cat-file -e "${second}:${dir}/${SVG_DARK}"
  expect_confined "${second}"
}

@test "T21 two pull requests publishing at once both land, each confined to its own directory" {
  local a b ra=0 rb=0 tree sa sb
  (
    publish_env PR_NUMBER=7
    exec bash "${SCRIPT}"
  ) >"${ws}/a.out" 2>&1 &
  a=$!
  (
    publish_env PR_NUMBER=8
    exec bash "${SCRIPT}"
  ) >"${ws}/b.out" 2>&1 &
  b=$!
  wait "${a}" || ra=$?
  wait "${b}" || rb=$?
  expect_eq 0 "${ra}" "concurrent publish for #7"
  expect_eq 0 "${rb}" "concurrent publish for #8"
  tree="$(bare_git ls-tree -r --name-only "refs/heads/${BRANCH}")"
  expect_mentions "${tree}" "$(run_dir 7)/graph.json" "tip holds #7"
  expect_mentions "${tree}" "$(run_dir 8)/graph.json" "tip holds #8"
  sa="$(sed -n 's/^data_sha=//p' "${ws}/a.out")"
  sb="$(sed -n 's/^data_sha=//p' "${ws}/b.out")"
  expect_confined "${sa}" 7
  expect_confined "${sb}" 8
  expect_documents_at "${sa}" "${ws}/in/analysis-output.json" "${ws}/assets/drawn.graph.json" 7
  expect_documents_at "${sb}" "${ws}/in/analysis-output.json" "${ws}/assets/drawn.graph.json" 8
}

# --- push race and retry --------------------------------------------------------

@test "T15 a push that loses the race is replayed onto the moved tip without forcing" {
  local sha tree dir f
  publish PR_NUMBER=5
  expect_eq 0 "${rc}" "seed publish for #5"
  publish GIT_WRAP_MODE=race
  expect_eq 0 "${rc}" "publish.sh exit code under a moving tip"
  sha="$(data_sha)"
  dir="$(run_dir)"
  [ -e "${ws}/raced" ]
  expect_eq "3" "$(sleeps)" "one lost push, one backoff"
  expect_eq "$(tip)" "${sha}" "data_sha is the tip"
  bare_git cat-file -e "${sha}^:other/README"
  tree="$(bare_git ls-tree -r --name-only "${sha}")"
  for f in other/README "$(run_dir 5)/graph.json" "${dir}/graph.json" "${dir}/drawn.graph.json" "${dir}/${SVG_DARK}" "${dir}/${SVG_LIGHT}"; do
    expect_mentions "${tree}" "${f}" "final tip holds ${f}"
  done
  expect_confined "${sha}"
  expect_documents_at "${sha}" "${ws}/in/analysis-output.json" "${ws}/assets/drawn.graph.json"
}

@test "T14 a remote that rejects every push is tried five times with a 3 6 9 12 15 second backoff, then fails" {
  install_rejecting_hook
  publish
  expect_eq 1 "${rc}" "publish.sh exit code against a rejecting remote"
  expect_eq 5 "$(grep -c '^rejected$' "${ws}/hook.count")" "push attempts"
  expect_eq "3 6 9 12 15" "$(sleeps)" "backoff schedule"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  expect_mentions "$(error_line)" "::error::Could not publish the diagrams to ${BRANCH} after 5 attempts. Last push failure: " "exhaustion annotation"
  expect_eq "" "$(tip)" "no ref on the remote"
  [ ! -s "${ws}/github_output" ]
}

@test "T42 the exhaustion error carries the last push failure, with the token redacted" {
  local sentinel="SENTINEL_9f3a"
  new_workspace "${sentinel}"
  install_rejecting_hook "${sentinel}"
  publish GIT_WRAP_MODE=leaky
  expect_eq 1 "${rc}" "publish.sh exit code against a rejecting remote"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line, so the multi-line git output is flattened"
  expect_mentions "$(error_line)" "Last push failure: " "::error:: introduces the push failure"
  expect_mentions "$(error_line)" "denied: attempt 5 for ***" "::error:: carries the fifth attempt's message, redacted"
  expect_absent "$(cat "${ws}/all")" "${sentinel}" "token in the output"
  expect_absent "$(error_line)" "kept moving" "::error:: claims a race it cannot know about"
}

# --- a remote that cannot be read is not an absent branch ---------------------------

@test "T40 an unreachable remote stops at once with git's own message and creates nothing" {
  rm -rf "${bare}"
  publish
  expect_eq 1 "${rc}" "publish.sh exit code with an unreachable remote"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  expect_mentions "$(error_line)" "::error::Could not read ${BRANCH} from ${REPO_SLUG} (git ls-remote exit 128): " "::error:: names the branch, the repository and the exit"
  expect_mentions "$(error_line)" "does not appear to be a git repository" "::error:: names the cause"
  expect_absent "$(error_line)" "kept moving" "::error:: blames a race"
  expect_eq 0 "$(git_call_count '(^| )(push|commit)( |$)')" "no commit and no push were attempted"
  expect_eq "" "$(sleeps)" "no retry"
  [ ! -s "${ws}/github_output" ]
}

@test "T40 a remote that refuses the lookup stops at once, prints the cause with the token redacted and pushes nothing" {
  local sentinel="SENTINEL_9f3a"
  new_workspace "${sentinel}"
  publish GIT_WRAP_FAIL=ls-remote
  expect_eq 1 "${rc}" "publish.sh exit code when the lookup is refused"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  expect_mentions "$(error_line)" "error: 403" "::error:: names the cause"
  expect_mentions "$(error_line)" "***" "::error:: shows the redaction marker"
  expect_absent "$(cat "${ws}/all")" "${sentinel}" "token in the output"
  expect_eq 0 "$(git_call_count '(^| )(push|commit|checkout)( |$)')" "no orphan was made and nothing was pushed"
  expect_eq "" "$(sleeps)" "no retry"
  expect_eq "" "$(tip)" "no ref on the remote"
}

@test "T40 the redaction treats the token as text, not as a pattern" {
  local glob_token='tk*[a-z]?SENT'
  new_workspace "${glob_token}"
  publish GIT_WRAP_FAIL=ls-remote
  expect_eq 1 "${rc}" "publish.sh exit code when the lookup is refused"
  expect_absent "$(cat "${ws}/all")" "${glob_token}" "token in the output"
  expect_absent "$(cat "${ws}/all")" "SENT" "a token fragment in the output"
  expect_mentions "$(error_line)" "***" "::error:: shows the redaction marker"
}

@test "T41 a fetch that fails after the branch was found stops at once with the redacted cause" {
  local sentinel="SENTINEL_9f3a"
  new_workspace "${sentinel}"
  seed_branch seed_file seeded 'a branch that exists\n'
  publish GIT_WRAP_FAIL=fetch
  expect_eq 1 "${rc}" "publish.sh exit code when the fetch fails"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  expect_mentions "$(error_line)" "::error::Could not fetch ${BRANCH} from ${REPO_SLUG}: " "::error:: names the branch and the repository"
  expect_mentions "$(error_line)" "error: 403" "::error:: names the cause"
  expect_mentions "$(error_line)" "***" "::error:: shows the redaction marker"
  expect_absent "$(cat "${ws}/all")" "${sentinel}" "token in the output"
  expect_eq 0 "$(git_call_count '(^| )(push|commit|checkout)( |$)')" "nothing was checked out, committed or pushed"
  expect_eq "${seed_tip}" "$(tip)" "the data branch ref is unchanged"
}

@test "T41 a tag named like the data branch is never read as the branch" {
  seed_branch seed_file seeded 'a branch that exists\n'
  ws_git -C "${ws}/seed" commit --quiet --allow-empty -m "tagged elsewhere"
  ws_git -C "${ws}/seed" push --quiet "file://${bare}" "HEAD:refs/tags/${BRANCH}"
  publish
  expect_landed
}

@test "T43 a lookup that fails with a status other than 128 still stops the run" {
  publish GIT_WRAP_FAIL=ls-remote GIT_WRAP_FAIL_STATUS=1
  expect_eq 1 "${rc}" "publish.sh exit code when the lookup exits 1"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  expect_mentions "$(error_line)" "::error::Could not read ${BRANCH} from ${REPO_SLUG} (git ls-remote exit 1): " "::error:: names the exit status"
  expect_eq 0 "$(git_call_count '(^| )(push|commit|checkout)( |$)')" "no orphan was made and nothing was pushed"
  expect_eq "" "$(tip)" "no ref on the remote"
}

@test "T44 a failed git command that printed nothing still reports a cause" {
  publish GIT_WRAP_FAIL=ls-remote GIT_WRAP_FAIL_SILENT=1
  expect_eq 1 "${rc}" "publish.sh exit code when the lookup fails silently"
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  expect_eq "::error::Could not read ${BRANCH} from ${REPO_SLUG} (git ls-remote exit 128): git printed no error" "$(error_line)" "the whole ::error:: line"
}

@test "T42 a cause that spans lines is collapsed onto the one ::error:: line with its ends trimmed" {
  install_rejecting_hook
  publish GIT_WRAP_MODE=leaky
  expect_eq 1 "$(error_count)" "exactly one ::error:: line"
  local line
  line="$(error_line)"
  expect_absent "${line}" "  " "a doubled space left by a line break"
  expect_eq "${line}" "${line% }" "no trailing space"
}

@test "T16 publish.sh never forces a push" {
  local forced
  forced="$(grep -nE -- '--force|\+refs/|push[^#]*[[:space:]](-f|"?\+)' "${SCRIPT}" || true)"
  expect_eq "" "${forced}" "force flags or + refspecs in publish.sh"
}

# --- the token -------------------------------------------------------------------

@test "T17 the token is in no output when every push fails" {
  local sentinel="SENTINEL_9f3a"
  new_workspace "${sentinel}"
  install_rejecting_hook
  publish GIT_WRAP_MODE=leaky
  expect_eq 1 "${rc}" "publish.sh exit code against a rejecting remote"
  [ -s "${ws}/git.log" ]
  expect_absent "$(cat "${ws}/stdout")" "${sentinel}" "token in stdout on failure"
  expect_absent "$(cat "${ws}/stderr")" "${sentinel}" "token in stderr on failure"
}

@test "T17 the token is in no output and no committed blob after a first publish" {
  local sentinel="SENTINEL_9f3a" status=0
  new_workspace "${sentinel}"
  publish GIT_WRAP_MODE=leaky
  expect_eq 0 "${rc}" "publish.sh exit code on the first publish"
  expect_absent "$(cat "${ws}/all")" "${sentinel}" "token in the output on success"
  expect_confined "$(data_sha)"
  bare_git grep -qF -e "${sentinel}" "$(data_sha)" >/dev/null 2>&1 || status=$?
  expect_eq 1 "${status}" "git grep exit code for the token in every blob at data_sha"
}

# --- hostile data branch ----------------------------------------------------------

@test "T25 a data branch whose pr/N is a symlink out of the clone is refused" {
  plant_outside
  seed_branch seed_link "pr/${PR}" "${ws}/outside"
  publish
  expect_refused "pr/${PR}"
  expect_outside_untouched
}

@test "T26 a data branch whose pr is a symlink out of the clone is refused" {
  plant_outside
  seed_branch seed_link pr "${ws}/outside"
  publish
  expect_refused pr
  expect_outside_untouched
}

@test "T27 a data branch whose run directory is a symlink to a decoy inside the clone is refused" {
  seed_branch seed_decoy
  publish
  expect_refused "$(run_dir)"
  expect_eq "decoy/README" "$(bare_git ls-tree -r --name-only "$(tip)" -- decoy)" "the decoy directory is unchanged"
}

@test "T28 a data branch whose run directory is a symlink out of the clone is refused" {
  plant_outside
  seed_branch seed_link "$(run_dir)" "${ws}/outside"
  publish
  expect_refused "$(run_dir)"
  expect_outside_untouched
}

@test "T29 a data branch holding a regular file where pr/N belongs is refused" {
  seed_branch seed_file "pr/${PR}" 'a file where a directory belongs\n'
  publish
  expect_refused "pr/${PR}"
}

@test "T29 a data branch holding a directory where a document belongs is refused" {
  seed_branch seed_directory_at_leaf
  publish
  expect_refused "$(run_dir)/graph.json"
}

@test "T30 a planted root .gitignore cannot drop a document" {
  seed_branch seed_file .gitignore 'graph.json\ndrawn.graph.json\n'
  publish
  expect_landed
}

@test "T30 a planted pr/.gitignore that ignores everything cannot drop a document" {
  seed_branch seed_file pr/.gitignore '*\n'
  publish
  expect_landed
}

@test "T31 a planted ident attribute cannot rewrite a document" {
  # shellcheck disable=SC2016 # the dollar signs are git's ident keyword, not expansions
  printf '{"summary":"see $Id: 1234 $ here"}\n' >"${ws}/in/analysis-output.json"
  # shellcheck disable=SC2016 # as above
  printf '{"summary":"drawn $Id: 5678 $","views":[]}\n' >"${ws}/assets/drawn.graph.json"
  seed_branch seed_file .gitattributes '*.json ident\n'
  publish
  expect_landed
}

@test "T32 a planted working-tree-encoding attribute cannot rewrite a document" {
  # An even byte count decodes as UTF-16LE without error, so an honoured rule
  # would rewrite the blob silently rather than fail the add.
  printf '{"version":1,"summary":"raw"}\n' >"${ws}/in/analysis-output.json"
  seed_branch seed_file .gitattributes '*.json working-tree-encoding=UTF-16LE\n'
  publish
  expect_landed
}

@test "T33 planted text and eol attributes cannot rewrite a document" {
  printf '{"version":1,\r\n"summary":"crlf"}\r\n' >"${ws}/in/analysis-output.json"
  seed_branch seed_file .gitattributes '* text eol=crlf\n'
  publish
  expect_landed
}

@test "T34 a planted filter attribute cannot route a document through a driver" {
  seed_branch seed_file .gitattributes '*.json filter=lfs\n'
  # A filter driver the runner defines, as git-lfs does once installed, runs on
  # any path the data branch's .gitattributes routes to it.
  printf '[filter "lfs"]\n  clean = tr a-z A-Z\n  required = true\n' >>"${ws}/gitconfig"
  publish
  expect_landed
}

@test "T35 symlinks planted at the document paths are replaced, never written through" {
  plant_outside
  seed_branch seed_leaf_links
  publish
  expect_landed
  expect_outside_untouched
}

# --- what the script and its callers say about themselves --------------------------

@test "T18 publish.sh carries no org or repo literal and only allowlisted URLs" {
  expect_portable "${SCRIPT}" "${PUSH_REMOTE_RE}"
}

@test "T22 publish.sh copies the documents and never sources, evals, templates or parses them" {
  local code status=0
  code="$(grep -vE '^[[:space:]]*#' "${SCRIPT}")"
  [ -n "${code}" ]
  printf '%s\n' "${code}" | grep -qE '(^|[[:space:];&|(])(source|eval|envsubst)([[:space:]]|$)|(^|[[:space:];&|])\.[[:space:]]+"?[$][{]?GRAPH_FILE' || status=$?
  expect_eq 1 "${status}" "grep exit code for source, eval or envsubst over GRAPH_FILE"
  status=0
  printf '%s\n' "${code}" | grep -qE '(^|[^[:alnum:]_])jq([^[:alnum:]_]|$).*(GRAPH_FILE|drawn|graph\.json)|(GRAPH_FILE|drawn|graph\.json).*(^|[^[:alnum:]_])jq([^[:alnum:]_]|$)' || status=$?
  expect_eq 1 "${status}" "grep exit code for jq over a document"
}
