#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The mutation harness. Applies one mutant to the shipping file, PROVES IT APPLIED, runs the
# suite, and restores the file -- whatever happens.
#
#     tools/mutate.sh score  [<name>...]     one line per mutant: PASSES passes, each scored
#     tools/mutate.sh run    <name>          one mutant, with its diff and the whole suite output
#     tools/mutate.sh list                   the mutants available
#     tools/mutate.sh check                  every mutant applies and restores, no suite run
#
# Environment: PASSES (default 2, for `score`), TARGET (default lib/beam_mcp/transport/http.ex),
# SCOPE (`all`, the default: the whole suite per mutant; or `derived`: the test files that
# name the target's module -- see below), TESTS (an explicit file list, overriding both).
#
# TWO THINGS A SCORE ROW SAYS THAT IT DID NOT USED TO. (1) A mutant that orphans a helper or a
# variable under `warnings_as_errors` fails COMPILATION: the suite exits 1 with no summary line
# and no failing test, which read exactly like a kill (three mutants had to be re-anchored by
# hand once that was noticed -- G-018). The row now reads `COMPILER-KILL -- not a kill`; a
# score with one is a score whose mutant must be re-anchored, not a survivor count. (2) Under
# SCOPE=derived the suite is the test files whose text names the target's module -- derived from
# the tree by grep, never hand-listed, and printed in the header -- so a tracer score costs
# seconds, not ten minutes (G-032). The cost of a scope is a mutant killed only by a test outside
# it (a census under test/beam_mcp/boundary, say), so a SURVIVOR under the scope -- derived or
# an explicit TESTS list alike -- is re-scored against the whole suite before the row calls it
# one: `SURVIVED-IN-SCOPE -> all: KILLED` is a kill; `-> all: SURVIVED` is a survivor. Kills are
# cheap; survivors are exact.
#
# WHY THIS FILE EXISTS AND IS TRACKED. Slice 003's record cites its scoring instrument as
# `$S/mut.sh <name>` where `$S` is a scratchpad directory on one machine. Nobody reading that
# record can re-run it, which makes the table a claim rather than a measurement -- the same rule
# CONVENTIONS.md states for archives ("written by a command that fetches it, or it does not
# exist") applied to the instrument instead of the artefact. The scratchpad copy also hard-coded
# a worktree path in every mutant script. Both are removed: the repository root comes from git,
# and each mutant is handed the file to mutate as its argument.
#
# THE PRISTINE COPY IS TAKEN FROM THE TREE IN FRONT OF YOU, NOT FROM A SNAPSHOT. The scratchpad
# version diffed against a `http.ex.pristine` file that had been copied by hand some time
# earlier, and carried a second copy named `.prerebase` because the first had gone stale. A
# stale pristine makes the printed diff describe a tree nobody is running. Here the pristine is
# made at the start of every invocation from the working file, and restored from it by a trap on
# EXIT, INT and TERM.
#
# THAT TRAP DOES NOT COVER SIGKILL, AND SAYING SO IS THE POINT. This header used to claim "an
# interrupted run cannot leave a mutated file behind". No trap catches SIGKILL, which is what a
# task stop sends, so the claim was false for the one interruption a runaway scoring loop is
# most likely to receive.
#
# The consequence is worse than a leftover file, and it is why the guard below exists. `pristine`
# is copied from the WORKING file. If a SIGKILL ever does leave a mutant on disk, the NEXT
# invocation adopts that mutant as its pristine, every "restore" afterwards restores the defect,
# and every diff prints clean because the mutant is now the baseline. A scoring instrument that
# silently adopts a defect as its reference is the exact failure this slice exists to remove, so
# the run REFUSES to start when its target is dirty rather than trusting what it finds.
#
# WHAT IT REFUSES. A mutant whose anchor no longer matches, or one that leaves the file byte
# identical, is reported as NOT-APPLIED and scored as nothing. CONVENTIONS.md: "a mutation
# reported as applied but never applied" is the family of defect this guards. The suite is never
# run over an unmutated file and called a score.
set -uo pipefail
# `cd ""` succeeds and stays put, so an empty answer (not in a checkout) must stop here.
_top=$(git rev-parse --show-toplevel) && [ -n "$_top" ] && cd "$_top" || { echo "$0: not inside a git checkout" >&2; exit 1; }

