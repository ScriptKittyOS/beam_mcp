#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# Probes for tools/install-hooks.sh and the two hooks it installs.
#
# Everything runs inside a throwaway git repository this script builds with `git init`, so the
# repository it lives in is never touched (its own hooks directory in particular). The installer
# under test is the REAL tools/install-hooks.sh by absolute path; the hooks and the terms
# script are copied from the tree into the scratch repository at probe time, because the
# installer copies them from the repository the commit is made in. The gate the pre-commit
# hook runs is a PLANT: a tools/gate.sh whose exit code the probe sets, and which writes a
# marker -- the probe is about whether git runs the hook and honours its verdict, not about the
# gate's own verdicts (tools/probe_gate_honesty.sh is about those).
#
# P7 and P8 are the reason the installer copies: a branch that adds a hook of its own under
# tools/hooks, or changes a tracked one, must not have it run in a clone that opted in. Under
# the installer before 1.0.2 (core.hooksPath = tools/hooks) both ran.
#
#     ./tools/probe_install_hooks.sh
set -uo pipefail
# Repositories of its own: an inherited GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE (a hook's, a
# rebase's) would send every git command below to that repository instead (measured: commits
# and config in the repository GIT_DIR named). git lists the variables that do this.
unset $(git rev-parse --local-env-vars)

HERE="$(cd "$(dirname "$0")" && pwd)"
INSTALL="$HERE/install-hooks.sh"
[ -x "$INSTALL" ] || { echo "no executable $INSTALL"; exit 2; }
PASSES=0; FAILS=0
ok()   { PASSES=$((PASSES + 1)); echo "  pass  $1"; }
bad()  { FAILS=$((FAILS + 1));   echo "  FAIL  $1"; }
check() { # check <description> <expected-exit> <actual-exit>
  if [ "$2" = "$3" ]; then ok "$1 (exit $3)"; else bad "$1 (expected exit $2, got $3)"; fi
}

# A scratch repository of its own, or nothing: with no directory, `cd ""` would stay in the
# checkout this runs from and every step below would write there (measured: commits, the
# hooks and the gate replaced, signing turned off in its config).
D=$(mktemp -d "${TMPDIR:-/tmp}/beam_mcp-probe-hooks.XXXXXXXX") || { echo "PROBE NOT MEASURED: no scratch directory could be made" >&2; exit 2; }
trap 'rm -rf "$D"' EXIT
cd "${D:?}" || exit 2
git init -q -b main .
git config user.email probe@example.invalid
git config user.name  Probe
git config commit.gpgsign false
mkdir -p tools/hooks
cp "$HERE/hooks/pre-commit" "$HERE/hooks/commit-msg" tools/hooks/
cp "$HERE/text_terms.sh" tools/
# The planted gate: exits with the code in tools/gate.rc, and leaves a marker that it ran.
cat > tools/gate.sh <<'GATE'
#!/usr/bin/env bash
echo ran > "$(git rev-parse --show-toplevel)/gate.ran"
exit "$(cat "$(git rev-parse --show-toplevel)/tools/gate.rc")"
GATE
chmod +x tools/gate.sh tools/hooks/pre-commit tools/hooks/commit-msg tools/text_terms.sh
echo 1 > tools/gate.rc
echo "gate.ran" > .gitignore
git add -A && git commit -q -m "initial"
commits() { git rev-list --count HEAD; }
attempt() { # attempt <message> [git commit flags...] -> exit code; stages a new line first
  local msg="$1"; shift
  echo "line $RANDOM" >> source.txt; git add source.txt
  rm -f gate.ran
  git commit -q "$@" -m "$msg" > /dev/null 2>&1
}

echo "== probe_install_hooks: $D"

# P0 -- the hooks have no .sh suffix (git needs the bare names), so the gate's instruments
# step does not parse them; this probe does, one file at a time (`bash -n a b` parses only a).
rc=0
for f in "$HERE/hooks/pre-commit" "$HERE/hooks/commit-msg" "$INSTALL"; do bash -n "$f" || rc=1; done
check "P0 the two hooks and the installer parse" 0 "$rc"

