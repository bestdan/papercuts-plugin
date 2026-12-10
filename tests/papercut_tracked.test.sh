#!/usr/bin/env bash
# Tests for papercut_tracked.py — the tracked index across registered repos:
# repo dedupe from the owners registry, body-vs-comment carrier matching
# (body wins), the totalCount completeness assertion, the per-issue comment
# overflow fetch, the no-search-API contract, and merged-PR bodies as
# carriers.
# Run:
#   bash tests/papercut_tracked.test.sh

set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/test_prelude.sh"

script="$(dirname "$0")/../scripts/papercut_tracked.py"
fail=0
workdir="$(mktemp -d "${TMPDIR:-/tmp}/papercut-tracked-test.XXXXXX")"
trap 'rm -rf "$workdir"' EXIT

unset PAPERCUT_LEDGER_DIR

next_dir() {
  local d
  d="$workdir/$RANDOM$RANDOM"
  mkdir -p "$d"
  printf '%s' "$d"
}

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    printf 'ok   (%s)\n' "$desc"
  else
    printf 'FAIL (%s: expected %q, got %q)\n' "$desc" "$expected" "$actual"
    fail=1
  fi
}

assert_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    printf 'ok   (%s)\n' "$desc"
  else
    printf 'FAIL (%s: expected to find %q in %q)\n' "$desc" "$needle" "$haystack"
    fail=1
  fi
}

assert_not_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    printf 'FAIL (%s: did not expect to find %q in %q)\n' "$desc" "$needle" "$haystack"
    fail=1
  else
    printf 'ok   (%s)\n' "$desc"
  fi
}

# jq-free field extraction: python one-liners over $out.
jget() {
  # jget <python expression over `d`> -- $out is the JSON text
  printf '%s' "$out" | python3 -c "
import json, sys
d = json.loads(sys.stdin.read())
print($1)
"
}

# --- shared fixtures: a stub gh, a config, ids ---

stub_gh="$workdir/stub-gh.sh"
fixtures="$workdir/fixtures"
mkdir -p "$fixtures"
call_log="$workdir/calls.log"

cat >"$stub_gh" <<'STUB'
#!/usr/bin/env bash
{
  echo "=== CALL ==="
  printf '%s\n' "$@"
} >>"$STUB_CALL_LOG"

if [ "$1" = "api" ] && [ "$2" = "graphql" ]; then
  owner=""
  name=""
  listing="issues"
  while [ $# -gt 0 ]; do
    case "$1" in
      -F)
        shift
        case "$1" in
          owner=*) owner="${1#owner=}" ;;
          name=*) name="${1#name=}" ;;
        esac
        ;;
      -f)
        shift
        case "$1" in
          query=*pullRequests*) listing="prs" ;;
        esac
        ;;
    esac
    shift
  done
  if [ "$listing" = "prs" ]; then
    # A repo with no PR fixture has merged no PRs.
    fixture="$STUB_FIXTURES_DIR/${owner}__${name}__prs.json"
    if [ -f "$fixture" ]; then
      cat "$fixture"
    else
      echo '[{"data": {"repository": {"pullRequests": {"totalCount": 0, "pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": []}}}}]'
    fi
    exit 0
  fi
  fixture="$STUB_FIXTURES_DIR/${owner}__${name}.json"
  if [ -f "$fixture" ]; then
    cat "$fixture"
    exit 0
  fi
  echo "stub gh: no graphql fixture for $owner/$name" >&2
  exit 1
elif [ "$1" = "api" ] && [ "$2" = "--paginate" ]; then
  path="$3"
  rest="${path#repos/}"
  owner="${rest%%/*}"
  rest="${rest#*/}"
  name="${rest%%/*}"
  rest="${rest#*/}"
  number="${rest#issues/}"
  number="${number%%/*}"
  fixture="$STUB_FIXTURES_DIR/${owner}__${name}__${number}_comments.json"
  if [ -f "$fixture" ]; then
    cat "$fixture"
    exit 0
  fi
  echo "stub gh: no comments fixture for $path" >&2
  exit 1
fi
echo "stub gh: unrecognized invocation: $*" >&2
exit 1
STUB
chmod +x "$stub_gh"

export STUB_CALL_LOG="$call_log"
export STUB_FIXTURES_DIR="$fixtures"
export PAPERCUT_GH_CMD="$stub_gh"

