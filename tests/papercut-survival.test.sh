#!/usr/bin/env bash
# Tests that a capture survives the end of its session, and that one which is
# killed anyway is reported and cleaned up at the next session start. Run:
#   bash tests/papercut-survival.test.sh
#
# The stub extractor blocks on a file rather than sleeping, so each case kills
# its run at a known point: during extraction.

set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/test_prelude.sh"

script_dir="$(cd "$(dirname "$0")/../scripts" && pwd)"
capture="$script_dir/papercut-capture.sh"
sweep="$script_dir/papercut-sweep.sh"
fixtures="$(cd "$(dirname "$0")" && pwd)/fixtures"

fail=0
workdir="$(mktemp -d "${TMPDIR:-/tmp}/papercut-test.XXXXXX")"
trap 'touch "$workdir"/*/release 2>/dev/null; rm -rf "$workdir"' EXIT

pass() { printf 'PASS: %s\n' "$1"; }
fail_test() {
  printf 'FAIL: %s\n' "$1"
  fail=1
}
check() { # check <description> <command...>
  local desc="$1"
  shift
  if "$@"; then pass "$desc"; else fail_test "$desc"; fi
}

wait_for() { # wait_for <command...>, up to 15s
  local i=0
  while [ "$i" -lt 150 ]; do
    "$@" 2>/dev/null && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# new_case <name>: isolated state in $dir, exported for whatever runs next.
new_case() {
  dir="$workdir/$1"
  mkdir -p "$dir/tmp" "$dir/bin"
  cp "$fixtures/nontrivial_turns.jsonl" "$dir/transcript.jsonl"
  printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' \
    "$dir/transcript.jsonl" "$1" "$dir" >"$dir/payload.json"
  cat >"$dir/extractor" <<STUB
#!/usr/bin/env bash
cat >/dev/null
touch "$dir/started"
i=0
while [ ! -e "$dir/release" ] && [ \$i -lt 200 ]; do sleep 0.1; i=\$((i + 1)); done
echo '[{"category":"harness_config","severity":"low","title":"survived","description":"d"}]'
STUB
  # The gate reads the real hostname to pick a profile; pin a non-strict one.
  cat >"$dir/append" <<STUB
#!/usr/bin/env bash
exec python3 -c '
import runpy, socket, sys
socket.gethostname = lambda: "some-laptop"
sys.argv = ["papercut_append.py"] + sys.argv[1:]
runpy.run_path("$script_dir/papercut_append.py", run_name="__main__")
' "\$@"
STUB
  chmod +x "$dir/extractor" "$dir/append"
  export PAPERCUT_PROCESSED_DIR="$dir/processed" PAPERCUT_CAPTURE_LOCKDIR="$dir/locks" \
    PAPERCUT_LOG="$dir/capture.log" PAPERCUT_EXTRACTOR_CMD="$dir/extractor" \
    PAPERCUT_APPEND_CMD="$dir/append" PAPERCUT_SPOOL="$dir/spool.jsonl" \
    PAPERCUT_LOCK="$dir/.spool.lock" PAPERCUT_ANCHORS_DIR="$dir/anchors" \
    PAPERCUT_REVIEW_FILE="$dir/scrub-review.jsonl"
}

run_sweep() { env TMPDIR="$dir/tmp" "$@" bash "$sweep" <<<'{"session_id":"next"}'; }
temp_count() { find "$dir/tmp" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' '; }
logged() { grep -qF "$1" "$dir/capture.log"; }
not_logged() { ! logged "$1"; }
age_temp() {
  python3 -c '
import os, sys, time
t = time.time() - 7200
for root, dirs, files in os.walk(sys.argv[1], topdown=False):
    for n in files + dirs:
        os.utime(os.path.join(root, n), (t, t))
' "$1"
}

# in_group <command...>: background it as a process group leader, pid in $group.
in_group() {
  python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@" &
  group=$!
}

# fake_session: runs the hook as the manifest does, then stays open.
fake_session='bash "$1" --detach <"$2"; touch "$3"; sleep 30'

# --- 1. The session is killed during extraction; the record still lands. ----
new_case parent-killed
# The session's directory goes too, as when a worktree is torn down.
mkdir "$dir/worktree"
cat >"$dir/append-in-cwd" <<STUB
#!/usr/bin/env bash
pwd -P >"$dir/cwd"
exec "$dir/append" "\$@"
STUB
chmod +x "$dir/append-in-cwd"
in_group env TMPDIR="$dir/tmp" PAPERCUT_APPEND_CMD="$dir/append-in-cwd" \
  bash -c "cd '$dir/worktree'; $fake_session" _ "$capture" "$dir/payload.json" "$dir/hook-returned"
check "hook returns while the extractor is still running" wait_for test -e "$dir/hook-returned"
check "extraction starts" wait_for test -e "$dir/started"
kill -9 -"$group"
wait "$group" 2>/dev/null
rmdir "$dir/worktree"
touch "$dir/release"
check "session killed during extraction: record is still appended" wait_for grep -q '"title": *"survived"' "$dir/spool.jsonl"
check "session killed during extraction: outcome logged" wait_for logged "accept reason=appended"
check "capture does not run in the session's directory" grep -qx / "$dir/cwd"

# --- 2. Same, but the host kills the whole cgroup, as T3 Code does. ---------
# setsid alone does not survive this one.
if command -v systemd-run >/dev/null 2>&1 \
  && systemd-run --user --scope --quiet --collect true </dev/null >/dev/null 2>&1; then
  new_case cgroup-killed
  unit="papercut-test-$$"
  env TMPDIR="$dir/tmp" systemd-run --user --scope --quiet --collect --unit="$unit" \
    bash -c "$fake_session" _ "$capture" "$dir/payload.json" "$dir/hook-returned" >/dev/null 2>&1 &
  session=$!
  wait_for test -e "$dir/hook-returned"
  systemctl --user kill --signal=SIGKILL "$unit.scope"
  wait "$session" 2>/dev/null
  touch "$dir/release"
  check "cgroup killed as the hook returns: record is still appended" wait_for grep -q '"title": *"survived"' "$dir/spool.jsonl"
else
  printf 'SKIP: cgroup kill (no systemd user manager here)\n'
fi

# --- 3. The choice of scope or plain setsid, without needing systemd. -------
if [ "$(uname)" = "Linux" ]; then
  for mode in works broken dies-after-probe; do
    new_case "systemd-run-$mode"
    touch "$dir/release"
    cat >"$dir/bin/systemd-run" <<STUB
#!/usr/bin/env bash
[ "$mode" != broken ] || exit 1
while [ "\${1#--}" != "\$1" ]; do shift; done
[ "\$1" = true ] || touch "$dir/scoped"
[ "\$1" = true ] || [ "$mode" = works ] || exit 1
exec "\$@"
STUB
    chmod +x "$dir/bin/systemd-run"
    PATH="$dir/bin:$PATH" TMPDIR="$dir/tmp" bash "$capture" --detach <"$dir/payload.json"
    check "systemd-run $mode: capture completes" wait_for logged "accept reason=appended"
    if [ "$mode" = works ]; then
      check "systemd-run works: capture ran inside a scope" test -e "$dir/scoped"
    fi
  done
fi

# --- 4. The recursion guard comes before the detach. ------------------------
new_case guard
PAPERCUT_EXTRACTOR_RUN=1 bash "$capture" --detach <"$dir/payload.json"
sleep 0.5
check "recursion guard: --detach starts nothing" test ! -e "$dir/capture.log"

# --- 5. SIGKILL a run: the next session start reports it and removes its
# files. A live run, mid-extraction beside it, is neither reported nor touched.
new_case killed
in_group env TMPDIR="$dir/tmp" bash -c 'exec bash "$1" <"$2"' _ "$capture" "$dir/payload.json"
wait_for test -e "$dir/started"
kill -9 -"$group"
wait "$group" 2>/dev/null
mkdir "$dir/tmp/papercut-extractor.AbC123"
touch "$dir/tmp/papercut-extractor.AbC123/transcript.jsonl"
: >"$dir/tmp/papercut-capture.notes"
age_temp "$dir/tmp"
check "SIGKILL leaves the run's temp files behind (precondition)" test "$(temp_count)" -eq 5

# The live run shares the dead one's state, under another session id.
rm -f "$dir/started"
sed 's/"session_id":"killed"/"session_id":"live"/' "$dir/payload.json" >"$dir/live.json"
TMPDIR="$dir/tmp" bash "$capture" <"$dir/live.json" &
live=$!
wait_for test -e "$dir/started"
run_sweep
check "next session start: abandoned run is reported" logged "abandoned reason=no-outcome session=killed accepted="
check "next session start: live run is not reported" not_logged "no-outcome session=live"
check "next session start: dead run's files gone, live run's and a near-miss name kept" test "$(temp_count)" -eq 4
run_sweep
check "an abandoned run is reported once" test "$(grep -c 'no-outcome' "$dir/capture.log")" -eq 1
# As after a suspend: the live run is now older than the limit itself.
age_temp "$dir/tmp"
age_temp "$dir/processed"
run_sweep
check "a live run older than the limit keeps its files" test "$(temp_count)" -eq 4
touch "$dir/release"
wait "$live"
check "the live run then finishes normally" logged "accept reason=appended session=live"
check "a finished run leaves nothing to report" test -z "$(find "$dir/processed" -name '*.inflight')"

# --- 6. A re-fire for the same session also reports the run that died. ------
new_case refire
in_group env TMPDIR="$dir/tmp" bash -c 'exec bash "$1" <"$2"' _ "$capture" "$dir/payload.json"
wait_for test -e "$dir/started"
kill -9 -"$group"
wait "$group" 2>/dev/null
touch "$dir/release"
TMPDIR="$dir/tmp" bash "$capture" <"$dir/payload.json"
check "re-fire reports the abandoned run" logged "abandoned reason=no-outcome session=refire"
check "re-fire records the papercut" logged "accept reason=appended session=refire"

# --- 7. A symlink with a matching name is unlinked, never followed. ---------
new_case symlink
mkdir "$dir/precious"
touch "$dir/precious/file"
ln -s "$dir/precious" "$dir/tmp/papercut-extractor.AbC123"
run_sweep PAPERCUT_TMP_TTL_MINUTES=0
check "a link's target is untouched" test -e "$dir/precious/file"

if [ "$fail" -eq 0 ]; then
  printf '\nAll papercut-survival tests passed.\n'
else
  printf '\nSome papercut-survival tests FAILED.\n'
fi
exit "$fail"