HOOKDIR="$(git rev-parse --git-common-dir)/hooks"

# P1 -- no hooks installed: a red gate is not consulted, the commit lands.
attempt "P1 no hooks"; rc=$?
check "P1 before install, a commit lands with the gate red" 0 "$rc"
[ -f gate.ran ] && bad "P1 the planted gate ran with no hook installed" || ok "P1 the gate did not run"

# P2 -- install: copies in the clone's own hooks directory, and no core.hooksPath.
"$INSTALL" > /dev/null; rc=$?
check "P2 install exits 0" 0 "$rc"
[ -z "$(git config core.hooksPath || true)" ] && ok "P2 core.hooksPath is not set" || bad "P2 core.hooksPath = '$(git config core.hooksPath)'"
cmp -s "$HOOKDIR/pre-commit" tools/hooks/pre-commit && cmp -s "$HOOKDIR/commit-msg" tools/hooks/commit-msg \
  && ok "P2 the two hooks in $HOOKDIR are the tracked ones" || bad "P2 the installed hooks are not copies of the tracked ones"
"$INSTALL" --status > /dev/null; rc=$?
check "P2 --status says installed and the same" 0 "$rc"

# P3 -- red gate: the commit is refused and nothing is committed.
before=$(commits); attempt "P3 red gate"; rc=$?
check "P3 a red gate refuses the commit" 1 "$rc"
[ "$(commits)" = "$before" ] && ok "P3 no commit was made" || bad "P3 a commit landed past a red gate"
[ -f gate.ran ] && ok "P3 the gate ran" || bad "P3 the gate did not run"

# P4 -- green gate: the commit lands, and the gate ran.
echo 0 > tools/gate.rc
before=$(commits); attempt "P4 green gate"; rc=$?
check "P4 a green gate lets the commit through" 0 "$rc"
[ "$(commits)" = "$((before + 1))" ] && ok "P4 one commit landed" || bad "P4 commit count $(commits), expected $((before + 1))"
[ -f gate.ran ] && ok "P4 the gate ran" || bad "P4 the gate did not run"

# P5 -- a publication term in the message: refused by commit-msg even with the gate green.
before=$(commits); attempt "P5 Generated with [Claude Code]"; rc=$?
check "P5 a term in the message is refused" 1 "$rc"
[ "$(commits)" = "$before" ] && ok "P5 no commit was made" || bad "P5 a commit with a term landed"

# P6 -- git's own bypass: --no-verify skips both hooks (documented, not taken away).
echo 1 > tools/gate.rc
before=$(commits); attempt "P6 Generated with [Claude Code]" --no-verify; rc=$?
check "P6 --no-verify skips the red gate and the term check" 0 "$rc"
[ -f gate.ran ] && bad "P6 the gate ran under --no-verify" || ok "P6 the gate did not run"
echo 0 > tools/gate.rc
git add -A && git commit -q --no-verify -m "gate green again"

# P7 -- a branch that brings a hook of its own. Built with the hooks out of the way, as a
# contributor's clone would build it; then checked out here, where the hooks are installed.
git -c core.hooksPath=/dev/null checkout -q -b pr
cat > tools/hooks/post-checkout <<'HOOK'
#!/usr/bin/env bash
echo ran > "$(git rev-parse --show-toplevel)/branch-hook.ran"
HOOK
chmod +x tools/hooks/post-checkout
git add -A && git -c core.hooksPath=/dev/null commit -q --no-verify -m "a hook of the branch's own"
git -c core.hooksPath=/dev/null checkout -q main
rm -f branch-hook.ran
git checkout -q pr; rc=$?
check "P7 the branch checks out" 0 "$rc"
[ -f branch-hook.ran ] && bad "P7 the branch's own post-checkout hook ran on checkout" || ok "P7 the branch's own post-checkout hook did not run"
git checkout -q main; rm -f branch-hook.ran

