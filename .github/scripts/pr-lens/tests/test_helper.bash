# shellcheck shell=bash disable=SC2034,SC2154
# SC2034: constants are used by comment.bats. SC2154: bats sets output.
# Shared setup and assertions for comment.bats. Plain [ ] on purpose: bash 3.2
# does not stop a test on a failed [[ ]].

SCRIPT="${BATS_TEST_DIRNAME}/../comment.sh"
FIX="${BATS_TEST_DIRNAME}/fixtures"
HEAD="$(jq -r .head.sha "${FIX}/pull.json")"
DATA="fedcba9876543210fedcba9876543210fedcba98"
REPO_SLUG="acme/widgets"
PR="7"
VALID_URL="https://app.example.test/p?q=1"
WORD_JOINER="$(printf '\342\201\240')"
POST_LINE="POST repos/${REPO_SLUG}/issues/${PR}/comments"
PATCH_LINE="PATCH repos/${REPO_SLUG}/issues/comments/1001"
CAVEAT_PLAIN="**This diagram is model-generated and unverified.** Mark anything wrong in the reviewer dispositions app; RIC-2148 scores it against those marks."
PINNED_EMBED_RE="^https://github\\.com/${REPO_SLUG}/blob/${DATA}/pr/${PR}/${HEAD}/[A-Za-z0-9_-]+\\.svg[?]raw=true\$"
EMBEDS_PER_BLOCK=3
RUN="123456"

setup() {
  export PATH="${BATS_TEST_DIRNAME}/bin:${PATH}"
  BODY="${BATS_TEST_TMPDIR}/body"
  mkdir -p "${BATS_TEST_TMPDIR}"/{assets,gh,record}
  cp "${FIX}/manifest.json" "${FIX}/drawn.graph.json" "${BATS_TEST_TMPDIR}/assets/"
  cp "${FIX}/pull.json" "${BATS_TEST_TMPDIR}/gh/pull.json"
  use_comments none
  unset DISPOSITIONS_URL COMMENT_AUTHOR MARKER
  export REPO="${REPO_SLUG}" PR_NUMBER="${PR}" HEAD_SHA="${HEAD}" DATA_SHA="${DATA}" GROUNDED=true
  export ASSETS_DIR="${BATS_TEST_TMPDIR}/assets" GH_TOKEN="test-gh-token"
  export GH_FIXTURE_DIR="${BATS_TEST_TMPDIR}/gh" GH_RECORD_DIR="${BATS_TEST_TMPDIR}/record"
  export GH_CALL_LOG="${BATS_TEST_TMPDIR}/gh.log"
}

use_comments() { cp "${FIX}/comments-$1.json" "${BATS_TEST_TMPDIR}/gh/comments.json"; }

comment() { bash "${SCRIPT}"; }

# Rewrites the fixture manifest so one overview asset has another path.
manifest_with() { # theme path-as-JSON
  jq --arg t "$1" --argjson p "$2" \
    '(.assets[] | select(.view == "overview" and .theme == $t) | .path) = $p' \
    "${FIX}/manifest.json" >"${ASSETS_DIR}/manifest.json"
}

writes() { find "${GH_RECORD_DIR}" -type f -name '*.json' | wc -l | tr -d ' '; }
request_line() { head -n 1 "${GH_RECORD_DIR}/1.json"; }
line() { sed -n "${1}p" "${BODY}"; }
link_lines() { grep -nF '](' "${BODY}" | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//' || true; }
occurrences() { grep -oF -- "$1" "${BODY}" | wc -l | tr -d ' '; }
count_lines() { printf '%s\n' "$2" | grep -cE -- "$1" || true; }

refute_in_body() {
  if grep -qF -- "$1" "${BODY}"; then
    echo "body contains [$1]"
    return 1
  fi
}

# Exactly one write of the given kind, and a body that carries no leftovers
# from the comment it replaced. Leaves the posted body in ${BODY}.
assert_written() { # request line, diagram blocks
  [ "$(writes)" -eq 1 ]
  [ "$(request_line)" = "$1" ]
  tail -n +2 "${GH_RECORD_DIR}/1.json" | jq -r .body >"${BODY}"
  refute_in_body "stale-link.test"
  assert_pinned_embeds "${2:-2}"
}

caveat_linked() {
  printf '**This diagram is model-generated and unverified.** Mark anything wrong in the [reviewer dispositions app](%s); RIC-2148 scores it against those marks.' "$1"
}

# The pinned head: marker, heading, one caveat line, then the intro paragraph.
assert_head() { # marker caveat
  [ "$(line 1)" = "$1" ]
  [ "$(line 2)" = "### PR Lens" ]
  [ -z "$(line 3)" ]
  [ "$(line 4)" = "$2" ]
  [ -z "$(line 5)" ]
  case "$(line 6)" in
    "Architecture and data flow"*) ;;
    *) echo "line 6 is [$(line 6)]"; return 1 ;;
  esac
  [ "$(grep -cxF -- "$2" "${BODY}")" -eq 1 ]
  [ "$(grep -cF '![' "${BODY}" || true)" -eq 0 ]
}

