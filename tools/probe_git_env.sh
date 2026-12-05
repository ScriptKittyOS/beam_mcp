#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The suite under a git hook's environment. A pre-commit hook in a worktree is handed GIT_DIR (the
# worktree's git directory) and an absolute GIT_INDEX_FILE, with GIT_PREFIX and GIT_AUTHOR_*
# (measured, git 2.43.0); the installed pre-commit runs the gate, so the suite inherits them.
# Every test that builds a throwaway repository with git would then commit, tag and write config
# in the repository GIT_DIR names (measured: a commit made this way pushed a fixture's commits and
# rewrote the clone's config). This plants that environment, pointing at a sentinel repository,
# runs every test file that calls git, and fails unless the run passes and no file of the
# sentinel's git directory changed.
#
#     ./tools/probe_git_env.sh
set -uo pipefail
_top=$(git rev-parse --show-toplevel) && [ -n "$_top" ] && cd "$_top" || { echo "$0: not inside a git checkout" >&2; exit 2; }
# This script's own git commands must reach only what they name.
unset $(git rev-parse --local-env-vars)

files=$(git grep -l -F '"git"' -- 'test/*_test.exs')
[ -n "$files" ] || { echo "PROBE NOT MEASURED: no test file calls git"; exit 2; }

D=$(mktemp -d "${TMPDIR:-/tmp}/beam_mcp-probe-git-env.XXXXXXXX") || { echo "PROBE NOT MEASURED: no scratch directory" >&2; exit 2; }
trap 'rm -rf "$D"' EXIT
S="${D:?}/sentinel"
git init -q -b main "$S" \
  && git -C "$S" -c user.name=sentinel -c user.email=sentinel@example.invalid -c commit.gpgsign=false \
       commit -q --allow-empty -m sentinel \
  || { echo "PROBE NOT MEASURED: no sentinel repository"; exit 2; }
snapshot() { (cd "$S/.git" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }
before=$(snapshot)

# shellcheck disable=SC2086 # one word per file name; git ls-files names carry no spaces here
out=$(GIT_DIR="$S/.git" GIT_INDEX_FILE="$S/.git/index" GIT_PREFIX="" \
  GIT_AUTHOR_NAME=hook GIT_AUTHOR_EMAIL=hook@example.invalid GIT_AUTHOR_DATE="@0 +0000" \
  mix test $files 2>&1)
rc=$?
after=$(snapshot)

n=$(printf '%s\n' $files | grep -c .)
status=0
if [ "$rc" -ne 0 ]; then
  echo "FAIL: the $n test files that call git, under a planted hook environment: mix test exit $rc"
  printf '%s\n' "$out" | grep -E '^\s+[0-9]+\) |tests?, [0-9]+ failures?' | head -20
  status=1
fi
if [ "$before" != "$after" ]; then
  echo "FAIL: the sentinel repository GIT_DIR named was written:"
  diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | sed -n 's/^[<>] [0-9a-f]*  /  /p' | sort -u | head -20
  echo "  its refs now: $(git -C "$S" for-each-ref --format='%(refname)' | tr '\n' ' ')"
  status=1
fi
[ "$status" -eq 0 ] && echo "pass: $n test files that call git ran under a planted hook environment; the sentinel is unchanged"
exit "$status"