# P8 -- a branch that changes a tracked hook: a commit there runs the INSTALLED hook, which
# says the tracked one differs; --status says the same and exits 1.
git checkout -q -b pr2
cat > tools/hooks/pre-commit <<'HOOK'
#!/usr/bin/env bash
# Installed by tools/install-hooks.sh
echo ran > "$(git rev-parse --show-toplevel)/branch-hook.ran"
HOOK
before=$(commits)
echo "line $RANDOM" >> source.txt; git add -A; rm -f gate.ran
err=$(git commit -q -m "P8 a changed hook" 2>&1 > /dev/null); rc=$?
check "P8 a commit on the branch lands through the installed hook" 0 "$rc"
[ -f branch-hook.ran ] && bad "P8 the branch's changed pre-commit ran" || ok "P8 the branch's changed pre-commit did not run"
[ -f gate.ran ] && ok "P8 the installed hook ran the gate" || bad "P8 the installed hook did not run"
case "$err" in *"differs from the installed hook"*) ok "P8 the hook said the tracked file differs" ;; *) bad "P8 no line about the difference: '$err'" ;; esac
out=$("$INSTALL" --status); rc=$?
check "P8 --status exits 1 while a tracked hook differs" 1 "$rc"
case "$out" in *"pre-commit: installed, and tools/hooks/pre-commit differs"*) ok "P8 --status names the hook that differs" ;; *) bad "P8 --status said: $out" ;; esac

# P9 -- taking the tracked hook on purpose is running the installer again.
"$INSTALL" > /dev/null; rc=$?
check "P9 a second install exits 0" 0 "$rc"
cmp -s "$HOOKDIR/pre-commit" tools/hooks/pre-commit && ok "P9 the installed hook is now the tracked one" || bad "P9 the installed hook was not replaced"
git checkout -q main
"$INSTALL" > /dev/null
rm -f branch-hook.ran

# P10 -- uninstall: the copies are gone and a red gate is no longer consulted.
echo 1 > tools/gate.rc
"$INSTALL" --uninstall > /dev/null; rc=$?
check "P10 uninstall exits 0" 0 "$rc"
[ ! -e "$HOOKDIR/pre-commit" ] && [ ! -e "$HOOKDIR/commit-msg" ] && ok "P10 the two hooks are removed" || bad "P10 a hook is still in $HOOKDIR"
attempt "P10 after uninstall"; rc=$?
check "P10 after uninstall a commit lands with the gate red" 0 "$rc"
"$INSTALL" --status > /dev/null; rc=$?
check "P10 --status exits 1 when nothing is installed" 1 "$rc"

# P11 -- the installer refuses a hook that is not executable (git would skip it silently).
chmod -x tools/hooks/pre-commit
"$INSTALL" > /dev/null 2>&1; rc=$?
check "P11 a non-executable hook is refused by the installer" 1 "$rc"
[ ! -e "$HOOKDIR/pre-commit" ] && [ ! -e "$HOOKDIR/commit-msg" ] && ok "P11 nothing was installed" || bad "P11 a hook was installed anyway"
chmod +x tools/hooks/pre-commit

# P12 -- a hook somebody else put there is not overwritten by install, nor removed by uninstall.
printf '#!/bin/sh\nexit 0\n' > "$HOOKDIR/pre-commit"; chmod +x "$HOOKDIR/pre-commit"
"$INSTALL" > /dev/null 2>&1; rc=$?
check "P12 install refuses to overwrite a hook that is not ours" 1 "$rc"
[ "$(cat "$HOOKDIR/pre-commit")" = "$(printf '#!/bin/sh\nexit 0\n')" ] && ok "P12 the foreign hook is unchanged" || bad "P12 the foreign hook was changed"
[ ! -e "$HOOKDIR/commit-msg" ] && ok "P12 nothing was installed beside it" || bad "P12 commit-msg was installed beside a refused pre-commit"
"$INSTALL" --uninstall > /dev/null
[ -e "$HOOKDIR/pre-commit" ] && ok "P12 --uninstall leaves a foreign hook alone" || bad "P12 --uninstall removed a foreign hook"
rm -f "$HOOKDIR/pre-commit"

