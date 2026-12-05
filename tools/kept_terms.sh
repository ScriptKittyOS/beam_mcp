#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# Terms the maintainers keep outside the tree, held against every tracked file. They come from
# the PUBLICATION_TERMS environment variable or, where that is empty, from the file that
# `git config publication.termsFile` names: extended regular expressions, one per line, blank
# lines ignored, matched regardless of case. Prints each tracked line that carries one, as
# path:line:text; the terms themselves are never printed.
#
#     tools/kept_terms.sh
#
# Exit 0: no tracked line carries one. 1: a line does. 3: no terms were supplied (a fork, or a
# clone without the setting), so nothing was checked. 2: no terms were supplied and
# PUBLICATION_TERMS_REQUIRED=1 (CI, where they must be), or git could not search.
set -uo pipefail
terms=${PUBLICATION_TERMS:-}
if [ -z "$terms" ] && f=$(git config --get publication.termsFile 2>/dev/null) && [ -r "$f" ]; then
  terms=$(cat -- "$f")
fi
terms=$(printf '%s\n' "$terms" | grep -v '^[[:space:]]*$')
if [ -z "$terms" ]; then
  [ "${PUBLICATION_TERMS_REQUIRED:-}" = 1 ] \
    && { echo "kept_terms: no terms supplied, and PUBLICATION_TERMS_REQUIRED=1" >&2; exit 2; }
  exit 3
fi
git grep -I -n -i -E -f <(printf '%s\n' "$terms") -- .
case $? in 0) exit 1 ;; 1) exit 0 ;; *) exit 2 ;; esac
