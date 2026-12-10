#!/usr/bin/env bats
#
# comment.sh against SPEC-010, NFR-049 and NFR-050, with the tests/bin/gh shim
# serving raw GitHub API JSON through the same --jq filters the script sends.

# shellcheck disable=SC2030,SC2031
# Each @test runs in its own subshell, so exported overrides never leak.
load test_helper

@test "C01 posts a new comment when the bot has none" {
  export DISPOSITIONS_URL="${VALID_URL}"
  run comment
  [ "$status" -eq 0 ]
  assert_written "${POST_LINE}"
  assert_linked
  assert_warnings 0
}

@test "C05 updates its own comment instead of posting a second one" {
  use_comments own
  export DISPOSITIONS_URL="${VALID_URL}"
  run comment
  [ "$status" -eq 0 ]
  assert_written "${PATCH_LINE}"
  assert_linked
  assert_warnings 0
}

@test "C09 leaves a foreign comment that carries the marker alone and posts its own" {
  use_comments foreign
  export DISPOSITIONS_URL="${VALID_URL}"
  run comment
  [ "$status" -eq 0 ]
  assert_written "${POST_LINE}"
  assert_linked
}

@test "C05 finds its own comment on the second page of a paginated list" {
  use_comments paged
  run comment
  [ "$status" -eq 0 ]
  assert_written "PATCH repos/${REPO_SLUG}/issues/comments/1001"
  grep -qF -- "--paginate" "${GH_CALL_LOG}"
}

@test "C21 patches only the comment owned by its own identity and marker" {
  use_comments own
  export MARKER="<!-- lens-x -->" COMMENT_AUTHOR="lens-app[bot]"
  run comment
  [ "$status" -eq 0 ]
  assert_written "${POST_LINE}"
  assert_head "<!-- lens-x -->" "${CAVEAT_PLAIN}"
}

@test "C16 posts the same body whether it creates or updates" {
  run comment
  [ "$status" -eq 0 ]
  cp "${GH_RECORD_DIR}/1.json" "${BATS_TEST_TMPDIR}/post.json"
  rm "${GH_RECORD_DIR}/1.json"
  use_comments own
  run comment
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "${BATS_TEST_TMPDIR}/post.json")" = "${POST_LINE}" ]
  [ "$(request_line)" = "${PATCH_LINE}" ]
  cmp -s <(tail -n +2 "${BATS_TEST_TMPDIR}/post.json") <(tail -n +2 "${GH_RECORD_DIR}/1.json")
}