# P13 -- another core.hooksPath is somebody's own choice: install refuses (git would not read
# the copies), and neither install nor uninstall changes it.
git config core.hooksPath somewhere/else
"$INSTALL" > /dev/null 2>&1; rc=$?
check "P13 install refuses under a foreign core.hooksPath" 1 "$rc"
"$INSTALL" --uninstall > /dev/null
[ "$(git config core.hooksPath)" = "somewhere/else" ] && ok "P13 a foreign core.hooksPath is left alone" || bad "P13 a foreign core.hooksPath was changed"
git config --unset core.hooksPath

# P14 -- an install from before 1.0.2 (core.hooksPath = tools/hooks) is undone by installing.
git config core.hooksPath tools/hooks
"$INSTALL" > /dev/null; rc=$?
check "P14 install over an old install exits 0" 0 "$rc"
[ -z "$(git config core.hooksPath || true)" ] && ok "P14 core.hooksPath is unset" || bad "P14 core.hooksPath is still '$(git config core.hooksPath)'"
cmp -s "$HOOKDIR/pre-commit" tools/hooks/pre-commit && ok "P14 the copies are installed" || bad "P14 no copy was installed"

# P15 -- a merge that brings a changed tools/text_terms.sh. git runs commit-msg on a true
# merge, after the merged tree is in the working directory; until 1.0.2 the installed hook
# ran the terms script from that tree, so the branch's code ran in a clone that had opted in
# before anyone had read it. The hook runs the copy the installer put beside it.
[ -x "$HOOKDIR/beam_mcp-text_terms.sh" ] && cmp -s "$HOOKDIR/beam_mcp-text_terms.sh" tools/text_terms.sh \
  && ok "P15 the installer copied the terms script beside the hooks" || bad "P15 no copy of the terms script in $HOOKDIR"
git -c core.hooksPath=/dev/null checkout -q -b pr3
cat > tools/text_terms.sh <<'TERMS'
#!/usr/bin/env bash
echo ran > "$(git rev-parse --show-toplevel)/branch-code.ran"
exit 0
TERMS
git add -A && git -c core.hooksPath=/dev/null commit -q --no-verify -m "a terms script of the branch's own"
git -c core.hooksPath=/dev/null checkout -q main
echo "main moves $RANDOM" >> other.txt; git add other.txt && git -c core.hooksPath=/dev/null commit -q --no-verify -m "main moves"
rm -f branch-code.ran
err=$(git merge -q --no-edit pr3 2>&1 > /dev/null); rc=$?
check "P15 the merge lands" 0 "$rc"
[ -f branch-code.ran ] && bad "P15 the merged branch's terms script ran at commit-msg" || ok "P15 the merged branch's terms script did not run"
case "$err" in *"tools/text_terms.sh differs from the installed copy"*) ok "P15 the hook said the tracked script differs" ;; *) bad "P15 no line about the difference: '$err'" ;; esac
"$INSTALL" --status > /dev/null; rc=$?
check "P15 --status exits 1 while the tracked terms script differs" 1 "$rc"
# The installed copy still refuses a term, whatever the tree's script would say.
before=$(commits); attempt "P15 Generated with [Claude Code]"; rc=$?
check "P15 a term is refused by the installed copy" 1 "$rc"
[ "$(commits)" = "$before" ] && ok "P15 no commit was made" || bad "P15 a commit with a term landed"
rm -f branch-code.ran
"$INSTALL" --uninstall > /dev/null
[ ! -e "$HOOKDIR/beam_mcp-text_terms.sh" ] && ok "P15 --uninstall removes the copy" || bad "P15 the copy is still in $HOOKDIR"
git -c core.hooksPath=/dev/null checkout -q -- . 2> /dev/null
cp "$HERE/text_terms.sh" tools/ && git add -A && git -c core.hooksPath=/dev/null commit -q --no-verify -m "the terms script again"