config="$workdir/config.toml"
cat >"$config" <<'EOF'
[ledger]
repo = "you/papercuts-ledger"
EOF
export PAPERCUT_CONFIG="$config"

id_a="pc_aaaaaaaa-0000-4000-8000-000000000001"
id_b="pc_bbbbbbbb-0000-4000-8000-000000000002"
id_c="pc_cccccccc-0000-4000-8000-000000000003"
id_d="pc_dddddddd-0000-4000-8000-000000000004"
id_e="pc_eeeeeeee-0000-4000-8000-000000000005"
id_f="pc_ffffffff-0000-4000-8000-000000000006"
id_g="pc_a1a1a1a1-0000-4000-8000-000000000007"
id_h="pc_a2a2a2a2-0000-4000-8000-000000000008"
id_i="pc_a3a3a3a3-0000-4000-8000-000000000009"
id_j="pc_a4a4a4a4-0000-4000-8000-00000000000a"
id_k="pc_a5a5a5a5-0000-4000-8000-00000000000b"
id_l="pc_a6a6a6a6-0000-4000-8000-00000000000c"
id_m="pc_b1b1b1b1-0000-4000-8000-00000000000d"
id_n="pc_b2b2b2b2-0000-4000-8000-00000000000e"
id_o="pc_b3b3b3b3-0000-4000-8000-00000000000f"
id_p="pc_b4b4b4b4-0000-4000-8000-000000000010"
id_q="pc_b5b5b5b5-0000-4000-8000-000000000011"
id_r="pc_b6b6b6b6-0000-4000-8000-000000000012"
id_s="pc_b7b7b7b7-0000-4000-8000-000000000013"
id_t="pc_b8b8b8b8-0000-4000-8000-000000000014"
id_u="pc_c1c1c1c1-0000-4000-8000-000000000015"
id_v="pc_c2c2c2c2-0000-4000-8000-000000000016"
id_w="pc_c3c3c3c3-0000-4000-8000-000000000017"
id_x="pc_c4c4c4c4-0000-4000-8000-000000000018"
id_y="pc_c5c5c5c5-0000-4000-8000-000000000019"
id_z="pc_c6c6c6c6-0000-4000-8000-00000000001a"
id_aa="pc_c7c7c7c7-0000-4000-8000-00000000001b"
id_ab="pc_c8c8c8c8-0000-4000-8000-00000000001c"
id_ac="pc_c9c9c9c9-0000-4000-8000-00000000001d"
id_ad="pc_d1d1d1d1-0000-4000-8000-00000000001e"
id_ae="pc_d2d2d2d2-0000-4000-8000-00000000001f"
id_af="pc_d3d3d3d3-0000-4000-8000-000000000020"
id_ag="pc_e1e1e1e1-0000-4000-8000-000000000021"
id_ah="pc_e2e2e2e2-0000-4000-8000-000000000022"
id_ai="pc_e3e3e3e3-0000-4000-8000-000000000023"

run_tracked() {
  # run_tracked <open-file-or-"-"> [extra args...] -- sets $out, $err, $rc
  local openfile="$1"
  shift
  if [ "$openfile" = "-" ]; then
    out="$(python3 "$script" "$@" </dev/null 2>"$workdir/stderr")"
  else
    out="$(cat "$openfile" | python3 "$script" "$@" 2>"$workdir/stderr")"
  fi
  rc=$?
  err="$(cat "$workdir/stderr")"
}

# =====================================================================
# Main scenario: two owners sharing a repo, plus a distinct unowned repo.
# Exercises: dedupe, body-source, comment-source, mixed carriers on the
# same prefix (cases 1-4, 8, 9, 10), and --open vs stdin (case 12).
# =====================================================================

owners_main="$workdir/owners-main.toml"
cat >"$owners_main" <<'EOF'
[unowned]
repo = "acme/ledger"

[owners.alpha]
tracker = "gh-issue"
repo = "acme/alpha"
scope = "alpha stuff"

[owners.beta]
tracker = "gh-issue"
repo = "acme/alpha"
scope = "beta stuff, shares alpha's repo"
EOF