TARGET="${TARGET:-lib/beam_mcp/transport/http.ex}"
PASSES="${PASSES:-2}"
SCOPE="${SCOPE:-all}"
TESTS="${TESTS:-}"

# The derived scope: every tracked test file whose text names the target's module (its first
# `defmodule`), by full name or by its last alias segment. Printed, so the population is on the
# record with the score.
derive_tests() {
  local mod last
  mod=$(grep -m1 -oE '^defmodule [A-Za-z0-9_.]+' "$TARGET" | cut -d' ' -f2)
  [ -n "$mod" ] || return 1
  last=${mod##*.}
  git ls-files -- 'test/**/*_test.exs' 'test/*_test.exs' | while read -r f; do
    grep -qE "\b${mod//./\\.}\b|\b${last}\b" "$f" && echo "$f"
  done
}
MUTANTS_DIR="${MUTANTS_DIR:-tools/mutants}"

[ -f "$TARGET" ] || { echo "no such target file: $TARGET" >&2; exit 1; }

all_mutants() {
  local f
  for f in "$MUTANTS_DIR"/*.py; do
    [ -e "$f" ] || continue
    f="${f##*/}"
    printf '%s\n' "${f%.py}"
  done
}

# ONE RUN PER WORKTREE, ENFORCED. This script rewrites TARGET in place, so two runs in one
# worktree score each other's mutations and neither result means anything. Slice 006 round 1 saw
# exactly that happen live, with two reviewers in one worktree.
#
# The lock is a DIRECTORY, because mkdir is atomic on every filesystem this runs on and needs no
# flock -- which bash 3.2 on stock macOS does not ship. It lives under the git directory so it is
# never tracked and can never enter the REUSE step's population.
lockdir="$(git rev-parse --git-dir)/beam_mcp-mutate.lock"

pristine=""
restore() {
  [ -n "$pristine" ] && [ -f "$pristine" ] && cp "$pristine" "$TARGET"
  rm -f "$pristine"
  rmdir "$lockdir" 2>/dev/null
}
trap restore EXIT INT TERM

start() {
  # THE TARGET MUST BE THE COMMITTED FILE. See the SIGKILL note in the header: an uncommitted
  # target is indistinguishable from a mutant a killed run left behind, and adopting one as the
  # pristine corrupts every score that follows, silently and permanently.
  #
  # This is scoped to TARGET, not to the tree: a slice scoring mutants while its own test file
  # and records are uncommitted is normal and stays allowed. Only the file being mutated has to
  # be clean.
  #
  # It would also have stopped the incident this guard came from -- a reviewer who saw the target
  # modified mid-run, guessed at three lock paths that do not exist instead of reading `lockdir=`
  # in this file, concluded no run was active, and checked the target out from under a live
  # scoring loop. One mutant then scored against unmutated code, which reads as a SURVIVOR and is
  # really a kill: the direction of error this whole slice is about. The archive was discarded
  # rather than repaired, because a table with one unknown false survivor is not repairable by
  # inspection.
  if [ -n "$(git status --porcelain -- "$TARGET")" ] && [ "${MUTATE_ALLOW_DIRTY_TARGET:-0}" != "1" ]; then
    echo "REFUSING: $TARGET has uncommitted changes." >&2
    echo "The pristine copy is taken from the working file, so scoring against a dirty target" >&2
    echo "risks adopting a leftover mutant as the baseline -- see the header. Commit or revert" >&2
    echo "it, or set MUTATE_ALLOW_DIRTY_TARGET=1 if you have checked it yourself." >&2
    exit 1
  fi
  if ! mkdir "$lockdir" 2>/dev/null; then
    echo "REFUSING: another tools/mutate.sh holds $lockdir." >&2
    echo "It rewrites $TARGET in place, so two at once score each other's mutations." >&2
    echo "If no run is active, remove that directory." >&2
    exit 1
  fi
  pristine=$(mktemp "${TMPDIR:-/tmp}/beam_mcp-mutate.XXXXXXXX") || exit 1
  cp "$TARGET" "$pristine" || exit 1
}