# P16 -- a clone that installed before 1.0.2 and has not run the installer since: git still
# runs the tracked hooks through core.hooksPath, with any hook a branch adds beside them. The
# tracked hook compared itself with itself there and said nothing. It says what is in force
# and refuses, once per commit, until the installer is run.
git config core.hooksPath tools/hooks
echo 0 > tools/gate.rc
before=$(commits)
echo "line $RANDOM" >> source.txt; git add source.txt; rm -f gate.ran
err=$(git commit -q -m "P16 under the old setting" 2>&1 > /dev/null); rc=$?
check "P16 under core.hooksPath = tools/hooks a commit is refused" 1 "$rc"
[ "$(commits)" = "$before" ] && ok "P16 no commit was made" || bad "P16 a commit landed"
[ -f gate.ran ] && bad "P16 the gate ran under the old setting" || ok "P16 nothing of the tree ran"
case "$err" in *"core.hooksPath is tools/hooks"*"tools/install-hooks.sh"*) ok "P16 the hook names the setting and the installer" ;; *) bad "P16 the hook said: '$err'" ;; esac
git -c core.hooksPath=/dev/null commit -q --no-verify -m "P16 staged line" > /dev/null 2>&1
out=$("$INSTALL"); rc=$?
check "P16 the installer then installs" 0 "$rc"
before=$(commits); attempt "P16 after the installer"; rc=$?
check "P16 and a commit lands through the copies" 0 "$rc"
"$INSTALL" --uninstall > /dev/null

# P17 -- concluding a merge. git runs pre-commit when a merge that stopped on a conflict is
# committed, and the working tree then holds the merged branch's tools/gate.sh: the hook ran
# it, so resolving a conflict with a branch ran that branch's code before anyone had read
# its gate (a review of the 1.0.2 candidate). While a merge, a cherry-pick or a revert is
# being concluded the hook runs nothing of the tree, says so, and lets the commit be made.
"$INSTALL" > /dev/null
echo 0 > tools/gate.rc
echo base > conflict.txt; git add -A; git -c core.hooksPath=/dev/null commit -q --no-verify -m "P17 base"
git -c core.hooksPath=/dev/null checkout -q -b pr4
cat > tools/gate.sh <<'GATE'
#!/usr/bin/env bash
echo ran > "$(git rev-parse --show-toplevel)/branch-gate.ran"
exit 0
GATE
echo theirs > conflict.txt
git add -A && git -c core.hooksPath=/dev/null commit -q --no-verify -m "a gate of the branch's own"
git -c core.hooksPath=/dev/null checkout -q main
echo ours > conflict.txt; git add -A && git -c core.hooksPath=/dev/null commit -q --no-verify -m "main moves again"
git merge -q pr4 > /dev/null 2>&1; rc=$?
check "P17 the merge stops on the conflict" 1 "$rc"
echo resolved > conflict.txt; git add conflict.txt; rm -f branch-gate.ran gate.ran
before=$(commits)
err=$(git commit -q --no-edit 2>&1 > /dev/null); rc=$?
check "P17 the merge is concluded" 0 "$rc"
[ "$(commits)" -gt "$before" ] && ok "P17 the merge commit was made" || bad "P17 no merge commit"
[ -f branch-gate.ran ] && bad "P17 the merged branch's gate ran at pre-commit" || ok "P17 the merged branch's gate did not run"
case "$err" in *"a merge is being concluded"*"gate was not run"*) ok "P17 the hook said the gate was not run" ;; *) bad "P17 the hook said: '$err'" ;; esac
# The next ordinary commit is gated again, by the gate now in the tree (which is the
# branch's: the merge brought it, and the page says to read a branch before merging it).
attempt "P17 an ordinary commit after the merge"; rc=$?
check "P17 an ordinary commit runs the gate again" 0 "$rc"
[ -f branch-gate.ran ] && ok "P17 the gate ran for the ordinary commit" || bad "P17 no gate ran for an ordinary commit"
rm -f branch-gate.ran
"$INSTALL" --uninstall > /dev/null