cat >"$fixtures/acme__alpha.json" <<EOF
[
  {"data": {"repository": {"issues": {"totalCount": 3, "pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": [
    {"number": 1, "state": "OPEN", "stateReason": null, "url": "https://github.com/acme/alpha/issues/1", "title": "t1", "body": "Fixes $id_a thanks", "labels": {"nodes": [{"name": "papercut"}]}, "comments": {"totalCount": 0, "nodes": []}},
    {"number": 2, "state": "OPEN", "stateReason": null, "url": "https://github.com/acme/alpha/issues/2", "title": "t2", "body": "no id here", "labels": {"nodes": []}, "comments": {"totalCount": 1, "nodes": [{"body": "consolidated: pc_bbbbbbbb"}]}},
    {"number": 4, "state": "CLOSED", "stateReason": "COMPLETED", "url": "https://github.com/acme/alpha/issues/4", "title": "t4", "body": "Fixed by $id_c", "labels": {"nodes": []}, "comments": {"totalCount": 0, "nodes": []}}
  ]}}}}
]
EOF

cat >"$fixtures/acme__ledger.json" <<EOF
[
  {"data": {"repository": {"issues": {"totalCount": 2, "pageInfo": {"hasNextPage": true, "endCursor": "c1"}, "nodes": [
    {"number": 10, "state": "OPEN", "stateReason": null, "url": "https://github.com/acme/ledger/issues/10", "title": "t10", "body": "", "labels": {"nodes": []}, "comments": {"totalCount": 1, "nodes": [{"body": "tracking pc_cccccccc here too"}]}}
  ]}}}},
  {"data": {"repository": {"issues": {"totalCount": 2, "pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": [
    {"number": 20, "state": "OPEN", "stateReason": null, "url": "https://github.com/acme/ledger/issues/20", "title": "t20", "body": "Full id here: $id_b", "labels": {"nodes": []}, "comments": {"totalCount": 0, "nodes": []}}
  ]}}}}
]
EOF

open_main="$workdir/open-main.jsonl"
cat >"$open_main" <<EOF
{"id": "$id_a"}
{"id": "$id_b"}
{"id": "$id_c"}
{"id": "$id_d"}
EOF

export PAPERCUT_OWNERS="$owners_main"
run_tracked "$open_main"
assert_eq "main scenario: exit 0" "0" "$rc"

assert_eq "case 1: aaaaaaaa has one entry" "1" "$(jget "len(d['index']['pc_aaaaaaaa'])")"
assert_eq "case 1: aaaaaaaa source is body" "body" "$(jget "d['index']['pc_aaaaaaaa'][0]['source']")"
assert_eq "case 1: aaaaaaaa full_id" "$id_a" "$(jget "d['index']['pc_aaaaaaaa'][0]['full_id']")"
assert_eq "case 1: aaaaaaaa state" "OPEN" "$(jget "d['index']['pc_aaaaaaaa'][0]['state']")"
assert_eq "case 1: aaaaaaaa url" "https://github.com/acme/alpha/issues/1" "$(jget "d['index']['pc_aaaaaaaa'][0]['url']")"
assert_eq "case 1: aaaaaaaa labels" "papercut" "$(jget "','.join(d['index']['pc_aaaaaaaa'][0]['labels'])")"

assert_eq "case 3: bbbbbbbb has two entries (comment + body)" "2" "$(jget "len(d['index']['pc_bbbbbbbb'])")"
assert_eq "case 2/3: bbbbbbbb#1 is acme/alpha#2, source comment" "acme/alpha 2 comment" "$(jget "'%s %s %s' % (d['index']['pc_bbbbbbbb'][0]['repo'], d['index']['pc_bbbbbbbb'][0]['number'], d['index']['pc_bbbbbbbb'][0]['source'])")"
assert_eq "case 2/3: bbbbbbbb#2 is acme/ledger#20, source body" "acme/ledger 20 body" "$(jget "'%s %s %s' % (d['index']['pc_bbbbbbbb'][1]['repo'], d['index']['pc_bbbbbbbb'][1]['number'], d['index']['pc_bbbbbbbb'][1]['source'])")"
assert_eq "case 3: both bbbbbbbb entries carry full_id" "$id_b $id_b" "$(jget "'%s %s' % (d['index']['pc_bbbbbbbb'][0]['full_id'], d['index']['pc_bbbbbbbb'][1]['full_id'])")"

assert_eq "case 4: cccccccc has two entries, distinct states, ordered by (repo,number)" "acme/alpha 4 CLOSED body|acme/ledger 10 OPEN comment" "$(jget "'|'.join('%s %s %s %s' % (e['repo'], e['number'], e['state'], e['source']) for e in d['index']['pc_cccccccc'])")"

