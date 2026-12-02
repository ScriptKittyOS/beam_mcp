#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# Opt in to the two git hooks: COPIES tools/hooks/pre-commit and tools/hooks/commit-msg into
# this clone's own hooks directory (.git/hooks), so `git commit` runs the gate (pre-commit) and
# reads the message through the publication terms (commit-msg).
#
# WHY A COPY. Until 1.0.2 this script pointed core.hooksPath at the tracked tools/hooks, and
# git runs every hook it finds in that directory: a branch that added tools/hooks/post-checkout
# had its script run on `git checkout` of that branch, before anyone had read it, in any clone
# that had opted in (a review measured it). A copy in .git/hooks is not part of any tree: no
# checkout, merge or rebase changes it or adds a hook beside it. The cost is that the copy does
# not follow the tree, so each hook says so on standard error when the tracked file has come to
# differ from it, and `--status` reports the same; re-running this script, after reading the
# difference, is how a maintainer takes the new one on purpose.
#
# What a copy does not change: the hooks run ./tools/gate.sh and ./tools/text_terms.sh from the
# working tree, at commit time. Committing on a branch runs that branch's gate, as running the
# gate by hand does. Read a pull request before running anything from it, and check one out
# with `git -c core.hooksPath=/dev/null checkout`.
#
# WHY OPT-IN. A gate that only CI runs is a gate a hand forgets (G-014: every "landed" that
# was not); a hook nobody asked for is one they delete. So the installer is a choice, made
# once per clone, and said in CONTRIBUTING.md. The bypass is git's own: `--no-verify`.
#
#     ./tools/install-hooks.sh              # install, or take the tracked hooks again
#     ./tools/install-hooks.sh --status     # installed? the same as the tracked ones?
#     ./tools/install-hooks.sh --uninstall  # remove
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 1

HOOKS="pre-commit commit-msg"
MARK="Installed by tools/install-hooks.sh"
# The clone's own hooks directory, whatever core.hooksPath says: hooks live in the common
# directory, shared by every worktree of the clone.
DIR="$(git rev-parse --git-common-dir)/hooks"
path="$(git config core.hooksPath || true)"

ours() { [ -f "$1" ] && grep -q "$MARK" "$1"; }

case "${1:-}" in
  "")
    for h in $HOOKS; do
      [ -x "tools/hooks/$h" ] \
        || { echo "install-hooks: tools/hooks/pre-commit and commit-msg must exist and be executable"; exit 1; }
      ours "tools/hooks/$h" \
        || { echo "install-hooks: tools/hooks/$h does not carry the line '$MARK'; nothing installed"; exit 1; }
    done
    # An install made before 1.0.2 pointed core.hooksPath at the tracked directory: undone here.
    # Any other value is somebody's own choice, and git would not look in .git/hooks under it.
    if [ "$path" = "tools/hooks" ]; then
      git config --unset core.hooksPath || exit 1
      echo "install-hooks: core.hooksPath was tools/hooks (an install from before 1.0.2); unset"
    elif [ -n "$path" ]; then
      echo "install-hooks: core.hooksPath is '$path' here, so git does not read $DIR; nothing installed"
      exit 1
    fi
    for h in $HOOKS; do
      if [ -e "$DIR/$h" ] && ! ours "$DIR/$h"; then
        echo "install-hooks: $DIR/$h exists and is not one of ours; nothing installed (move it away first)"
        exit 1
      fi
    done
    mkdir -p "$DIR" || exit 1
    for h in $HOOKS; do
      cp "tools/hooks/$h" "$DIR/$h" && chmod 755 "$DIR/$h" || exit 1
    done
    echo "hooks installed: copies of tools/hooks/pre-commit and commit-msg in $DIR (pre-commit runs tools/gate.sh; commit-msg runs tools/text_terms.sh; git commit --no-verify skips both)"
    ;;
  --status)
    rc=0
    [ -z "$path" ] || { echo "core.hooksPath is '$path': git does not read $DIR"; rc=1; }
    for h in $HOOKS; do
      if ! ours "$DIR/$h"; then
        echo "$h: not installed"; rc=1
      elif cmp -s "$DIR/$h" "tools/hooks/$h"; then
        echo "$h: installed, the same as tools/hooks/$h"
      else
        echo "$h: installed, and tools/hooks/$h differs from it (git diff --no-index $DIR/$h tools/hooks/$h)"; rc=1
      fi
    done
    exit "$rc"
    ;;
  --uninstall)
    removed=0
    for h in $HOOKS; do
      if ours "$DIR/$h"; then rm -f "$DIR/$h" || exit 1; removed=$((removed + 1)); fi
    done
    if [ "$path" = "tools/hooks" ]; then
      git config --unset core.hooksPath || exit 1
      echo "hooks uninstalled: core.hooksPath unset (an install from before 1.0.2)"
    elif [ "$removed" -gt 0 ]; then
      echo "hooks uninstalled: $removed removed from $DIR"
    else
      echo "hooks not installed here (nothing of ours in $DIR; core.hooksPath is '$path'); nothing changed"
    fi
    ;;
  *)
    echo "usage: tools/install-hooks.sh [--status|--uninstall]"; exit 2 ;;
esac