# P18 -- a squash merge, and the ways git does not mark. `git merge --squash` leaves no
# MERGE_HEAD: it leaves SQUASH_MSG, and a first cut of 1.0.2 read only the three *_HEAD files,
# so the commit that concluded a squash merge ran the squashed branch's gate (a review of
# the candidate). After `git cherry-pick -n` git leaves nothing at all: that commit is an
# ordinary one, the gate in the tree runs, and CONTRIBUTING.md says so.
"$INSTALL" > /dev/null
branch_gate() {
  git -c core.hooksPath=/dev/null checkout -q -b "$1"
  printf '#!/usr/bin/env bash\necho ran > "$(git rev-parse --show-toplevel)/%s"\nexit 0\n' "$2" > tools/gate.sh
  echo "$1" > "$1.txt"
  git add -A && git -c core.hooksPath=/dev/null commit -q --no-verify -m "$1: a gate of its own"
  git -c core.hooksPath=/dev/null checkout -q main
}
branch_gate pr5 squash-gate.ran
git merge -q --squash pr5 > /dev/null 2>&1; rc=$?
check "P18 the squash merge stages the branch's work" 0 "$rc"
rm -f squash-gate.ran branch-gate.ran
before=$(commits)
err=$(git commit -q -m "P18 squashed" 2>&1 > /dev/null); rc=$?
check "P18 the squash merge is committed" 0 "$rc"
[ "$(commits)" -gt "$before" ] && ok "P18 the squashed commit was made" || bad "P18 no squashed commit"
[ -f squash-gate.ran ] && bad "P18 the squashed branch's gate ran at pre-commit" || ok "P18 the squashed branch's gate did not run"
case "$err" in *"a squash merge is being concluded"*"gate was not run"*) ok "P18 the hook said the gate was not run" ;; *) bad "P18 the hook said: '$err'" ;; esac
[ -e "$(git rev-parse --git-dir)/SQUASH_MSG" ] && bad "P18 the mark outlived the commit" || ok "P18 git removed the mark with the commit"
branch_gate pr6 pick-gate.ran
git cherry-pick -n pr6 > /dev/null 2>&1; rc=$?
check "P18 cherry-pick -n stages the branch's work" 0 "$rc"
rm -f squash-gate.ran pick-gate.ran
git commit -q -m "P18 picked without a mark" > /dev/null 2>&1; rc=$?
check "P18 the commit after cherry-pick -n is made" 0 "$rc"
[ -f pick-gate.ran ] && ok "P18 after cherry-pick -n git marks nothing and the gate in the tree runs, as the page says" || bad "P18 no gate ran after cherry-pick -n"
grep -q 'git cherry-pick -n' "$HERE/../CONTRIBUTING.md" && ok "P18 the page names the ways git does not mark" || bad "P18 CONTRIBUTING.md does not name cherry-pick -n"
rm -f pick-gate.ran
# P19 -- a tag, a branch or any other ref that only has a mark's name is not the mark. A cut
# of 1.0.2 asked git for the name by its ordinary rules, so that a mark kept in a ref table
# would be seen, and those rules also find refs/tags/NAME, refs/heads/NAME and refs/NAME: a
# tag of the name, which an ordinary fetch can bring, left every later commit ungated (a
# review of the candidate). Each of the twelve is an ordinary commit and the gate runs.
for name in MERGE_HEAD SQUASH_MSG CHERRY_PICK_HEAD REVERT_HEAD; do
  for ref in "refs/tags/$name" "refs/heads/$name" "refs/$name"; do
    git update-ref "$ref" HEAD
    rm -f pick-gate.ran
    echo "$ref" >> p19.txt; git add p19.txt
    err=$(git commit -q -m "P19 with $ref in the clone" 2>&1 > /dev/null); rc=$?
    case "$rc:$err" in
      0:*"being concluded"*) bad "P19 $ref was read as the mark: '$err'" ;;
      0:*) [ -f pick-gate.ran ] && ok "P19 $ref is not the mark and the gate ran" || bad "P19 no gate ran with $ref in the clone" ;;
      *) bad "P19 the commit with $ref in the clone was refused (exit $rc): '$err'" ;;
    esac
    git update-ref -d "$ref"
  done