assert_eq "case 9: dddddddd has no carrier and is absent from index" "absent" "$(jget "'absent' if 'pc_dddddddd' not in d['index'] else 'present'")"
assert_eq "case 9: every entry carries full_id" "ok" "$(jget "'ok' if all(e.get('full_id') for entries in d['index'].values() for e in entries) else 'missing'")"

assert_eq "case 8: calls.list equals number of distinct repos (2)" "2" "$(jget "d['calls']['list']")"
assert_eq "case 8: calls.pr_list equals number of distinct repos (2)" "2" "$(jget "d['calls']['pr_list']")"
assert_eq "main scenario: every issue entry is kind issue" "issue" "$(jget "','.join(sorted({e['kind'] for entries in d['index'].values() for e in entries}))")"
assert_eq "main scenario: calls.comments is 0 (no overflow)" "0" "$(jget "d['calls']['comments']")"

assert_eq "case 10: two pages in acme/ledger merged into 2 issues" "2" "$(jget "sum(1 for entries in d['index'].values() for e in entries if e['repo'] == 'acme/ledger')")"

assert_not_contains "case 7: call log names no search invocation" "$(cat "$call_log")" "search"
assert_not_contains "case 7: call log names no --search flag" "$(cat "$call_log")" "--search"

# --- case 12: --open <file> gives the same result as stdin ---
out_stdin="$out"
run_tracked "$open_main" --open "$open_main"
out_open_flag="$out"
assert_eq "case 12: --open and stdin agree" "$out_stdin" "$out_open_flag"

# =====================================================================
# Case 5: totalCount mismatch -> non-zero exit naming the repo and numbers.
# =====================================================================

: >"$call_log"
owners_gamma="$workdir/owners-gamma.toml"
cat >"$owners_gamma" <<'EOF'
[unowned]
repo = "acme/gamma"
EOF
cat >"$fixtures/acme__gamma.json" <<'EOF'
[
  {"data": {"repository": {"issues": {"totalCount": 5, "pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": [
    {"number": 1, "state": "OPEN", "stateReason": null, "url": "https://github.com/acme/gamma/issues/1", "title": "g1", "body": "", "labels": {"nodes": []}, "comments": {"totalCount": 0, "nodes": []}},
    {"number": 2, "state": "OPEN", "stateReason": null, "url": "https://github.com/acme/gamma/issues/2", "title": "g2", "body": "", "labels": {"nodes": []}, "comments": {"totalCount": 0, "nodes": []}}
  ]}}}}
]
EOF
export PAPERCUT_OWNERS="$owners_gamma"
run_tracked "-"
assert_eq "case 5: totalCount mismatch: exit 1" "1" "$rc"
assert_contains "case 5: stderr names the repo" "$err" "acme/gamma"
assert_contains "case 5: stderr names the collected count" "$err" "2"
assert_contains "case 5: stderr names totalCount" "$err" "5"

# =====================================================================
# Case 6: comment overflow -- totalCount 101 exceeds the 100 node cap, the
# per-issue comments call is made, and calls.comments is 1.
# =====================================================================

: >"$call_log"
owners_epsilon="$workdir/owners-epsilon.toml"
cat >"$owners_epsilon" <<'EOF'
[unowned]
repo = "acme/epsilon"
EOF
python3 - "$fixtures/acme__epsilon.json" <<'PY'
import json
import sys

nodes = [{"body": ""} for _ in range(100)]
doc = [{"data": {"repository": {"issues": {
    "totalCount": 1,
    "pageInfo": {"hasNextPage": False, "endCursor": None},
    "nodes": [{
        "number": 1,
        "state": "OPEN",
        "stateReason": None,
        "url": "https://github.com/acme/epsilon/issues/1",
        "title": "e1",
        "body": "",
        "labels": {"nodes": []},
        "comments": {"totalCount": 101, "nodes": nodes},
    }],
}}}}]
with open(sys.argv[1], "w") as f:
    json.dump(doc, f)