# apply <name> -- 0 applied, 1 script failed, 2 file unchanged
apply() {
  local name="$1"
  cp "$pristine" "$TARGET" || return 1
  python3 "$MUTANTS_DIR/$name.py" "$TARGET" >/dev/null 2>&1 || return 1
  cmp -s "$pristine" "$TARGET" && return 2
  return 0
}

# The count line the suite prints, quoted rather than retyped, and the NAME of every test that
# failed. The scratchpad version kept only the count, and a count is where a harness flake hides:
# "160 tests, 1 failure" reads the same whether the failure is the mutant's or the instrument's.
# Slice 006 needed the names to tell those apart, so the instrument now keeps them.
suite() {
  local out rc summary
  # $1: the test files to run (empty = the whole suite).
  # shellcheck disable=SC2086
  out=$(mix test $1 2>&1); rc=$?
  # ExUnit's summary: `658 tests, 1 failure` (with `11 properties, ` before it since the
  # property tests landed -- the anchor missed that prefix from then until 023, G-065) through
  # Elixir 1.19; `Result: 667/669 passed (11/11 properties, 656/658 tests)` from 1.20.
  summary=$(printf '%s\n' "$out" | grep -E '^([0-9]+ propert(y|ies), )?[0-9]+ tests?, |^Result: ' | tail -1)
  if [ -z "$summary" ] && [ "$rc" -ne 0 ]; then
    # No summary and a non-zero exit: nothing ran. Under warnings_as_errors that is the mutant
    # orphaning a symbol -- a compiler kill, which says nothing about the tests (G-018).
    echo "COMPILER-KILL -- not a kill (no test ran)"
    printf '%s\n' "$out" | grep -E 'warning:|error:|Compilation failed' | head -3 | sed 's/^/        /'
    return "$rc"
  fi
  printf '%s\n' "$summary"
  printf '%s\n' "$out" | grep -E '^ +[0-9]+\) test ' | sed 's/^ *[0-9]*) test /        failed: /'
  # AND HOW MANY EXCHANGES PRODUCED NO MEASUREMENT. The Bandit harness repeats an exchange whose
  # response was destroyed in transit, and announces each one on stderr. Slice 006 round 1 found
  # that a scored run kept no trace of them -- `grep -c` over the scored archive returned 0 while
  # the rate archive held 166 -- so a defect the repeat absorbed was invisible in exactly the
  # artefact a verdict is read from. A row that needed repeats now says so.
  printf '%s\n' "$out" | grep -c 'produced no measurement' \
    | sed 's/^0$//; s/^\([1-9][0-9]*\)$/        exchanges repeated: \1/'
  return $rc
}

