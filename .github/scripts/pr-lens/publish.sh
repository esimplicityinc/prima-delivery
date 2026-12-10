#!/usr/bin/env bash
#
# Publishes rendered PR Lens SVGs and the two graph documents to an orphan data
# branch that holds no code: one directory per pull request per head commit.
# GitHub caches comment images by URL and never refetches, so a changed
# diagram must arrive at a new URL; the renderer names every SVG by content
# hash. graph.json (the analyze output) and drawn.graph.json (the document the
# SVGs show) have fixed names, so a rerun at the same head overwrites them at
# the tip. The documents at a run's data_sha are that run's documents; consumers
# fetch them by data_sha, never by branch tip.
#
# Env: REPO (owner/name), PR_NUMBER, HEAD_SHA, DATA_BRANCH, ASSETS_DIR, GRAPH_FILE, GITHUB_TOKEN.
# Prints data_sha=<tip of the data branch> and appends it to GITHUB_OUTPUT when set.
set -euo pipefail

MAX_ATTEMPTS=5
BACKOFF_STEP_SECONDS=3
LS_REMOTE_ABSENT=2
NO_GIT_ERROR="git printed no error"
PR_NUMBER_RE='^[0-9]+$'
# 40 hex for SHA-1 object format, 64 for SHA-256.
SHA_RE='^([0-9a-f]{40}|[0-9a-f]{64})$'
# A branch name is only ever a path segment list; a leading dash would read as a git option.
DATA_BRANCH_RE='^[A-Za-z0-9][A-Za-z0-9._/-]*$'

fail() {
  echo "::error::$1"
  exit 1
}

# A document the run hands over must be real bytes in a real file; a symlink
# could point the copy at anything on the runner.
require_file() {
  local label="$1" path="$2"
  if [ -L "${path}" ]; then
    fail "${label} is a symlink; refusing to publish it."
  fi
  if [ ! -f "${path}" ] || [ ! -s "${path}" ]; then
    fail "${label} is not a regular non-empty file."
  fi
  if [ -n "$(find "${path}" -prune -links +1)" ]; then
    fail "${label} has more than one hard link; refusing to publish it."
  fi
}

# A symlink already on the data branch at a destination would carry the copy
# out of the clone, so the destination is always replaced, never written through.
place() {
  if [ -d "$2" ] && [ ! -L "$2" ]; then
    fail "${DATA_BRANCH} holds a directory at ${2#"${work}/"}; refusing to replace it."
  fi
  rm -f "$2"
  cp "$1" "$2"
}

for v in REPO PR_NUMBER HEAD_SHA DATA_BRANCH ASSETS_DIR GRAPH_FILE GITHUB_TOKEN; do
  if [ -z "${!v:-}" ]; then
    fail "${v} is required"
  fi
done

if [[ ! "${PR_NUMBER}" =~ ${PR_NUMBER_RE} ]]; then
  fail "PR_NUMBER must be a pull request number."
fi
if [[ ! "${HEAD_SHA}" =~ ${SHA_RE} ]]; then
  fail "HEAD_SHA must be a full lowercase commit SHA."
fi

drawn="${ASSETS_DIR}/drawn.graph.json"
require_file "GRAPH_FILE ${GRAPH_FILE}" "${GRAPH_FILE}"
require_file "${drawn}" "${drawn}"

shopt -s nullglob
svgs=("${ASSETS_DIR}"/*.svg)
# The emptiness check comes first: under set -u, bash 3.2 aborts on expanding
# an empty array, so the loop below must never see one.
if [ "${#svgs[@]}" -eq 0 ]; then
  fail "No SVGs in ${ASSETS_DIR}; nothing to publish."
fi
for s in "${svgs[@]}"; do
  require_file "${s}" "${s}"
done

if [[ ! "${DATA_BRANCH}" =~ ${DATA_BRANCH_RE} ]]; then
  fail "DATA_BRANCH must be a plain branch name."
fi
# Shapes the regex admits but git check-ref-format refuses; catching them here
# keeps the failure a ::error:: instead of an exit 128 after six git calls.
case "${DATA_BRANCH}" in
  *..*|*//*|*/.*|*.lock|*/|*.) fail "DATA_BRANCH must be a plain branch name." ;;