PY
cat >"$fixtures/acme__epsilon__1_comments.json" <<EOF
[{"body": "overflow comment: $id_e"}]
EOF
open_epsilon="$workdir/open-epsilon.jsonl"
cat >"$open_epsilon" <<EOF
{"id": "$id_e"}
EOF
export PAPERCUT_OWNERS="$owners_epsilon"
run_tracked "$open_epsilon"
assert_eq "case 6: overflow scenario exits 0" "0" "$rc"
assert_eq "case 6: overflow-only prefix is indexed" "1" "$(jget "len(d['index']['pc_eeeeeeee'])")"
assert_eq "case 6: overflow entry source is comment" "comment" "$(jget "d['index']['pc_eeeeeeee'][0]['source']")"
assert_eq "case 6: calls.comments is 1" "1" "$(jget "d['calls']['comments']")"
assert_contains "case 6: call log shows the per-issue comments call" "$(cat "$call_log")" "repos/acme/epsilon/issues/1/comments"

# =====================================================================
# Case 13: merged PRs are carriers through a `Papercuts:` line in the body.
# The PR listing asks for MERGED only; a declared id is indexed as kind
# pull_request, state MERGED; an id the body only mentions in prose is not;
# ids not in the open set are ignored; the marker is case-insensitive; a
# `Papercuts:` line inside a fenced block (closed, closed only by a longer
# fence, or never closed) is an example, not a declaration; a bulleted,
# bold label counts; a bare label reads the bullet list under it, past a
# blank line before the first bullet, and stops at the list's end, at a
# fence, or at prose; a nested sub-bullet is not read; a label in indented
# code is not read; an inline code span opens no fence; a PR totalCount
# mismatch fails the run like an issue one.
# =====================================================================

