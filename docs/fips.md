<!--
SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
SPDX-License-Identifier: Apache-2.0
-->

# FIPS mode

What a host running under FIPS 140 needs from this package, and what this package needs
from the host. The package enables nothing: FIPS mode belongs to the runtime the host builds
and starts. What this page says about the runtime is Erlang/OTP's documentation for
`crypto`, restated and quoted where the words matter, so a host verifies it there rather
than here; the two sentences below that are this page's own inference from OTP's source are
marked as such.

## What the package needs from a FIPS-mode host

Only that `:crypto.hash/2` answer for `:sha256`, `:sha384` and `:sha512`. Those are the SHA-2
digests of FIPS 180-4, approved under FIPS 140-3, and they are the only three names the
canonical envelope may carry ([`docs/crypto-posture.md`](crypto-posture.md)). Nothing this
package calls is disallowed in FIPS mode: it uses no MD5, no SHA-1, no cipher, no MAC, no
key derivation and no random source: `:crypto.hash/2` at one site is its whole use of the
library (`test/beam_mcp/boundary/no_key_holding_test.exs`, both tests). A host that has
enabled FIPS mode therefore runs this package unchanged, and a graph hashed under FIPS mode
has the same bytes and the same hash as one hashed outside it: the digest is the digest. Both
are measured, not only reasoned: the whole suite passes in FIPS mode, the canonical-hash
goldens included (below, "Measured").

## What a FIPS-mode host needs, and this package does not provide

FIPS mode is a property of the `crypto` application and the OpenSSL it is linked against,
and it is the host's to establish. What follows is OTP 28's `crypto` documentation (the
`-doc` strings of `crypto.erl` in `crypto-5.7`, and its application configuration
parameters), restated; where this page and OTP's differ, OTP's is right.

1. **An Erlang/OTP `crypto` built with FIPS support** (the configure option
   `--enable-fips`), linked against an OpenSSL 3 whose **FIPS provider is installed and
   validated** on that machine. `:crypto.info/0` reports `fips_provider_available: true`
   when the provider is there. `:crypto.info_fips/0` answers, in OTP's words, `:enabled`
   when running in FIPS mode or `:not_enabled` if `crypto` was built with FIPS support, and
   "for other builds this value is always `:not_supported`", so `:not_supported` names the
   build, not the provider: a FIPS-built `crypto` over a library with no provider answers
   `:not_enabled`, when FIPS mode was not requested; when it was, see the next step, since
   OTP does not load at all. Measured on the development runtime that wrote this page (OTP 28.1.1,
   OpenSSL 3.0.13, no FIPS provider): `:not_supported`, `fips_provider_available: false`,
   and `:crypto.enable_fips_mode(true)` answers `false`.