esac

# The remote URL carries the token and git quotes it in its errors, so remote
# stderr is captured and shown only as a cause: token replaced (the quoted
# pattern keeps its characters from acting as a glob), line breaks collapsed so
# it stays on the one ::error:: line, ends trimmed.
cause() {
  local text="${1//"${GITHUB_TOKEN}"/***}"
  text="$(printf '%s' "${text}" | tr -s '\r\n' ' ')"
  text="${text#"${text%%[![:space:]]*}"}"
  text="${text%"${text##*[![:space:]]}"}"
  printf '%s' "${text:-${NO_GIT_ERROR}}"
}

dir="pr/${PR_NUMBER}/${HEAD_SHA}"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
remote="https://x-access-token:${GITHUB_TOKEN}@github.com/${REPO}.git"
data_sha=""
push_error=""

# Every run of every pull request shares one branch, so losing the push race is
# ordinary: pick the tip up again and replay the whole copy, so a retried commit
# never lacks a document. A branch is absent only when ls-remote says so; any
# other failure to read the remote stops the run instead of starting an orphan.
for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
  rm -rf "${work}"
  mkdir -p "${work}"
  git -C "${work}" init --quiet
  mkdir -p "${work}/.git/info"
  printf '* -text -ident -filter -working-tree-encoding\n' >"${work}/.git/info/attributes"
  git -C "${work}" config user.name "github-actions[bot]"
  git -C "${work}" config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git -C "${work}" remote add origin "${remote}"
  lookup_status=0
  remote_error="$(git -C "${work}" ls-remote --exit-code --heads origin "refs/heads/${DATA_BRANCH}" 2>&1 >/dev/null)" || lookup_status=$?
  case "${lookup_status}" in
    0)
      remote_error="$(git -C "${work}" fetch --quiet --depth=1 origin "refs/heads/${DATA_BRANCH}" 2>&1)" ||
        fail "Could not fetch ${DATA_BRANCH} from ${REPO}: $(cause "${remote_error}")"
      git -C "${work}" checkout --quiet -b "${DATA_BRANCH}" FETCH_HEAD
      ;;
    "${LS_REMOTE_ABSENT}") git -C "${work}" checkout --quiet --orphan "${DATA_BRANCH}" ;;
    *) fail "Could not read ${DATA_BRANCH} from ${REPO} (git ls-remote exit ${lookup_status}): $(cause "${remote_error}")" ;;
  esac
  for p in pr "pr/${PR_NUMBER}" "${dir}"; do
    if [ -L "${work}/${p}" ] || { [ -e "${work}/${p}" ] && [ ! -d "${work}/${p}" ]; }; then
      fail "${DATA_BRANCH} holds a non-directory at ${p}; refusing to write through it."
    fi
  done
  mkdir -p "${work}/${dir}"
  for s in "${svgs[@]}"; do
    place "${s}" "${work}/${dir}/${s##*/}"
  done
  place "${GRAPH_FILE}" "${work}/${dir}/graph.json"
  place "${drawn}" "${work}/${dir}/drawn.graph.json"
  git -C "${work}" add -f -- "${dir}"
  if git -C "${work}" diff --quiet --cached; then
    data_sha="$(git -C "${work}" rev-parse HEAD)"
    echo "This render is already published at ${data_sha}."
    break
  fi
  git -C "${work}" commit --quiet -m "PR Lens: #${PR_NUMBER} at ${HEAD_SHA}"
  if push_error="$(git -C "${work}" push --quiet origin "${DATA_BRANCH}" 2>&1)"; then
    data_sha="$(git -C "${work}" rev-parse HEAD)"
    break
  fi
  echo "Push to ${DATA_BRANCH} did not land; retrying (${attempt}/${MAX_ATTEMPTS})."
  sleep "$((attempt * BACKOFF_STEP_SECONDS))"
done

if [ -z "${data_sha}" ]; then
  fail "Could not publish the diagrams to ${DATA_BRANCH} after ${MAX_ATTEMPTS} attempts. Last push failure: $(cause "${push_error}")"
fi

echo "data_sha=${data_sha}"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "data_sha=${data_sha}" >> "${GITHUB_OUTPUT}"
fi