: >"$call_log"
owners_zeta="$workdir/owners-zeta.toml"
cat >"$owners_zeta" <<'EOF'
[unowned]
repo = "acme/zeta"
EOF
cat >"$fixtures/acme__zeta.json" <<EOF
[
  {"data": {"repository": {"issues": {"totalCount": 1, "pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": [
    {"number": 1, "state": "OPEN", "stateReason": null, "url": "https://github.com/acme/zeta/issues/1", "title": "z1", "body": "tracks $id_b", "labels": {"nodes": []}, "comments": {"totalCount": 0, "nodes": []}}
  ]}}}}
]
EOF
cat >"$fixtures/acme__zeta__prs.json" <<EOF
[
  {"data": {"repository": {"pullRequests": {"totalCount": 25, "pageInfo": {"hasNextPage": true, "endCursor": "p1"}, "nodes": [
    {"number": 7, "url": "https://github.com/acme/zeta/pull/7", "title": "fix a", "body": "Summary.\n\nPapercuts: \`$id_a\`, pc_99999999", "labels": {"nodes": [{"name": "papercut"}]}}
  ]}}}},
  {"data": {"repository": {"pullRequests": {"totalCount": 25, "pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": [
    {"number": 8, "url": "https://github.com/acme/zeta/pull/8", "title": "fix b", "body": "  papercuts: pc_bbbbbbbb", "labels": {"nodes": []}},
    {"number": 9, "url": "https://github.com/acme/zeta/pull/9", "title": "tooling", "body": "Not resolved by this PR: $id_a. Example: pc_bbbbbbbb. Papercuts in prose: pc_bbbbbbbb", "labels": {"nodes": []}},
    {"number": 10, "url": "https://github.com/acme/zeta/pull/10", "title": "docs", "body": "Write it like this:\n\n\`\`\`\nPapercuts: $id_a\n\`\`\`\n\n~~~~\n~~~\nPapercuts: $id_b\n~~~~\n\nPapercuts: $id_f\n\n\`\`\`\nPapercuts: $id_a", "labels": {"nodes": []}},
    {"number": 11, "url": "https://github.com/acme/zeta/pull/11", "title": "bold", "body": "- **Papercuts**: $id_c", "labels": {"nodes": []}},
    {"number": 12, "url": "https://github.com/acme/zeta/pull/12", "title": "list", "body": "Fixes it.\n\n__Papercuts:__\n\n- \`$id_d\` -- the alpha widget breaks on save\n\n- $id_e after the list ended", "labels": {"nodes": []}},
    {"number": 13, "url": "https://github.com/acme/zeta/pull/13", "title": "nested", "body": "Papercuts:\n- $id_g\n  - a note on $id_h\n- $id_l", "labels": {"nodes": []}},
    {"number": 14, "url": "https://github.com/acme/zeta/pull/14", "title": "indented", "body": "Example:\n\n    Papercuts: $id_i\n\n- step one\n\n    \`\`\`\n    Papercuts: $id_i\n    \`\`\`", "labels": {"nodes": []}},
    {"number": 15, "url": "https://github.com/acme/zeta/pull/15", "title": "inline", "body": "\`\`\`inline\` span opens no fence\n\nPapercuts: $id_j", "labels": {"nodes": []}},
    {"number": 16, "url": "https://github.com/acme/zeta/pull/16", "title": "not a list", "body": "Papercuts:\n\`\`\`\n- $id_k\n\`\`\`\n\nPapercuts:\nprose first\n- $id_k", "labels": {"nodes": []}},
    {"number": 17, "url": "https://github.com/acme/zeta/pull/17", "title": "sibling", "body": "- Papercuts:\n- Testing: see $id_m", "labels": {"nodes": []}},
    {"number": 18, "url": "https://github.com/acme/zeta/pull/18", "title": "bulleted bare", "body": "- Papercuts:\n  - $id_n", "labels": {"nodes": []}},
    {"number": 19, "url": "https://github.com/acme/zeta/pull/19", "title": "code list", "body": "Papercuts:\n\n    - $id_o", "labels": {"nodes": []}},
    {"number": 20, "url": "https://github.com/acme/zeta/pull/20", "title": "fence in item", "body": "- step one\n\n  \`\`\`\n  Papercuts: $id_p\n  \`\`\`", "labels": {"nodes": []}},
    {"number": 21, "url": "https://github.com/acme/zeta/pull/21", "title": "shallower", "body": "Papercuts:\n  - $id_q\n- $id_r\n  - $id_s", "labels": {"nodes": []}},
    {"number": 22, "url": "https://github.com/acme/zeta/pull/22", "title": "three spaces", "body": "   Papercuts: $id_t", "labels": {"nodes": []}},
    {"number": 23, "url": "https://github.com/acme/zeta/pull/23", "title": "comment", "body": "<!-- template example\nPapercuts:\n- $id_u\n-->\n<!-- one line -->\nPapercuts: $id_v", "labels": {"nodes": []}},
    {"number": 24, "url": "https://github.com/acme/zeta/pull/24", "title": "wrapped", "body": "Papercuts:\n- $id_w -- a long note that\n  wraps onto pc_b6b6b6b6\n- $id_x", "labels": {"nodes": []}},
    {"number": 25, "url": "https://github.com/acme/zeta/pull/25", "title": "wrapped label", "body": "Papercuts:\n- $id_y -- see the\n  Papercuts: $id_z note", "labels": {"nodes": []}},
    {"number": 26, "url": "https://github.com/acme/zeta/pull/26", "title": "indented plain", "body": "   Papercuts:\n\n    - $id_aa", "labels": {"nodes": []}},
    {"number": 27, "url": "https://github.com/acme/zeta/pull/27", "title": "tab marker", "body": "  -\tPapercuts:\n        - $id_ab", "labels": {"nodes": []}},
    {"number": 28, "url": "https://github.com/acme/zeta/pull/28", "title": "short of text", "body": "Papercuts:\n- $id_ac\n ## Notes\n- $id_ad", "labels": {"nodes": []}},
    {"number": 29, "url": "https://github.com/acme/zeta/pull/29", "title": "wide marker", "body": "Papercuts:\n-   $id_ae -- a note that\n    wraps at the text\n-   $id_af", "labels": {"nodes": []}},
    {"number": 30, "url": "https://github.com/acme/zeta/pull/30", "title": "guidance comment", "body": "Papercuts:\n<!-- paste the ids\n     this PR fixes -->\n- $id_ag", "labels": {"nodes": []}},
    {"number": 31, "url": "https://github.com/acme/zeta/pull/31", "title": "comment in list", "body": "Papercuts:\n- $id_ah\n<!-- x -->\n- $id_ai", "labels": {"nodes": []}}
  ]}}}}
]
EOF
open_zeta="$workdir/open-zeta.jsonl"
cat >"$open_zeta" <<EOF
{"id": "$id_a"}
{"id": "$id_b"}
{"id": "$id_c"}
{"id": "$id_d"}
{"id": "$id_e"}
{"id": "$id_f"}
{"id": "$id_g"}
{"id": "$id_h"}
{"id": "$id_i"}
{"id": "$id_j"}
{"id": "$id_k"}
{"id": "$id_l"}
{"id": "$id_m"}
{"id": "$id_n"}
{"id": "$id_o"}
{"id": "$id_p"}
{"id": "$id_q"}
{"id": "$id_r"}
{"id": "$id_s"}
{"id": "$id_t"}
{"id": "$id_u"}
{"id": "$id_v"}
{"id": "$id_w"}
{"id": "$id_x"}
{"id": "$id_y"}
{"id": "$id_z"}
{"id": "$id_aa"}
{"id": "$id_ab"}
{"id": "$id_ac"}
{"id": "$id_ad"}
{"id": "$id_ae"}
{"id": "$id_af"}
{"id": "$id_ag"}
{"id": "$id_ah"}
{"id": "$id_ai"}
EOF
export PAPERCUT_OWNERS="$owners_zeta"
run_tracked "$open_zeta"
assert_eq "case 13: exit 0" "0" "$rc"
assert_eq "case 13: a declared id is indexed as a merged pull request" "pull_request MERGED papercuts_line https://github.com/acme/zeta/pull/7 $id_a" \
  "$(jget "' '.join(str(d['index']['pc_aaaaaaaa'][0][k]) for k in ('kind', 'state', 'source', 'url', 'full_id'))")"