2. **The `crypto` configuration parameter `fips_mode: true`, in the application environment
   before the `crypto` module is first loaded**, in `sys.config` or the release's
   configuration, not set at runtime after the fact. In OTP's words, "this setting will
   take effect when the nif module is loaded", and: **"if FIPS mode is requested but not
   available at run time the nif module and thus the crypto module will fail to load. This
   mechanism prevents the accidental use of non-validated algorithms."** So a host that sets
   the parameter on a runtime without a validated provider does not get `:not_enabled`; it
   gets no `crypto` module at all. **Measured (2026-09-23, OTP 28.1.1 built with FIPS
   support, the provider configuration withheld): the module's `on_load` fails ("Library
   load-call unsuccessful") and an error report says so, but `application:start(crypto)` and
   `application:ensure_all_started(crypto)` still answer `ok`**, since the `crypto`
   application has no callback module to fail. So a release whose `.app` requires `crypto`
   (this package's does) boots, and the first `:crypto` call raises `UndefinedFunctionError`:
   this package's `:crypto.hash/2` raises then, and nothing is hashed without the provider.
   An earlier version of this page said the application fails to start and the release does
   not boot; that was reasoned from OTP's words and the measurement corrected it. The
   refusal is real but arrives at the first call, not at boot, which is why the check in
   step 3 matters. (This page's own inference
   from OTP's `on_load`, not OTP's words: the parameter is read once, when the module loads,
   so a value set after that changes nothing until the module is loaded again.) This is
   why OTP says `crypto:start/0` "does not work if FIPS mode is to be enabled" and to use
   `application:start(crypto)` instead: the application must be loaded, with its
   environment, before the module is. A release does this for every application its `.app`
   files require, and this package's `.app` lists `crypto` as a required application, so a
   release that includes `beam_mcp` loads and starts it (it did not until 0.6.0, the release
   this page arrives in: an HTTP host had `crypto` only through `plug` and
   `bandit`, both optional, and a stdio-only release would have had no `:crypto.hash/2` at
   all; writing this page found it, and `test/beam_mcp/connectome/canonical_test.exs`
   "the .app the build writes depends on crypto, so a release without plug and bandit still
   hashes" holds it).
3. **A check at start.** `:crypto.info_fips/0` answers `:enabled` once the parameter took; a
   host that requires FIPS mode checks it at start and refuses to serve otherwise, because
   OTP's own refusal (the module not loading) surfaces only at the first `:crypto` call, not
   at boot (measured, step 2). Load `crypto` before the check and apart from it: in Elixir,
   expanding a remote call to `:crypto` loads the module, so a check written in the same
   expression as the load can read a `crypto` loaded before `fips_mode` applied. The
   older way, `:crypto.enable_fips_mode(true)` at runtime (`true` when it took, `false`
   when it did not), **is deprecated in OTP 28** ("use config parameter fips_mode", in
   the deprecation's own words) and is named here only so a host reading older guidance
   knows what replaced it.

This package calls none of `:crypto.enable_fips_mode/1`, `:crypto.info_fips/0` or
`:crypto.info/0` (the three are barred from `lib/` by the same census that bars every
`:crypto.` function but `hash/2`), and it sets no application environment: the
package-reach census (`test/beam_mcp/boundary/package_reach_test.exs`) pins the functions
called on `Application` to `load/1` and `spec/2`, reads only, so the package cannot enable
FIPS mode by accident or on purpose, and cannot report on it; the host's configuration and
start-up are where that lives. Nothing here is a claim that this package, or a host running
it, is FIPS-validated: validation is a property of a cryptographic module (the OpenSSL FIPS
provider) and of the process that certified it, and this package holds no such module.

## Measured: this package in FIPS mode

`.github/workflows/fips.yml` runs the suite on every push to `main`, on each pull request that
touches the code, and weekly, on x86_64 and on aarch64, once with each of two OpenSSL FIPS
providers. Erlang/OTP 28.5.0.9 (a patched release of the pinned line, at its floor in
`tools/otp-floors`) is built with `--enable-fips` over OpenSSL 3.5.9's libcrypto, and the
provider is built from the source its certificate validates, following that certificate's
security policy (`enable-fips`, `make install_fips`, `openssl fipsinstall` on the machine that
runs it):

| Provider | CMVP certificate (FIPS 140-3) | What this package uses from it | ML-DSA-87 |
|---|---|---|---|
| 3.5.9 | [#5586](https://csrc.nist.gov/projects/cryptographic-module-validation-program/certificate/5586), Level 1, 2026-11-13 | SHA-256, SHA-384, SHA-512 | approved (pure, and with external μ) |
| 3.1.2 | [#4985](https://csrc.nist.gov/projects/cryptographic-module-validation-program/certificate/4985) | SHA-256, SHA-384, SHA-512 | not in the module |

Before any test runs, the same VM asserts `:crypto.info_fips()` is `:enabled` and the provider
reports its build version. It also signs and verifies one message with ML-DSA-87 and requires
the answer each certificate implies: it must work under 3.5.9 and must be refused under 3.1.2.
This package performs no signature; the row is there because a signer behind
`BeamMCP.Signer` (beam_mcp_signer's ML-DSA-87) runs in the same VM. A negative control shows
that without the provider configuration `fips_mode true` gives no working `crypto`.

Measured 2026-09-23 on the 28.1.1 toolchain, x86_64, with the 3.1.2 provider:
`:crypto.info_fips()` answers `:enabled`, `fips_provider_available: true`,
`fips_provider_buildinfo: "3.1.2"`, the linked library OpenSSL 3.5.8; `:crypto.hash(:md5, _)`
raises `notsup` ("Bad digest type in FIPS"); SHA-256, SHA-384 and SHA-512 answer, SHA-256 of
`abc` being the FIPS 180-4 test vector; and the suite passes, 11 properties and 729 tests, 0
failures. A FIPS-built OTP started without `fips_mode` answers `:not_enabled`, as step 1 says.

**This is not a validation claim.** Validation belongs to a cryptographic module and the
operational environments its certificate names. A GitHub runner is not one of them. #5586
names x86_64 machines (Ubuntu 22.04 and 24.04, Debian, FreeBSD, Windows) and an Apple M4, and
**no Linux on aarch64**; its security policy lists no vendor-affirmed environments. A host's
FIPS posture is its own build of OTP and OpenSSL on its own platform. What the job proves is
that this package's behaviour does not change in FIPS mode, under either provider.

**A host on a platform its provider's certificate does not name.** The FIPS 140-3 CMVP
Management Manual (version 2.8, 2026-11-20, section 7.9.2) lets a user port a validated
module: for a Level 1 operational environment, a software module "will remain compliant with
the FIPS 140-3 validation on any general-purpose platform/processor that supports the
specified operating system listed on the validation entry, or another compatible operating
system", and the user may not modify the module. A user may recompile it only where the
module's security policy gives the method, followed without change; #5586's section 11.1 gives
the build from the unmodified 3.5.9 source. So a host that builds provider 3.5.9 that way on
Ubuntu 24.04 or Debian 12 on aarch64 (an AWS Graviton instance, say) may affirm the module's
continued validation itself; the manual adds that "the CMVP makes no statement as to the
correct operation of the module or the security strengths of the generated keys" on such a
port. Whether a platform's operating system is "compatible" (an NVIDIA Jetson's JetPack
Linux is Ubuntu-based) and whether a given policy accepts a user's affirmation are the host's
questions. Two modules have aarch64 Linux among their tested environments: AWS-LC 4
([#5595](https://csrc.nist.gov/projects/cryptographic-module-validation-program/certificate/5595),
Graviton4), which OTP's `crypto` does not build against, and the Chainguard FIPS Provider for
OpenSSL 3.6.0-r4 ([#5523](https://csrc.nist.gov/projects/cryptographic-module-validation-program/certificate/5523),
Graviton3), a commercial build of OpenSSL 3.6's provider, not measured here.

## What FIPS mode changes for a consumer

Nothing about the bytes or the hash. A verifier in FIPS mode and one outside it compute the
same digest over the same bytes; the algorithm the envelope names is one the FIPS provider
serves. A consumer whose policy accepts only SHA-384 or SHA-512 asks the host for that
`algorithm:` and refuses envelopes naming another: the consumer's policy, stated in the
consumer ([`docs/connectome-canonical.md`](connectome-canonical.md), rule 9).

A host whose policy follows the CNSA 2.0 algorithm list asks for `algorithm: :sha384` or
`:sha512`: the list names SHA-384 and SHA-512, and the package's default is `:sha256`, which is
unchanged. Where the hash is then signed by ML-DSA-87, ask for `:sha512`. FIPS 204 section 5.4
asks that a digest signed in place of a message have at least the signature's collision
strength: 256 bits for ML-DSA-87, which SHA-512 has and SHA-384 (192 bits) does not. Under
ECDSA P-384, a 192-bit signature, `:sha384` is matched. Signatures, their algorithm and where
their keys are held belong to the signer behind `BeamMCP.Signer`, not to this package.

A host's TLS in FIPS mode under provider 3.5.9 completes TLS 1.3 handshakes whose only key
exchange is SecP384r1MLKEM1024 or ML-KEM-1024, measured with this package's HTTP transport
behind `Bandit` (`test/beam_mcp/transport/pq_tls_test.exs`, run by the FIPS leg). They are not
the same thing for that policy: ML-KEM-1024 alone is the CNSA 2.0 key-establishment algorithm,
while SecP384r1MLKEM1024 is a hybrid that adds P-384 to it, and CNSA 2.0 does not require a
hybrid. With an ML-DSA-87 certificate as the only signature algorithm and ML-KEM-1024 as the only
group, one handshake uses only CNSA 2.0's public-key algorithms; the same file measures that,
MCP served over it, on the box leg and the FIPS 3.5.9 rows. Under 3.1.2 OTP lists the ML-KEM
groups too, and a handshake with one exits: configure them only under a provider that serves
ML-KEM.
