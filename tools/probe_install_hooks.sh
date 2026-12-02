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

HERE="$(cd "$(dirname "$0")" && pwd)"
INSTALL="$HERE/install-hooks.sh"
[ -x "$INSTALL" ] || { echo "no executable $INSTALL"; exit 2; }
PASSES=0; FAILS=0
ok()   { PASSES=$((PASSES + 1)); echo "  pass  $1"; }
bad()  { FAILS=$((FAILS + 1));   echo "  FAIL  $1"; }
check() { # check <description> <expected-exit> <actual-exit>
  if [ "$2" = "$3" ]; then ok "$1 (exit $3)"; else bad "$1 (expected exit $2, got $3)"; fi
}

D=$(mktemp -d "${TMPDIR:-/tmp}/beam_mcp-probe-hooks.XXXXXXXX")
trap 'rm -rf "$D"' EXIT
cd "$D" || exit 1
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

echo "== probe_install_hooks: $PASSES pass, $FAILS fail"
[ "$FAILS" -eq 0 ]