assert_eq "case 13: PR entry keeps its labels" "papercut" "$(jget "','.join(d['index']['pc_aaaaaaaa'][0]['labels'])")"
assert_eq "case 13: an id on an issue and a lowercase-marker PR has both entries, by number (no fenced PR 10)" "issue:1:OPEN,pull_request:8:MERGED" \
  "$(jget "','.join('%s:%s:%s' % (e['kind'], e['number'], e['state']) for e in d['index']['pc_bbbbbbbb'])")"
assert_eq "case 13: ids a PR only mentions in prose or in a fenced block are not indexed" "7" "$(jget "','.join(str(e['number']) for e in d['index']['pc_aaaaaaaa'])")"
assert_eq "case 13: a bulleted, bold label declares its id" "11" "$(jget "','.join(str(e['number']) for e in d['index']['pc_cccccccc'])")"
assert_eq "case 13: a bare label declares the bullet list under it" "12" "$(jget "','.join(str(e['number']) for e in d['index']['pc_dddddddd'])")"
assert_eq "case 13: a bullet after the list has ended is not declared" "absent" "$(jget "'absent' if 'pc_eeeeeeee' not in d['index'] else 'present'")"
assert_eq "case 13: a label between closed fences and an unclosed one is declared" "10" "$(jget "','.join(str(e['number']) for e in d['index']['pc_ffffffff'])")"
assert_eq "case 13: a list reads its own bullets past a nested one" "13 13" \
  "$(jget "' '.join(str(e['number']) for k in ('pc_a1a1a1a1', 'pc_a6a6a6a6') for e in d['index'][k])")"
assert_eq "case 13: a nested sub-bullet is not declared" "absent" "$(jget "'absent' if 'pc_a2a2a2a2' not in d['index'] else 'present'")"
assert_eq "case 13: a label in indented code, or in a fence nested in a list, is not declared" "absent" "$(jget "'absent' if 'pc_a3a3a3a3' not in d['index'] else 'present'")"
assert_eq "case 13: a line opening with an inline code span opens no fence" "15" "$(jget "','.join(str(e['number']) for e in d['index']['pc_a4a4a4a4'])")"
assert_eq "case 13: a fence or prose after a bare label ends it" "absent" "$(jget "'absent' if 'pc_a5a5a5a5' not in d['index'] else 'present'")"
assert_eq "case 13: a bulleted bare label does not read the outer list's next item" "absent" "$(jget "'absent' if 'pc_b1b1b1b1' not in d['index'] else 'present'")"
assert_eq "case 13: a bulleted bare label reads the list nested under it" "18" "$(jget "','.join(str(e['number']) for e in d['index']['pc_b2b2b2b2'])")"
assert_eq "case 13: indented code under a bare label is not its list" "absent" "$(jget "'absent' if 'pc_b3b3b3b3' not in d['index'] else 'present'")"
assert_eq "case 13: a label in a fence inside a list item is not declared" "absent" "$(jget "'absent' if 'pc_b4b4b4b4' not in d['index'] else 'present'")"
assert_eq "case 13: a shallower bullet ends the list for good" "21 absent absent" \
  "$(jget "' '.join([','.join(str(e['number']) for e in d['index']['pc_b5b5b5b5'])] + ['absent' if k not in d['index'] else 'present' for k in ('pc_b6b6b6b6', 'pc_b7b7b7b7')])")"
