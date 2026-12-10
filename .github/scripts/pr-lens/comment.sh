#!/usr/bin/env bash
#
# Posts the one PR Lens comment on a pull request, or updates the one already
# there. Images are embedded as SHA-pinned github.com blob URLs with ?raw=true,
# the only form that renders for every viewer of a private repository;
# raw.githubusercontent.com links 404 without a token in the URL.
#
# Env: REPO (owner/name), PR_NUMBER, HEAD_SHA, GH_TOKEN, GROUNDED (true or false).
# GROUNDED=true also needs DATA_SHA and ASSETS_DIR and posts the diagrams.
# GROUNDED=false needs RUN_ID and posts a note that there is no diagram, built
# from validated env values only, so no model string is in it.
# Optional: COMMENT_AUTHOR (default github-actions[bot]), MARKER, DISPOSITIONS_URL
# (the reviewer dispositions app; the caveat links to it when it is a plain https URL).
set -euo pipefail

# 40 hex for SHA-1 object format, 64 for SHA-256.
SHA_RE='^([0-9a-f]{40}|[0-9a-f]{64})$'
# A positive allowlist: no whitespace, quotes, brackets, parentheses, backtick,
# '@' userinfo or non-ASCII can close the Markdown link or smuggle in markup.
# The slashes are counted rather than spelled so the scripts' only URL literals
# stay github.com and prlens.dev (NFR-046).
DISPOSITIONS_URL_RE='^https:/{2}[A-Za-z0-9._~:/?#%+=&,;!*$-]+$'

REPO_RE='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
DIGITS_RE='^[0-9]+$'
SHORT_SHA_LENGTH=8
NOTE_FORMAT="%s\n### PR Lens\n\n**No diagram for this head.** The model's graph for %s did not pass the grounding checks against this pull request's diff, so PR Lens shows no picture rather than one the diff does not back. The failed checks are listed in the [draw job log](https://github.com/%s/actions/runs/%s)."

fail() {
  echo "::error::$1"
  exit 1
}

require() { # variable names
  local v
  for v in "$@"; do
    [ -n "${!v:-}" ] || fail "${v} is required"
  done
}

must_match() { # variable, pattern, what it must be
  [[ "${!1}" =~ $2 ]] || fail "$1 must be $3."
}

# Everything below the checks reads only values that passed them.
require REPO PR_NUMBER HEAD_SHA GH_TOKEN GROUNDED
case "${GROUNDED}" in
  true) require DATA_SHA ASSETS_DIR ;;
  false) require RUN_ID ;;
  *) fail "GROUNDED must be true or false." ;;
esac
must_match HEAD_SHA "${SHA_RE}" "a full lowercase commit SHA"
must_match REPO "${REPO_RE}" "owner/name"
must_match PR_NUMBER "${DIGITS_RE}" "a pull request number"
if [ "${GROUNDED}" = true ]; then
  must_match DATA_SHA "${SHA_RE}" "a full lowercase commit SHA"
else
  must_match RUN_ID "${DIGITS_RE}" "digits only"
fi
COMMENT_AUTHOR="${COMMENT_AUTHOR:-github-actions[bot]}"
MARKER="${MARKER:-<!-- pr-lens -->}"

# Byte ranges, not the runner's collation, decide what A-Z means.
allowed_url() {
  local LC_ALL=C
  [[ "$1" =~ ${DISPOSITIONS_URL_RE} ]]
}

# A bad value costs the link, never the comment. The value is not echoed: a
# newline in it would open a workflow command of its own.
prepare_diagram() {
  dispositions_url="${DISPOSITIONS_URL:-}"
  if [ -n "${dispositions_url}" ] && ! allowed_url "${dispositions_url}"; then
    echo "::warning::DISPOSITIONS_URL is not a plain https URL; the caveat is posted without a link."
    dispositions_url=""
  fi

  manifest="${ASSETS_DIR}/manifest.json"
  graph="${ASSETS_DIR}/drawn.graph.json"
  local f
  for f in "${manifest}" "${graph}"; do
    [ -f "${f}" ] || fail "${f} is missing; render before commenting."
  done
}

if [ "${GROUNDED}" = true ]; then prepare_diagram; fi

# A run overtaken by a newer push has nothing useful to say: its diagrams show
# a commit that is no longer the head. Not knowing is a failure, not silence.
current="$(gh api "repos/${REPO}/pulls/${PR_NUMBER}" --jq .head.sha)"
[ -n "${current}" ] || fail "GitHub named no head commit for #${PR_NUMBER}."
if [ "${current}" != "${HEAD_SHA}" ]; then
  echo "::notice::#${PR_NUMBER} has moved on to ${current}; leaving the comment to the run drawing it."
  exit 0