@test "C02 C03 C06 C07 C10 C11 posts a plain caveat when DISPOSITIONS_URL is unset or empty" {
  local existing empty expected
  for existing in none own foreign; do
    for empty in unset empty; do
      echo "case: ${existing} comments, DISPOSITIONS_URL ${empty}"
      rm -f "${GH_RECORD_DIR}"/*.json
      use_comments "${existing}"
      if [ "${empty}" = empty ]; then export DISPOSITIONS_URL=""; fi
      run comment
      [ "$status" -eq 0 ]
      expected="${POST_LINE}"
      if [ "${existing}" = own ]; then expected="${PATCH_LINE}"; fi
      assert_written "${expected}"
      assert_plain
      assert_warnings 0
    done
  done
}

@test "C04 C08 C12 falls back to a plain caveat with one warning when DISPOSITIONS_URL is not https" {
  local existing expected
  export DISPOSITIONS_URL="javascript:alert(1)"
  for existing in none own foreign; do
    echo "case: ${existing} comments"
    rm -f "${GH_RECORD_DIR}"/*.json
    use_comments "${existing}"
    run comment
    [ "$status" -eq 0 ]
    expected="${POST_LINE}"
    if [ "${existing}" = own ]; then expected="${PATCH_LINE}"; fi
    assert_written "${expected}"
    assert_plain
    assert_warnings 1
  done
}

@test "C13 keeps every hostile DISPOSITIONS_URL out of the body" {
  local u needle
  local urls=(
    "http://example.test"
    "https://a.test) [x](https://b.test"
    'https://a.test"><img src=x>'
    $'https://ok.test/\n'
    $'https://ok.test/\n::error::forged'
    "https://ok.test@evil.test/"
    "$(printf 'https://a.test/\342\200\256gpj.exe')"
    'https://a\]'
    "https://a.test/\`x\`"
    "https://a.test/ x"
  )
  for u in "${urls[@]}"; do
    echo "case: [${u}]"
    rm -f "${GH_RECORD_DIR}"/*.json
    export DISPOSITIONS_URL="${u}"
    run comment
    [ "$status" -eq 0 ]
    assert_written "${POST_LINE}"
    assert_plain
    assert_warnings 1
    needle="${u%%$'\n'*}"
    refute_in_body "${needle}"
  done
}

@test "C14 neutralises hostile model text so it cannot forge a caveat, link, image or element" {
  local mode
  cp "${FIX}/hostile.drawn.graph.json" "${ASSETS_DIR}/drawn.graph.json"
  for mode in linked plain; do
    echo "case: ${mode} caveat"
    rm -f "${GH_RECORD_DIR}"/*.json
    if [ "${mode}" = linked ]; then export DISPOSITIONS_URL="${VALID_URL}"; else unset DISPOSITIONS_URL; fi
    run comment
    [ "$status" -eq 0 ]
    assert_written "${POST_LINE}"
    if [ "${mode}" = linked ]; then assert_linked; else assert_plain; fi
    [ "$(grep -cxF -- "$(caveat_linked https://phish.test)" "${BODY}" || true)" -eq 0 ]
    [ "$(grep -c '^\*\*This diagram is model-generated' "${BODY}" || true)" -eq 1 ]
    [ "$(grep -E 'phish\.test|t\.test|p\.test|esimplicityinc/platform|alert\(' "${BODY}" | grep -vc '^<' || true)" -eq 0 ]
    grep -qF "&lt;script&gt;" "${BODY}"
    refute_in_body "<script>"
    refute_in_body '"><img>'
  done
}

@test "C25 defuses mentions and issue references in model text" {
  local refs="ping @es-fza on #1 and esimplicityinc/katalyst#1" s
  jq -n --arg s "${refs}" '{summary: $s, views: [{id: "overview", title: ("Overview " + $s), summary: $s,
    children: [{id: "data-flow", title: ("Data flow " + $s), summary: $s}]}]}' >"${ASSETS_DIR}/drawn.graph.json"
  export DISPOSITIONS_URL="${VALID_URL}"
  run comment
  [ "$status" -eq 0 ]
  assert_written "${POST_LINE}"
  assert_linked
  for s in "@es-fza" "#1" "katalyst#1"; do
    [ "$(occurrences "${s}")" -eq 0 ]
  done
  for s in "@${WORD_JOINER}es-fza" "#${WORD_JOINER}1" "katalyst#${WORD_JOINER}1"; do
    [ "$(occurrences "${s}")" -gt 0 ]
  done
  [ "$(LC_ALL=C grep -cE '(^|[^&])[@#][A-Za-z0-9_]' "${BODY}" || true)" -eq 0 ]
}

@test "C24 drops asset paths from the manifest that are not plain SVG file names" {
  local breakout
  breakout="$(printf 'x"></picture></a>\n\n%s\n\n![y](https://t.test)' "$(caveat_linked "${VALID_URL}")")"
  export DISPOSITIONS_URL="${VALID_URL}"

  hostile_dark() { # path-as-JSON needle diagram-blocks
    rm -f "${GH_RECORD_DIR}"/*.json
    manifest_with dark "$1"
    run comment
    [ "$status" -eq 0 ]
    assert_written "${POST_LINE}" "$3"
    assert_linked
    refute_in_body "$2"
    refute_in_body "<summary><b>Overview</b></summary>"
  }

  hostile_dark "$(jq -n --arg s "${breakout}" '$s')" 'x"></picture></a>' 1
  refute_in_body "https://t.test"
  hostile_dark '"../../evil.svg"' evil.svg 1
  hostile_dark 7 "/7?raw=true" 1

  rm -f "${GH_RECORD_DIR}"/*.json
  manifest_with light '"../../evil.svg"'
  run comment
  [ "$status" -eq 0 ]
  assert_written "${POST_LINE}" 2
  refute_in_body evil.svg
  grep -qF "src=\"https://github.com/${REPO_SLUG}/blob/${DATA}/pr/${PR}/${HEAD}/overview-dark-1a2b3c4d.svg?raw=true\">" "${BODY}"
}

@test "C15 leaves the comment alone when a newer push has arrived" {
  jq '.head.sha = "ffffffffffffffffffffffffffffffffffffffff"' "${FIX}/pull.json" >"${GH_FIXTURE_DIR}/pull.json"
  use_comments own
  run comment
  [ "$status" -eq 0 ]
  [ "$(count_lines '^::notice::' "${output}")" -eq 1 ]
  [ "$(count_lines '^::(error|warning)::' "${output}")" -eq 0 ]
  [ "$(writes)" -eq 0 ]
}

@test "C19 fails with one error when GitHub names no head commit" {
  jq '.head.sha = ""' "${FIX}/pull.json" >"${GH_FIXTURE_DIR}/pull.json"
  run comment
  [ "$status" -eq 1 ]
  assert_one_error "no head commit"
}

@test "C17 rejects a malformed DATA_SHA before calling gh" {
  local v
  for v in abc "${DATA%?}" "$(printf '%s' "${DATA}" | tr 'a-f' 'A-F')" "../../etc" \
    "${DATA}0123456789" "${DATA}${DATA}ab" "g${DATA#?}"; do
    echo "case: [${v}]"
    rm -f "${GH_CALL_LOG}"
    DATA_SHA="${v}" run comment
    [ "$status" -eq 1 ]
    assert_one_error "DATA_SHA"
    [ ! -e "${GH_CALL_LOG}" ]
  done
}

@test "C26 names the missing variable in one error when a required input is unset or empty" {
  local v form
  for v in REPO PR_NUMBER HEAD_SHA DATA_SHA ASSETS_DIR GH_TOKEN; do
    for form in unset empty; do
      echo "case: ${v} ${form}"
      rm -f "${GH_CALL_LOG}"
      (
        if [ "${form}" = unset ]; then unset "${v}"; else export "${v}="; fi
        run comment
        [ "$status" -eq 1 ]
        [ "$(count_lines '^::error::' "${output}")" -eq 1 ]
        [ "$(printf '%s\n' "${output}" | grep '^::error::')" = "::error::${v} is required" ]
      )
      [ "$(writes)" -eq 0 ]
      [ ! -e "${GH_CALL_LOG}" ]
    done
  done
}

@test "C22 fails when the manifest or the drawn graph is missing" {
  local f
  for f in manifest.json drawn.graph.json; do
    echo "case: ${f} missing"
    cp "${FIX}/${f}" "${ASSETS_DIR}/${f}"
    rm "${ASSETS_DIR}/${f}"
    run comment
    [ "$status" -eq 1 ]
    assert_one_error "${f}"
    cp "${FIX}/${f}" "${ASSETS_DIR}/${f}"
  done
}

# --- the no-diagram note (SPEC-013, NFR-058) ----------------------------------

@test "C27 a graph that failed the grounding checks gets a new pinned note" {
  note_mode
  run comment
  [ "$status" -eq 0 ]
  assert_note_written "${POST_LINE}"
  [ "$(count_lines '^::' "${output}")" -eq 0 ]
}

@test "C28 the note replaces an earlier diagram instead of leaving it up" {
  note_mode
  use_comments own
  run comment
  [ "$status" -eq 0 ]
  assert_note_written "${PATCH_LINE}"
  refute_in_body "stale-link.test"
  refute_in_body "<details"
}

@test "C27 the note carries no model string and ignores the diagram inputs" {
  note_mode
  export DISPOSITIONS_URL="${VALID_URL}"
  cp "${FIX}/hostile.drawn.graph.json" "${BATS_TEST_TMPDIR}/assets/drawn.graph.json"
  export ASSETS_DIR="${BATS_TEST_TMPDIR}/assets" DATA_SHA="not a sha"
  run comment
  [ "$status" -eq 0 ]
  assert_note_written "${POST_LINE}"
  refute_in_body "${VALID_URL}"
  refute_in_body "phish.test"
}

@test "C29 comment.sh refuses a GROUNDED that is not true or false before any gh call" {
  local v
  for v in yes TRUE False 1 " true"; do
    echo "case: [${v}]"
    rm -f "${GH_CALL_LOG}"
    GROUNDED="${v}" run comment
    [ "$status" -eq 1 ]
    assert_one_error "GROUNDED"
    [ ! -e "${GH_CALL_LOG}" ]
  done
  rm -f "${GH_CALL_LOG}"
  GROUNDED="" run comment
  [ "$status" -eq 1 ]
  assert_one_error "GROUNDED is required"
  [ ! -e "${GH_CALL_LOG}" ]
}

@test "C30 the note refuses a RUN_ID that is not digits before any gh call" {
  local v
  note_mode
  for v in 12a -1 " 12" 1e3 $'123\n' $'1\n::error::forged'; do
    echo "case: [${v}]"
    rm -f "${GH_CALL_LOG}"
    RUN_ID="${v}" run comment
    [ "$status" -eq 1 ]
    assert_one_error "RUN_ID"
    [ ! -e "${GH_CALL_LOG}" ]
  done
  unset RUN_ID
  run comment
  [ "$status" -eq 1 ]
  assert_one_error "RUN_ID"
}

@test "C31 a stale head writes no note" {
  note_mode
  jq '.head.sha = "ffffffffffffffffffffffffffffffffffffffff"' "${FIX}/pull.json" >"${GH_FIXTURE_DIR}/pull.json"
  use_comments own
  run comment
  [ "$status" -eq 0 ]
  [ "$(count_lines '^::notice::' "${output}")" -eq 1 ]
  [ "$(count_lines '^::(error|warning)::' "${output}")" -eq 0 ]
  [ "$(writes)" -eq 0 ]
}

@test "C32 HEAD_SHA, REPO and PR_NUMBER are validated in both modes before any gh call" {
  local mode value
  local upper
  upper="$(printf '%s' "${HEAD}" | tr 'a-f' 'A-F')"

  rejects() { # name value
    echo "case: ${mode} $1=[$2]"
    rm -f "${GH_CALL_LOG}"
    (
      export GROUNDED="${mode}" RUN_ID="${RUN}"
      export "$1=$2"
      run comment
      [ "$status" -eq 1 ]
      [ "$(count_lines '^::error::' "${output}")" -eq 1 ]
      printf '%s\n' "${output}" | grep -F '::error::' | grep -qF "$1"
    )
    [ "$(writes)" -eq 0 ]
    [ ! -e "${GH_CALL_LOG}" ]
  }

  for mode in true false; do
    for value in abc "${HEAD%?}" "${HEAD}0" "${upper}"; do rejects HEAD_SHA "${value}"; done
    for value in acme "acme/widgets) x" "../acme/widgets" "acme/widgets/extra" "acme/wid gets"; do rejects REPO "${value}"; done
    for value in abc "7 8" "7/../8" "-7" "7?x=1"; do rejects PR_NUMBER "${value}"; done
  done
}

@test "C33 a foreign comment carrying the marker is not patched by the note" {
  note_mode
  use_comments foreign
  run comment
  [ "$status" -eq 0 ]
  assert_note_written "${POST_LINE}"
}