assert_eq "case 13: a label indented three spaces is declared" "22" "$(jget "','.join(str(e['number']) for e in d['index']['pc_b8b8b8b8'])")"
assert_eq "case 13: a label in an HTML comment is not declared" "absent" "$(jget "'absent' if 'pc_c1c1c1c1' not in d['index'] else 'present'")"
assert_eq "case 13: a label after closed HTML comments is declared" "23" "$(jget "','.join(str(e['number']) for e in d['index']['pc_c2c2c2c2'])")"
assert_eq "case 13: a wrapped bullet keeps the list open" "24 24" \
  "$(jget "' '.join(str(e['number']) for k in ('pc_c3c3c3c3', 'pc_c4c4c4c4') for e in d['index'][k])")"
assert_eq "case 13: a wrapped bullet's continuation line is not read" "absent" "$(jget "'absent' if 'pc_b6b6b6b6' not in d['index'] else 'present'")"
assert_eq "case 13: a continuation line shaped like a label is not read" "25 absent" \
  "$(jget "','.join(str(e['number']) for e in d['index']['pc_c5c5c5c5']) + ' ' + ('absent' if 'pc_c6c6c6c6' not in d['index'] else 'present')")"
assert_eq "case 13: indented code under an indented plain label is not its list" "absent" "$(jget "'absent' if 'pc_c7c7c7c7' not in d['index'] else 'present'")"
assert_eq "case 13: indented code under a tab-marked label is not its list" "absent" "$(jget "'absent' if 'pc_c8c8c8c8' not in d['index'] else 'present'")"
assert_eq "case 13: a line short of the bullet's text ends the list" "28 absent" \
  "$(jget "','.join(str(e['number']) for e in d['index']['pc_c9c9c9c9']) + ' ' + ('absent' if 'pc_d1d1d1d1' not in d['index'] else 'present')")"
assert_eq "case 13: a wrap at a wide marker's text keeps the list open" "29 29" \
  "$(jget "' '.join(str(e['number']) for k in ('pc_d2d2d2d2', 'pc_d3d3d3d3') for e in d['index'][k])")"
assert_eq "case 13: a comment before the first bullet leaves the label waiting" "30" "$(jget "','.join(str(e['number']) for e in d['index']['pc_e1e1e1e1'])")"
assert_eq "case 13: a comment inside the list still ends it" "31 absent" \
  "$(jget "','.join(str(e['number']) for e in d['index']['pc_e2e2e2e2']) + ' ' + ('absent' if 'pc_e3e3e3e3' not in d['index'] else 'present')")"
assert_eq "case 13: an id not in the open set is not indexed" "absent" "$(jget "'absent' if 'pc_99999999' not in d['index'] else 'present'")"
assert_eq "case 13: calls.pr_list is 1" "1" "$(jget "d['calls']['pr_list']")"
assert_contains "case 13: the PR listing asks for merged PRs only" "$(cat "$call_log")" "states: [MERGED]"

python3 - "$fixtures/acme__zeta__prs.json" <<'PY2'
import json, sys
doc = json.load(open(sys.argv[1]))
doc[0]["data"]["repository"]["pullRequests"]["totalCount"] = 26
doc[1]["data"]["repository"]["pullRequests"]["totalCount"] = 26
json.dump(doc, open(sys.argv[1], "w"))
PY2
run_tracked "$open_zeta"
assert_eq "case 13: PR totalCount mismatch: exit 1" "1" "$rc"
assert_contains "case 13: PR mismatch names the repo and counts" "$err" "acme/zeta: collected 25 merged pull request(s) but totalCount is 26"

# =====================================================================
# Case 11: gh exits non-zero on graphql (no fixture present) -> exit 1.
# =====================================================================

: >"$call_log"
owners_delta="$workdir/owners-delta.toml"
cat >"$owners_delta" <<'EOF'
[unowned]
repo = "acme/delta"
EOF
export PAPERCUT_OWNERS="$owners_delta"
run_tracked "-"
assert_eq "case 11: gh failure on graphql: exit 1" "1" "$rc"

echo
if [ "$fail" -eq 0 ]; then
  echo "All papercut_tracked tests passed."
  exit 0
fi
echo "Some papercut_tracked tests FAILED."
exit 1
