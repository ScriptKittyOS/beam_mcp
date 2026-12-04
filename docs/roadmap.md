<!--
SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
SPDX-License-Identifier: Apache-2.0
-->

# Roadmap

What this project intends to do, and not do, over the next year (to September 2027). It
gathers what `UPGRADING.md`, the README and `docs/will-not-implement.md` already say into one
place. The order is firm; the dates are not promised. When this page and one of those
disagree, those are the record and this page is corrected.

## Next: `1.1.0`, the OTP 28 floor and a security minor

`1.1.0` raises the support floor to Erlang/OTP 28 and Elixir 1.18.4 (`UPGRADING.md`), and adds
the bounds that change what is refused, which a patch release could not ship: a connectome graph
kept between reads with one build at a time, a count on the values a request carries before it
is decoded, and the others its CHANGELOG lists. It adds a signed list of revoked release keys,
which `tools/release_signature.exs` checks, and signs tags from `v1.1.0` with an ECDSA P-384
key. No line of `docs/public-api.txt` changes. It is not the first of the additions below: those
start at `1.2.0`, in the order given, and `1.1.0` adds none of them.

## Now: `1.0.0`, the freeze

`1.0.0` followed `0.13.0`: the public API and the stated threat model had each survived a full
minor release unchanged (the README's condition), through `0.12.x` and again through `0.13.0`.
`docs/public-api.txt` is frozen as `docs/api-stability.md` describes: an incompatible change
ships only in a major version, after three minors of deprecation warnings. Each release's
tarball carries a release signature, ML-DSA-87 and ECDSA P-384 (`docs/provenance.md`).

## Before: `0.13.0`, before the freeze

Additions that leave the public API (`docs/public-api.txt`) and the stated threat model
unchanged, so `1.0.0` can follow it: a declared property named `__struct__` refused when the
catalog is validated; a TLS 1.3 handshake with an ML-DSA-87 certificate and ML-KEM-1024 key
exchange measured with this package's transport; a provisional cryptographic bill of materials
(`docs/cbom.cdx.json`); what each release-trust channel proves (`docs/provenance.md`); and
`docs/fips.md` stating which digest matches an ML-DSA-87 signature and which TLS key exchange the
CNSA 2.0 algorithm list names.

## Before: `0.12.0`, the quiet minor

`0.11.0` changed the host contract, so the stand the README's `1.0.0` condition asks for started
again: `0.12.0` is a minor in which no public entry is added, removed or changed, measured by
`docs/public-api.txt` not moving. Instruments and pages only: the patched OTP floors, the suite
in FIPS mode under two validated OpenSSL FIPS providers, the weekly advisory watch, and
`docs/fips.md` on platforms a provider's certificate does not name.

## Before: `0.11.0`, freeze-readiness and a security floor

So that `1.0.0` freezes this package's own call surface and nothing a shared contract or a
sibling system may still move: the request's context reaches dispatch under a reserved `:mcp`
key, resource templates are nodes (`schema_version` `4`), the wire's bytes no longer depend on
the OTP release, and a growth table marks which value sets may grow. Two documented breaks
(`UPGRADING.md`'s row). Beside them, the optional `Bandit` requirement rises to `~> 1.15` for the
advisories published against earlier releases.

## Before: `0.10.1` and `0.10.0`

`0.10.1`, the fixes from the project's own security review; `0.10.0`, the quiet minor:
instruments and pages, no public entry added, removed or changed (the suite in FIPS mode in CI
on the validated OpenSSL FIPS provider, a CycloneDX SBOM attested to each release tarball, the
documentation free of em dashes).

## After `1.1.0`: additions at the minor, from `1.2.0`

Decided, in this order, each additive so no `1.x` consumer is broken by it:

1. **A federation seam**, for merging connectome graphs from several nodes. The trust
   questions it must answer first are listed in `docs/threat-model.md` ("Federation").
2. **Effective connectivity**: the observed graph weighted into the declared one.
3. **The Tasks extension** of the `2026-07-28` revision: not built today and not refused
   either; an addition, like the two above.
4. **Verifiers in TypeScript and Python**, published to npm and PyPI: the connectome's canonical
   bytes and hash recomputed from `docs/connectome-canonical.md`, and `beam_mcp_signer`'s
   signatures and carriers checked as its `Verify` module checks them. First a conformance
   vector set exported from the Elixir packages' tests, which every implementation runs in CI,
   so a disagreement between any two fails the build.

Throughout: security fixes on the latest minor as `SECURITY.md` commits, dependency updates
through Dependabot, and the protocol revisions the MCP specification publishes, tracked as
they are released.

## What this project will not do

These are decisions, not a backlog. Each is an entry on `docs/will-not-implement.md` with the
test that holds it:

- compute a verdict on an edge, hold a key, make a signature of its own, or decide authority
  (a signer that holds a key is the separate package `beam_mcp_signer`);
- hold a tool, a domain or a concrete catalog;
- issue or honour a session, carry OAuth, or act as an MCP client;
- put a payload byte into the observed graph, or claim a capability the specification does
  not define;
- enumerate all paths or match motifs in the connectome;
- run a multi-round-trip request.

Also out of scope for the year: tools, policy, risk tiers, approvals and receipts, which
belong to the applications that embed this package.

## How the roadmap changes

A change to the order or the scope is recorded here and in the CHANGELOG, in the pull request
that makes it. The maintainer decides (`docs/governance.md`); a proposal is an issue on the
repository.
