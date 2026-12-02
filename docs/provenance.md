<!--
SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
SPDX-License-Identifier: Apache-2.0
-->

# Build provenance

What is attested about the package hex.pm serves, what the attestation binds to, how to verify
it, and how to reproduce the bytes without trusting anyone. Where a sentence here and a
measurement disagree, the measurement is the record; the measurements are named.

## What is attested, and what it binds to

On every release tag, CI builds the Hex tarball and attests its SHA-256 with GitHub's
build-provenance attestation (SLSA build provenance, Sigstore-signed, held in the repository's
attestation store), naming the repository, the commit and the workflow that built it
(`.github/workflows/provenance.yml`). The outer tarball's SHA-256 **is** the "Package checksum"
hex.pm records, so the attested subject is the identifier a consumer already sees on the
package page. The owner tags and publishes; the workflow attests and never publishes.

## The bytes are canonical by construction, not by luck

`mix hex.build` packages the working tree as it lies, and two things about a working tree are
the machine's, not the commit's: each entry carries the file's on-disk **mode** (a checkout
under umask 002 gives `664`, under 022 gives `644`), and a directory named in `files:` is
walked in **readdir order** (ext4's per-filesystem hash order; tmpfs's another). Measured on
2026-09-17: one commit gave three checksums (this machine's tree, a umask-022 checkout, a
tmpfs checkout) with the same 39 files inside. A tarball built from a working tree is that
machine's; an attestation over it would describe bytes no other machine reproduces.

So the release tarball is built by one script on every seat: CI, the publisher, a stranger
reproducing it:

```sh
tools/release_tarball.sh v0.11.0 beam_mcp-0.11.0.tar   # with the Hex tools/hex-version names
```

It `git archive`s the ref with `tar.umask=022` (every file `644` whatever the machine's umask,
and only tracked files; a draft under `docs/` cannot ship), extracts with permissions
preserved, resolves the lock's dependencies, and runs `mix hex.build` there; `mix.exs` names
its `files:` as globs, so the entry order is `Path.wildcard`'s sort and not a filesystem's.
Measured: the same commit built this way on ext4 and on tmpfs gave one tarball, byte for
byte, every entry `644`. A test builds it and pins the structure (the modes, the order, the
checksum) on every run of the suite.

**A release verifies only if it was published with the same script** (`--publish` runs
`mix hex.publish` from the canonical tree). The tag's run downloads the bytes hex.pm serves
and verifies the attestation against them; a release published from a working tree fails that
step, loudly, and carries an attestation that describes nothing on hex.pm. The order is
publish, then push the tag: on a tag the run treats a tarball hex.pm does not yet serve as a
failure, not as a pass.

## Verify a published tarball

```sh
v=0.11.0
curl -fsSLO "https://repo.hex.pm/tarballs/beam_mcp-${v}.tar"
gh attestation verify "beam_mcp-${v}.tar" --repo ScriptKittyOS/beam_mcp \
  --signer-workflow ScriptKittyOS/beam_mcp/.github/workflows/provenance.yml
```

`--signer-workflow` holds the attestation to this repository's provenance workflow, not merely
to any workflow in the repository.

`gh attestation` needs GitHub CLI 2.49 or newer (Ubuntu's packaged 2.45 does not have it,
measured here), and it is the verifier GitHub documents; the attestation is a Sigstore bundle
(`gh attestation download` fetches it; the repository's Actions tab lists each one under
*Attestations*), so another Sigstore verifier can read it, but no such path is measured here
and none is claimed. What a verifier proves: the tarball's digest is the one a run of
`provenance.yml` at a named commit of this repository produced, signed through Sigstore at the
time. What it does not prove:
anything about that commit's contents; that is the tree's own record (the gate, the review
record), reachable from the commit the attestation names.

## Verify a release tag's signature

Every release tag, `v0.1.0` on, is an annotated tag signed with the maintainer's OpenPGP key.
The key is published on the maintainer's GitHub account (the login `CODEOWNERS` names), and
its fingerprint is:

```text
24FE 4F05 E3E8 EC26 1462  A0C7 82A6 7035 D628 7F15
```

```sh
f=24FE4F05E3E8EC261462A0C782A67035D6287F15
export GNUPGHOME="$(mktemp -d)"                                # a keyring of its own, not yours
curl -fsSL https://github.com/HackTuah.gpg | gpg --import
git fetch --tags origin
git verify-tag --raw "v${v}" 2>&1 | grep -q "^\[GNUPG:\] VALIDSIG .* ${f}\$" \
  && echo "v${v}: signed by the key above" || echo "v${v}: NOT VERIFIED"
```