assert_linked() {
  assert_head "<!-- pr-lens -->" "$(caveat_linked "${VALID_URL}")"
  [ "$(occurrences "](${VALID_URL})")" -eq 1 ]
  [ "$(occurrences "${VALID_URL}")" -eq 1 ]
  [ "$(link_lines)" = "4" ]
}

assert_plain() {
  local bad
  assert_head "<!-- pr-lens -->" "${CAVEAT_PLAIN}"
  # shellcheck disable=SC2016
  for bad in '[' '](' '()' 'DISPOSITIONS_URL' '${'; do
    if printf '%s' "$(line 4)" | grep -qF -- "${bad}"; then
      echo "plain caveat contains [${bad}]"
      return 1
    fi
  done
  [ -z "$(link_lines)" ]
}

# Every src, srcset and href except the PR Lens attribution is a blob URL
# pinned to DATA_SHA inside this run's directory, three per diagram block.
assert_pinned_embeds() { # diagram blocks expected
  local values pinned stray
  values="$(grep -oE '(src|srcset|href)="[^"]*"' "${BODY}" | sed -E 's/^[a-z]+="//; s/"$//' | grep -vxF -- "https://prlens.dev/")"
  pinned="$(printf '%s\n' "${values}" | grep -cE -- "${PINNED_EMBED_RE}")"
  stray="$(printf '%s\n' "${values}" | grep -vE -- "${PINNED_EMBED_RE}" || true)"
  [ "${pinned}" -eq $(($1 * EMBEDS_PER_BLOCK)) ]
  [ -z "${stray}" ]
}

assert_warnings() { # expected count
  [ "$(count_lines '^::warning::' "${output}")" -eq "$1" ]
  if [ "$1" -gt 0 ]; then
    printf '%s\n' "${output}" | grep -qF "DISPOSITIONS_URL"
    [ "$(count_lines '^::' "${output}")" -eq 1 ]
  fi
}

assert_one_error() { # text the error must contain
  [ "$(count_lines '^::error::' "${output}")" -eq 1 ]
  printf '%s\n' "${output}" | grep -F '::error::' | grep -qF -- "$1"
  [ "$(writes)" -eq 0 ]
}

# The no-diagram note, byte for byte: marker, heading, empty line, one paragraph
# and no trailing newline, built from the validated inputs only.
expected_note() {
  printf '%s\n### PR Lens\n\n**No diagram for this head.** The model'"'"'s graph for %s did not pass the grounding checks against this pull request'"'"'s diff, so PR Lens shows no picture rather than one the diff does not back. The failed checks are listed in the [draw job log](https://github.com/%s/actions/runs/%s).' \
    "<!-- pr-lens -->" "${HEAD:0:8}" "${REPO_SLUG}" "${RUN}"
}

# Exactly one write of the given kind whose body is the pinned note.
assert_note_written() { # request line
  [ "$(writes)" -eq 1 ]
  [ "$(request_line)" = "$1" ]
  tail -n +2 "${GH_RECORD_DIR}/1.json" | jq -j .body >"${BODY}"
  expected_note >"${BODY}.expected"
  if ! cmp -s "${BODY}" "${BODY}.expected"; then
    echo "the note differs from the pinned text"
    diff "${BODY}.expected" "${BODY}" || true
    return 1
  fi
  refute_in_body "!["
  refute_in_body "<img"
  [ "$(occurrences "](")" -eq 1 ]
}

# Note mode reads no diagram input, so none is provided.
note_mode() {
  export GROUNDED=false RUN_ID="${RUN}"
  unset DATA_SHA ASSETS_DIR
}