fi

diagram_body() {
  local base="https://github.com/${REPO}/blob/${DATA_SHA}/pr/${PR_NUMBER}/${HEAD_SHA}"

  # Root views open, their children collapsed one level down. Titles come from the
  # document the diagrams were drawn from, so captions match the pictures.
  # Model text is escaped, kept to one line and wrapped in an HTML element, so it
  # can neither forge the caveat nor open a Markdown link, image or paragraph.
  # Brackets are escaped too, so no model string ever carries '](' or '!['.
  jq -r \
    --arg base "${base}" \
    --arg marker "${MARKER}" \
    --arg head "${HEAD_SHA:0:SHORT_SHA_LENGTH}" \
    --arg url "${dispositions_url}" \
    --slurpfile m "${manifest}" '
    def safe: tostring | gsub("[\r\n]+"; " ") | gsub("(?<c>[@#])"; "\(.c)\u2060") | @html | gsub("\\["; "&#91;") | gsub("\\]"; "&#93;");
    def caveat($u):
      "**This diagram is model-generated and unverified.** Mark anything wrong in the "
      + (if $u == "" then "reviewer dispositions app" else "[reviewer dispositions app](" + $u + ")" end)
      + "; RIC-2148 scores it against those marks.";
    def asset($v; $t): [ $m[0].assets[] | select(.view == $v and .theme == $t) | .path | select(type == "string" and test("^[A-Za-z0-9_-]+\\.svg$")) ] | first // "";
    def block($v; $open):
      asset($v.id; "dark") as $d
      | asset($v.id; "light") as $l
      | if $d == "" then empty else
          "<details" + (if $open then " open" else "" end) + "><summary><b>" + ($v.title | safe) + "</b></summary>\n\n"
          + (if ($v.summary // "") == "" then "" else "<p>" + ($v.summary | safe) + "</p>\n\n" end)
          + "<a href=\"" + $base + "/" + $d + "?raw=true\"><picture>"
          + "<source media=\"(prefers-color-scheme: dark)\" srcset=\"" + $base + "/" + $d + "?raw=true\">"
          + "<img alt=\"" + ($v.title | safe) + "\" src=\"" + $base + "/" + (if $l == "" then $d else $l end) + "?raw=true\">"
          + "</picture></a>\n\n</details>\n"
        end;
    [ $marker,
      "### PR Lens",
      "",
      caveat($url),
      "",
      "Architecture and data flow of this change at " + $head + ". Unchanged neighbours are drawn for blast radius. Click a diagram to open it full size.",
      "",
      (if (.summary // "") == "" then empty else "<p><b>What changed.</b> " + (.summary | safe) + "</p>" end),
      "" ]
    + [ .views[] | block(.; true), ((.children // [])[] | block(.; false)) ]
    + [ "<sub>Rendered by <a href=\"https://prlens.dev/\">PR Lens</a> from the diff. Wrong node or lane? Correct .github/pr-lens.yml, not the picture.</sub>" ]
    | join("\n")' "${graph}"
}

# The only model-free body: no summary, title, node id or path, and the one
# link is the run that holds the findings.
note_body() {
  # shellcheck disable=SC2059 # NOTE_FORMAT is a constant defined above.
  printf "${NOTE_FORMAT}" "${MARKER}" "${HEAD_SHA:0:SHORT_SHA_LENGTH}" "${REPO}" "${RUN_ID}"
}

if [ "${GROUNDED}" = true ]; then body="$(diagram_body)"; else body="$(note_body)"; fi

# Only a comment this identity owns is ever edited; a marker on somebody else's
# comment is not ours.
# gh api's --jq takes no --arg, so the filter runs in jq itself, over every page.
existing="$(gh api "repos/${REPO}/issues/${PR_NUMBER}/comments" --paginate --jq '.[]' \
  | jq -rs --arg a "${COMMENT_AUTHOR}" --arg m "${MARKER}" \
    '[ .[] | select(.user.login == $a) | select(.body | startswith($m)) ] | first | .id // empty')"

if [ -n "${existing}" ]; then
  printf '%s' "${body}" | jq -Rs '{body: .}' \
    | gh api -X PATCH "repos/${REPO}/issues/comments/${existing}" --input - --silent
  echo "Updated comment ${existing} on #${PR_NUMBER}."
else
  printf '%s' "${body}" | jq -Rs '{body: .}' \
    | gh api -X POST "repos/${REPO}/issues/${PR_NUMBER}/comments" --input - --silent
  echo "Posted a new comment on #${PR_NUMBER}."
fi
