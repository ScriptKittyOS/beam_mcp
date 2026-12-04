#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The release tarball, built the one way that gives the same bytes on every machine.
#
#     tools/release_tarball.sh <ref> <out.tar>             build; print the checksum
#     tools/release_tarball.sh <ref> <out.tar> --publish   the same, then `mix hex.publish` FROM
#                                                          THAT TREE, so what is published is
#                                                          what was built and attested
#
# WHY A SCRIPT. `mix hex.build` packages the working tree as it lies: each entry carries the
# file's ON-DISK MODE (umask 002 gives 664, umask 022 gives 644 -- two checksums for one commit),
# and a directory named in `files:` is walked in readdir order (fixed by globs in mix.exs, not
# here). A review lane measured both on 2026-09-17: the same commit gave 5880f777... from a
# umask-022 checkout and c23ad0c7... from this machine's. So the bytes are made canonical BY
# CONSTRUCTION: the tree is `git archive`'d at the ref with `tar.umask=022` (every regular file
# 644 whatever the machine's umask, and only TRACKED files -- a draft under docs/ cannot ship),
# extracted with permissions preserved, the lock's dependencies resolved, and built there. CI
# runs this on the release tag and attests the result; the publisher runs it with --publish;
# a stranger runs it to reproduce the checksum hex.pm shows. One instrument, three seats.
#
# ONE HEX FOR EVERY SEAT, READ FROM tools/hex-version. This script once did not pin Hex, on
# the measurement that Hex 2.4.0 and 2.5.1 packaged byte-identical tarballs of one commit, and
# said a packaging change would be caught rather than hidden. One was (2026-10-19): Hex 2.5.2
# vendors hex_core 0.20, which sorts the tarball's entries and its metadata `files` list, so
# the same commit gives a different checksum under 2.5.1 and under 2.5.2 or later. The
# publisher and CI must therefore build with the same Hex, and the script refuses any other
# with the command that installs the pinned one. RELEASE_HEX=<version> overrides the pin to
# reproduce a release built before it: 0.10.1 and earlier were built with Hex 2.5.1, 0.11.0 to
# 0.13.0 with Hex 2.5.3. From Hex 2.6.0 the metadata records the Hex that built the package
# (`build_env`), so every Hex version gives its own checksum (docs/provenance.md has the table).
# Needs bash, git, and sha256sum or shasum.
set -euo pipefail
ref=${1:?ref (a tag or commit)}; out=${2:?output tarball path}; publish=${3:-}
[ -z "$publish" ] || [ "$publish" = "--publish" ] || { echo "third argument is --publish or nothing" >&2; exit 2; }
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
root=$(git rev-parse --show-toplevel)
want_hex=${RELEASE_HEX:-$(tr -d '[:space:]' < "$root/tools/hex-version")}
work=$(mktemp -d "${TMPDIR:-/tmp}/beam_mcp-release.XXXXXX"); trap 'rm -rf "$work"' EXIT
git -C "$root" -c tar.umask=022 archive --format=tar "$ref" | tar -xp -C "$work"
# The ref's .tool-versions decides the Elixir that builds. A ref without one gets this tree's:
# with none, a version manager reads the nearest .tool-versions above the scratch directory,
# which is in the shared temporary directory, where another account can put one (G-210).
[ -f "$work/.tool-versions" ] || cp "$root/.tool-versions" "$work/.tool-versions"
cd "$work"
# Checked HERE, in the tree that builds: a version manager (asdf, mise) keeps one Hex per Elixir
# install and picks the Elixir from this tree's .tool-versions: the ref's own,
# where the ref has one (every tag from v0.4.0 on; v0.1.0 to v0.3.1 have none, and for those
# it is the checkout's, copied in above), unless the caller exported a version for it
# (ASDF_ELIXIR_VERSION, MISE_ELIXIR_VERSION), which wins over any file. Either way the Hex
# checked here is the one in the Elixir that builds, so the check holds: it is this
# directory's, not the caller's. `|| true`: with no Hex at all, hex.info fails, and the refusal
# below must still print.
have_hex=$(mix hex.info 2>/dev/null | sed -nE 's/^Hex: +([0-9][0-9.]*).*/\1/p' || true)
[ "$have_hex" = "$want_hex" ] || {
  echo "this build needs Hex ${want_hex}; the Hex in the tree's Elixir is ${have_hex:-none}." >&2
  echo "  mix local.hex ${want_hex} --force    # run it from inside the clone" >&2
  exit 3
}
mix deps.get >/dev/null
mix hex.build -o "$out" | tee "$work/build.out"
sha=$(sha256 "$out")
grep -q "Package checksum: ${sha}" "$work/build.out" \
  || { echo "the tarball's sha256 ${sha} is not the checksum hex printed" >&2; exit 1; }
echo "release tarball ${out}: sha256 ${sha} (= hex's package checksum) from ${ref} = $(git -C "$root" rev-parse "${ref}^{commit}"), built with Hex ${have_hex}"
if [ "$publish" = "--publish" ]; then
  mix hex.publish
fi