cmd="${1:-}"; shift || true
case "$cmd" in
  list)
    all_mutants
    ;;

  check)
    start
    for name in $(all_mutants); do
      apply "$name"
      case $? in
        0) echo "$name  applied ($(diff -u "$pristine" "$TARGET" | grep -c '^[-+][^-+]') changed line(s))" ;;
        1) echo "$name  SCRIPT-FAILED"; python3 "$MUTANTS_DIR/$name.py" "$TARGET" ;;
        2) echo "$name  NOT-APPLIED (file unchanged)" ;;
      esac
    done
    cp "$pristine" "$TARGET"
    cmp -s "$pristine" "$TARGET" && echo "restored: $TARGET is the file you started with"
    ;;

  run)
    name="${1:-}"
    [ -n "$name" ] || { echo "usage: tools/mutate.sh run <name>" >&2; exit 1; }
    [ -f "$MUTANTS_DIR/$name.py" ] || { echo "no such mutant: $name" >&2; exit 1; }
    start
    apply "$name"
    case $? in
      1) echo "$name: MUTATION SCRIPT FAILED"; python3 "$MUTANTS_DIR/$name.py" "$TARGET"; exit 9 ;;
      2) echo "$name: NOT APPLIED -- $TARGET is unchanged. Nothing was scored."; exit 9 ;;
    esac
    echo "=== $name: diff against the pristine $TARGET, proving the mutation applied ==="
    diff -u "$pristine" "$TARGET"
    echo "(diff exit $? -- 1 means the files differ, i.e. the mutation is on disk)"
    echo "=== $name: suite ==="
    out=$(mix test 2>&1); rc=$?; printf '%s\n' "$out"; echo "TEST_EXIT=$rc"
    [ "$rc" -eq 0 ] || printf '%s\n' "$out" | grep -qE '^([0-9]+ propert(y|ies), )?[0-9]+ tests?, |^Result: ' \
      || echo "COMPILER-KILL -- not a kill (no test ran)"
    ;;

  score)
    wanted="$*"
    [ -n "$wanted" ] || wanted=$(all_mutants)
    start
    scoped=""
    if [ -n "$TESTS" ]; then
      scoped="$TESTS"; scope_note="explicit (TESTS): $(echo "$TESTS" | wc -w) file(s)"
    elif [ "$SCOPE" = "derived" ]; then
      scoped=$(derive_tests | tr '\n' ' ')
      [ -n "$scoped" ] || { echo "SCOPE=derived: no test file names $TARGET's module; refusing to score against nothing" >&2; exit 1; }
      scope_note="derived: $(echo "$scoped" | wc -w) test file(s) naming $(grep -m1 -oE '^defmodule [A-Za-z0-9_.]+' "$TARGET" | cut -d' ' -f2) -- a survivor is re-scored against all"
    elif [ "$SCOPE" = "all" ]; then
      scope_note="all (the whole suite)"
    else
      echo "SCOPE must be all or derived, not '$SCOPE'" >&2; exit 1
    fi
    echo "target:  $TARGET"
    echo "passes:  $PASSES"
    echo "scope:   $scope_note"
    [ -z "$scoped" ] || printf '%s\n' $scoped | sed 's/^/           /'
    echo "tree:    $(git rev-parse HEAD)  dirty=$(git status --porcelain | wc -l)"
    for name in $wanted; do
      [ -f "$MUTANTS_DIR/$name.py" ] || { echo "$name  NO-SUCH-MUTANT"; continue; }
      line="$name"
      failed=""
      for _ in $(seq 1 "$PASSES"); do
        apply "$name"
        case $? in
          1) line="$line | SCRIPT-FAILED"; continue ;;
          2) line="$line | NOT-APPLIED"; continue ;;
        esac
        out=$(suite "$scoped"); rc=$?
        res=$(printf '%s\n' "$out" | head -1)
        failed="${failed}$(printf '%s\n' "$out" | tail -n +2)"$'\n'
        if [ -n "$scoped" ] && [ "$rc" -eq 0 ]; then
          # Survived the scope: the whole suite decides, so a test outside the scope that would
          # have killed it is not lost to the speed-up.
          out=$(suite ""); rc=$?
          res="SURVIVED-IN-SCOPE -> all: $([ "$rc" -eq 0 ] && echo SURVIVED || echo KILLED) ($(printf '%s\n' "$out" | head -1))"
          failed="${failed}$(printf '%s\n' "$out" | tail -n +2)"$'\n'
        fi
        line="$line | $res TEST_EXIT=$rc"
      done
      echo "$line"
      printf '%s' "$failed" | sort -u | grep -v '^$'
    done
    cp "$pristine" "$TARGET"
    ;;

  *)
    sed -n '5,20p' "$0"
    exit 1
    ;;
esac