The last command is the check: it passes only when the tag carries a valid signature whose
primary key has the fingerprint above (the last field of GnuPG's `VALIDSIG` line). The account
may publish other keys, and your own keyring holds others; `git tag -v` says "Good signature"
for any key it knows, so it is not the check, and until 1.0.2 this page asked the reader to
compare the fingerprint by eye. The keyring made here is a temporary directory: `unset
GNUPGHOME` afterwards.

A tag signature says the maintainer named that commit as the release; the attestation above
says which bytes CI built from it; the two together connect the source you can read to the
tarball hex.pm serves. The private key is held on the maintainer's own machine, not on GitHub
or hex.pm, which only distribute. If the key is ever replaced, this page and the CHANGELOG
say so in the same commit, with the new fingerprint.

## The SBOM

From `0.10.0` each release also carries a software bill of materials: CycloneDX 1.6, JSON, the
runtime dependency set (the Hex packages at their locked versions, and the OTP and Elixir
applications), generated from the tag's tree by `tools/sbom.sh` with the EEF's `mix_sbom`
(pinned by version and by the release asset's SHA-256; nothing is added to `mix.exs` or
`mix.lock`) and attested to the same tarball digest as the provenance. `plug` and `bandit`
appear although they are optional dependencies of this package: the tool has no notion of an
optional dependency. Releases up to 0.10.1 were generated with `mix_sbom` 0.11.0, which could
not read the `tools: :optional` entry in `mix.exs`, so the script rewrote that one line to
`:tools` in its scratch copy (the component list is the same). From 0.12.0 the tool reads the
form and the script reads the tree exactly as tagged.

```sh
gh attestation verify "beam_mcp-${v}.tar" --repo ScriptKittyOS/beam_mcp \
  --predicate-type https://cyclonedx.org/bom
gh attestation download "beam_mcp-${v}.tar" --repo ScriptKittyOS/beam_mcp \
  --predicate-type https://cyclonedx.org/bom        # writes sha256:<digest>.jsonl
jq -r '.dsseEnvelope.payload' sha256:*.jsonl | base64 -d | jq '.predicate' > "beam_mcp-${v}.cdx.json"
```

The release workflow runs the download and the extraction above on every tag and compares the
result with the document it generated, so the commands are the ones measured. The SBOM is not
byte-reproducible (CycloneDX gives each document a fresh serial number and timestamp); what
binds it to the package is the attestation over the tarball's digest.

## Reproduce the bytes

Trust nothing above; build it:

```sh
git clone https://github.com/ScriptKittyOS/beam_mcp && cd beam_mcp
tools/release_tarball.sh "v${v}" "rebuilt-${v}.tar"     # prints the sha256 = the package checksum on hex.pm
```

The script needs Elixir, Erlang, the Hex that `tools/hex-version` names, bash, git and
`sha256sum` or `shasum`, and it refuses any other Hex with the command that installs the right
one. CI builds with the pair `.tool-versions` names, copied into the workflow (Elixir 1.18 on
OTP 28), and installs the same Hex from the same file. The tarball carries no compiled code, and
Hex is what packages it, which is why Hex is pinned: 2.4.0 and 2.5.1 gave byte-identical
tarballs of one commit (measured), but 2.5.2 (hex_core 0.20) sorts the tarball's entries and its
metadata `files` list, so the same commit has a different checksum under 2.5.1 and under 2.5.2
or later (measured 2026-10-19). From Hex 2.6.0 the package's metadata also records the Hex that
built it (`build_env`), so each Hex version gives its own checksum for one tree (measured on
`v0.13.0`: Hex 2.5.3 `30e98c64…`, the published one; 2.6.0 `c543f222…`; 2.7.0 `1116e3b3…`).
A release reproduces byte for byte only under the Hex that built it:

| releases | built with |
|---|---|
| up to and including 0.10.1 | Hex 2.5.1 |
| 0.11.0 to 0.13.0, the first cut under the pin | Hex 2.5.3 |
| from 1.0.0 | Hex 2.7.0 |

```sh
mix local.hex 2.5.3 --force    # from inside the clone: a version manager keeps one Hex per Elixir
RELEASE_HEX=2.5.3 tools/release_tarball.sh v0.13.0 rebuilt-0.13.0.tar
```

The canonical bytes assume ASCII file names: a non-ASCII name is encoded by the machine's locale, and a test
holds every packaged name to ASCII.

## Release trust: what each channel proves, and with what

A release's bytes are named by one value, the tarball's SHA-256, which is hex.pm's package
checksum. Every channel below binds that value or the commit it is built from. All but the
last sign with a classical algorithm:

| channel | what it binds | signed with | what it holds against |
|---|---|---|---|
| hex.pm's registry | the checksum, in the registry resources a client fetches (registry v2) | RSA over SHA-512, hex.pm's registry key | an index altered by a mirror or on the network path; not a compromise of hex.pm itself |
| Build provenance (SLSA) | the tarball's digest, built from the tag by `provenance.yml` | Sigstore: a short-lived ECDSA P-256 certificate, the signature logged in Rekor | a tarball not built from the tagged tree by that workflow |
| SBOM attestation (CycloneDX) | the same digest | the same | an SBOM that does not describe these bytes |
| The signed tag | the commit the tarball is built from | the maintainer's OpenPGP key, Ed25519 over SHA-512 | a moved or forged tag |
| The release signature (from `1.0.0`; `0.13.0` signed after its release) | the checksum and the tarball's SHA-512, in a signed statement | the project's release keys: ML-DSA-87 and ECDSA P-384, both held in AWS KMS | a tarball this project did not release, under a break of hex.pm's registry key or of Sigstore, and, through ML-DSA-87, a quantum adversary; not a compromise of the GitHub accounts that can tag and approve a release (above) |

What follows from the table:

- **Check more than one.** The channels are independent: a consumer who checks only hex.pm's
  registry signature is protected by that key alone. hex.pm's report of its 2026-11-24 incident
  (CVE-2026-129514) says the registry signing key could have been read and was not rotated
  with the other credentials; a replacement that supports rotation is under
  hexpm/specifications#96. So the checks on this page, the attestations and the tag against
  the bytes hex.pm serves, are the ones this project asks a consumer to run.
- **One of them is post-quantum.** RSA, ECDSA and Ed25519 are all forgeable by a
  cryptographically relevant quantum computer, and the first four channels offer no
  post-quantum signature. The release signature is the independent post-quantum check. Its
  ML-DSA-87 signature is made with this project's own key, not hex.pm's, GitHub's or
  Sigstore's ("The release signature" below).
- **The checksum is the anchor.** The tarball is canonical by construction ("The bytes are canonical
  by construction" above), so anyone can rebuild it from the tag and compare
  the checksum; no channel has to be trusted for that comparison.

## The release signature

From `1.0.0` each release's tarball is signed with the project's own release keys. `0.13.0` is
signed after its release. The same keys sign `beam_mcp_signer`'s releases.

| scheme | standard | public key (in `release-keys/`) | sha256 of its DER SubjectPublicKeyInfo |
|---|---|---|---|
| `mldsa87` | ML-DSA-87, FIPS 204 | `mldsa87-0b9dc2c7615418b6.pem` | `0b9dc2c7615418b6d9b904d9887125f6e979a84ff3a430e95e2b1f3b401e4648` |
| `ecdsa_p384_sha384` | ECDSA P-384 with SHA-384, FIPS 186-5 | `ecdsa_p384_sha384-a5f29ff4bb6ba809.pem` | `a5f29ff4bb6ba809564f49d0d9346f68a238854205c74bc08b1bcd9dcb8a6298` |

The private keys are AWS KMS keys and are never exported. `provenance.yml`'s `sign` job signs
on a run that claims a release, after the attest job has held the tarball to the bytes hex.pm
serves. It reaches KMS through GitHub's OIDC token, under a role that may only sign, with each
key held to its one algorithm.

Who can cause a signature, stated as it is. The job runs in the `release-signing` environment,
and the role trusts only that environment of this repository and of `beam_mcp_signer`. The
environment admits only `v*` tags. A tag ruleset lets only the repository admin create, move or
delete a `v*` tag. Each signing run then waits for approval by a required reviewer: the
maintainer, or a named second maintainer. So a signature needs the admin's tag and a
reviewer's approval, both on GitHub. Before 2026-11-30 neither the tag ruleset nor the reviewer
existed, and any account with push access could have pushed a `v*` tag carrying its own
workflow (a review lane found it). The signing service's log shows no signature in that time
other than this project's own runs.

What is signed is a statement of five lines, each ending in a line feed:

```text
beam_mcp release statement v1
package beam_mcp
version 1.0.0
sha256 <the tarball's SHA-256: hex.pm's package checksum>
sha512 <the tarball's SHA-512>
```

The ML-DSA-87 signature is pure ML-DSA with an empty context, over the statement's bytes. The
P-384 signature is ECDSA over the statement's SHA-384, written as `r || s`. SHA-512 is in the
statement because FIPS 204 §5.4 asks a digest signed under ML-DSA-87 for 256 bits of collision
strength. The name and version come from the tarball's own metadata, so a statement cannot
describe a tarball under another name.

The signature document is attested over the tarball's digest, as the SBOM is. GitHub's
attestation search filters only by the predicate types it knows, so fetch every attestation for
the digest and pick the release signature by its type. To fetch it and check it (ML-DSA-87 needs
an OTP whose `:crypto` links OpenSSL 3.5 or later, OTP 28.1 and up):

```sh
v=1.0.0
t=https://github.com/ScriptKittyOS/beam_mcp/blob/main/docs/provenance.md#the-release-signature
curl -fsSLO "https://repo.hex.pm/tarballs/beam_mcp-${v}.tar"
d=$(sha256sum "beam_mcp-${v}.tar" | cut -d' ' -f1)
gh api "repos/ScriptKittyOS/beam_mcp/attestations/sha256:${d}" --jq '.attestations[].bundle | tojson' \
  | jq -c --arg t "$t" 'select(.dsseEnvelope.payload | @base64d | fromjson | .predicateType == $t)' \
  > signature.bundle.jsonl
gh attestation verify "beam_mcp-${v}.tar" --repo ScriptKittyOS/beam_mcp --bundle signature.bundle.jsonl \
  --predicate-type "$t" --signer-workflow ScriptKittyOS/beam_mcp/.github/workflows/provenance.yml
head -1 signature.bundle.jsonl | jq -r '.dsseEnvelope.payload' | base64 -d | jq '.predicate' > signature.json
elixir tools/release_signature.exs verify "beam_mcp-${v}.tar" signature.json \
  --package beam_mcp --version "${v}"
```

`gh attestation verify` checks who attested the document: this repository's provenance workflow,
through Sigstore. `tools/release_signature.exs verify` checks the signatures under the project's
own keys, independent of GitHub and Sigstore. That second check is the one this section exists for.

`verify` holds the document's statement to the tarball's own two digests and checks the
signatures before it reads anything inside the tarball; then the tarball's metadata must name
the release the signature names, and that release must be the one named by `--package` and
`--version`. Both are required: the same keys have signed every release of both packages, and
without them a genuine older release, or the other package, served in this one's place would
verify (they were optional until 1.0.2, and it did). The answer is the exit status: 0 with one
line beginning `verified:`, or 1 with one line beginning `NOT VERIFIED:`. A script, or an agent
reading a terminal, checks the status and not the text. It requires both algorithms unless
told otherwise. A reader who relies
on one names only that one, with `--require mldsa87` or `--require ecdsa_p384_sha384`. There is
no any-of, because a reader who would accept "either" loses the moment someone strips the
signature they rely on. The tool is `beam_mcp_signer` `0.5.0` from hex.pm, installed through
`tools/release_signature.lock` with each package's checksum, so a release is checked by a
published signer and not by the tree being released. Any FIPS 204 or FIPS 186-5 implementation
can do the same check. For example, OpenSSL 3.5 checks the ML-DSA-87 signature:

```sh
jq -j .statement signature.json > statement.txt
jq -r .signatures.mldsa87.signature signature.json | base64 -d > mldsa87.sig
openssl pkeyutl -verify -pubin -inkey release-keys/mldsa87-0b9dc2c7615418b6.pem \
  -rawin -in statement.txt -sigfile mldsa87.sig
```

That checks the signature over `statement.txt`, and says nothing yet about the tarball. Hold
the two together before relying on it:

```sh
elixir tools/release_signature.exs statement "beam_mcp-${v}.tar" --against statement.txt
```

It exits 0 only when `statement.txt` names the tarball's SHA-256 and SHA-512 and the tarball's
own metadata names the same package and version; the digests are compared before anything
inside the tarball is read. `sha256sum` and `sha512sum` against the statement's last two lines
are the same check without this tool. Read the package and the version off the statement's
second and third lines yourself: the signature covers them, and nothing here knows which
release you meant to fetch.

A KMS key is not rotated in place. A new key gets a new file in `release-keys/`, a new
fingerprint, and a line in the CHANGELOG. A key that signed a release stays in the directory,
so its releases still verify. That holds for a key retired in good order. `verify` accepts any
key in `release-keys/` that a document names, so a key believed compromised does not stay: its
file is deleted in a commit that says why, the releases it signed that are still supported
are signed again under the new key, and a security advisory names the commit. A checkout from
before that commit still accepts the old key, which is why the advisory names it.

## Releases before this page

`0.5.0` and earlier carry no attestation and were built from working trees: their bytes are
the publishing machine's (the 0.5.0 tarball's entries carry `664`), reproducible on that
machine (measured for 0.5.0) and not by the script above, which builds `644` entries in glob
order. Their provenance is the tag and the checksum, nothing more.

## Hex's own transparency log

When Hex ships a native transparency log for releases, this page moves the verification to it
and keeps the GitHub attestation as the second witness; nothing about what is attested changes,
since the subject is already the checksum Hex records.