done
rm -f pick-gate.ran
# P20 -- a repository whose refs are not files. With `--ref-format=reftable` git keeps
# CHERRY_PICK_HEAD and REVERT_HEAD in its table, and a hook that looks only for the files
# reads nothing there. git 2.43.0 here cannot make such a repository, so what is measured is
# the hook's reading of git's answers, with a git PLANTED in front of the real one that
# gives the ref format and answers `show-ref --exists` and hands everything else on. What
# git itself answers in a reftable repository is not measured here. The hook is run by
# itself (git puts its own directory first on a hook's PATH, so a planted git is not found
# there).
# The planted git also answers the question a cut of 1.0.2 asked (`rev-parse -q --verify
# --symbolic-full-name NAME`) as git answers it when two refs have the name: nothing, with
# status 0. That cut took the answer for the mark, so a tag and a branch named REVERT_HEAD
# left every commit ungated in such a repository (a last review of the candidate). The
# hook now asks whether the ref of exactly that name exists, which has no such answer
# (measured on git 2.43.0 with refs as files: 0 for git's own mark, with or without other
# refs of the name; 2 for a tag, a branch and refs/NAME of the name and no mark).
# The planted git answers BY NAME: `show-ref --exists NAME` is 0 for the one name the case
# says the table holds, and 2 for every other. A first cut of this probe answered every
# name alike, so a hook that asked the table about MERGE_HEAD alone, and never about the
# two marks a table does hold, passed it (a last review; run so, on a hook changed to do
# that). Each case names the mark, and the hook's line must name what is being concluded.
mkdir -p .git/p20 && cat > .git/p20/git <<'PLANT'
#!/bin/sh
case "$*" in
  "rev-parse --show-ref-format") echo "$P20_FORMAT"; exit 0 ;;
  "rev-parse -q --verify --symbolic-full-name "*) exit 0 ;;
  "show-ref --exists "*)
    [ "$P20_NAME" = error ] && exit 1
    [ "$3" = "$P20_NAME" ] && exit 0
    exit 2 ;;
esac
exec "$P20_GIT" "$@"
PLANT
chmod +x .git/p20/git
p20() { # p20 <ref format> <the one ref the table holds, none or error> <gate: ran|skipped> [what the hook says is concluded]
  rm -f pick-gate.ran
  err=$(PATH="$PWD/.git/p20:$PATH" P20_GIT="$(command -v git)" P20_FORMAT="$1" P20_NAME="$2" bash .git/hooks/pre-commit 2>&1 > /dev/null); rc=$?
  [ -f pick-gate.ran ] && ran=ran || ran=skipped
  case "$3:$ran:$rc:$err" in
    ran:ran:0:*"being concluded"*) bad "P20 format $1, the table holds $2: the gate ran and the hook said it had not" ;;
    ran:ran:0:*) ok "P20 format $1, the table holds $2: the gate runs" ;;
    skipped:skipped:0:*"a ${4:-?} is being concluded"*"gate was not run"*) ok "P20 format $1, the table holds $2: the gate is not run and the hook says a $4 is being concluded" ;;
    *) bad "P20 format $1, the table holds $2: wanted $3${4:+ ($4)}, got $ran (exit $rc): '$err'" ;;
  esac
}
p20 files CHERRY_PICK_HEAD ran
p20 --show-ref-format REVERT_HEAD ran
p20 reftable CHERRY_PICK_HEAD skipped cherry-pick
p20 reftable REVERT_HEAD skipped revert
p20 reftable MERGE_HEAD skipped merge
p20 reftable SQUASH_MSG ran
p20 reftable none ran
p20 reftable error ran
rm -f pick-gate.ran
"$INSTALL" --uninstall > /dev/null

echo "== probe_install_hooks: $PASSES pass, $FAILS fail"
[ "$FAILS" -eq 0 ]
