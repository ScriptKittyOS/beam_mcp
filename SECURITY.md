<!--
SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
SPDX-License-Identifier: Apache-2.0
-->

# Security Policy

## Reporting a vulnerability

Report privately through **[GitHub Security Advisories](https://github.com/ScriptKittyOS/beam_mcp/security/advisories/new)**.
Please do not open a public issue for a suspected vulnerability. A report that cannot go
through the form (no GitHub account, or a concern about the form itself) goes to
**security@scriptkittyos.com**, the maintainer, and is answered on the same commitments as below.

Useful in a report: the protocol revision and transport, a request that triggers it, what you
expected and what happened. A failing test is welcome and never required.

## What this project can commit to

**One maintainer** answers security reports and decides what is done about them. Three more people
hold access, so the project can go on without that maintainer (`docs/succession.md`). The
commitment is written to be one that can be kept rather than one that sounds reassuring:

- **Acknowledgement within 7 days.** If you have heard nothing after 7 days, assume the report
  did not arrive and open a public issue saying only that you are waiting on a security
  response, no detail; a reporter without a GitHub account mails the address above again,
  which is the only fallback that route has.
- **An assessment within 30 days** of acknowledgement: whether it is in scope, and if so a
  rough severity and intended fix window. If it will take longer, you will be told that
  instead of being left waiting.
- **Credit in the advisory and the changelog**, unless you ask otherwise.

There is no paid bounty, and no guaranteed fix deadline. One person answering reports
cannot honestly promise a 24-hour turnaround, so this policy does not.

This policy is a maintainer's commitment and claims no regulatory status: it does not assert
that the package, its author or its distribution meets any statutory scheme's definition of a
product, a manufacturer or a steward.

## Severity, in this package's terms

The assessment names one of four levels, by what a defect lets a client do to the host that
embeds this package, not by a generic score. The fix window is the intent stated at
assessment; the 30-day assessment window above is the commitment.

| level | what it means here | fix window (intent) |
|---|---|---|
| **Critical** | A client reaches dispatch with arguments the advertised schema forbids, or reaches a tool the catalog did not advertise, or crashes the host's server process with one message. | A patch release of the supported minor carrying only the fix, as soon as it can be cut. |
| **High** | A client is served under a protocol revision it did not declare, or reads server internals across the wire (a stack, a path, a secret in a fault), or desynchronises the reader so one message is read as another. | The next scheduled release, or sooner if a workaround cannot be stated. |
| **Medium** | A bound (line, body, nesting, connection) can be exceeded or evaded so the host buffers without limit, where a stated workaround exists (a transport option where one exists, the HTTP transport's timeouts, or a limit in front of the package). | A scheduled release; the workaround published at assessment. |
| **Low** | Wrong error codes or messages, a refusal that names more than it should, a documented behaviour the package does not quite match. | With other work; recorded in the changelog when fixed. |

The examples are this package's own surface (see *In scope*); a report about a host's tool or
an injected function is out of scope at any level.

## CVEs

Advisories are published from this repository's GitHub Security Advisories. CVE IDs come from
the [Erlang Ecosystem Foundation's CNA](https://cna.erlef.org/), the CVE Numbering Authority for
every active package on hex.pm (GitHub is a CNA too, and does not assign for a package another CNA
covers). An advisory that warrants one is requested before publication: Critical and High always are;
Medium when a consumer needs an identifier to act on; Low rarely. Whether it qualifies is the
CNA's decision, which scores it with CVSS. The EEF CNA's points of contact
(@IngelaAndin, @maennchen, @voltone) are added to the draft advisory as collaborators, the CVE is
left as "request later", and the ID they assign is entered as an existing CVE
([their maintainer process](https://cna.erlef.org/maintainer-process)). A published advisory
reaches the GitHub Advisory Database and OSV, the source hex.pm's registry advisories are fed
from and `mix hex.audit` reads, so a consumer running the audit sees it against their lock
file without this project telling them.

## In scope

The package's own code, `lib/`:

- **Protocol handling**: malformed, hostile or ambiguous JSON-RPC that crashes the server,
  bypasses validation, or is answered under the wrong protocol revision.
- **Framing and bounds**: input that escapes the line or body limits, or desynchronises the
  reader so one message is interpreted as another.
- **Schema validation**: arguments that reach dispatch despite violating the schema the
  catalog advertised, including key- or type-confusion between the validated form and the
  dispatched form.
- **Era confusion**: a request served under a protocol revision other than the one it
  declared.
- **Information disclosure across the wire boundary**: server internals reaching a client
  that should not see them.

## Out of scope

- **What a host's tools do.** This package validates and routes; it does not execute. A tool
  that deletes files when asked is the host's design, not a defect here.
- **Anything the host injects**: the catalog, the dispatch function, and whatever they reach.
- **Transport security.** stdio is a local pipe; confidentiality and authentication of that
  channel belong to whatever spawns the process.
- **Denial of service through legitimate volume.** Bounds exist to stop unbounded buffering,
  not to ration throughput.
- **Dependencies**, unless the defect is in how this package uses one. Report those upstream.

## Known, already public

Recorded so they are not reported as discoveries, and so their status is not mistaken for
ignorance of them:

- **What this package bounds and does not close is written down.** Every row of
  [`docs/threat-model.md`](docs/threat-model.md) marked BOUNDED or DELEGATED says what is left
  to the host or to the HTTP server, with the measurement. A report that such a row is wrong,
  or that its number does not hold, is a finding; a report that restates the row is not.

## Published advisories

Every advisory this project has published, with its CVE where one is assigned. The advisory is
the record; the fixed version is in its CHANGELOG entry.

| advisory | severity | CVE | fixed in | what |
|---|---|---|---|---|
| [GHSA-rq49-3p32-pggg](https://github.com/ScriptKittyOS/beam_mcp/security/advisories/GHSA-rq49-3p32-pggg) | High | none: the EEF CNA found it does not qualify (a stdio server runs locally, so no security boundary is crossed) | `0.10.1` | the stdio transport wrote fault reports to standard output, the protocol channel |
| [GHSA-mrg2-4747-fmpw](https://github.com/ScriptKittyOS/beam_mcp/security/advisories/GHSA-mrg2-4747-fmpw) | Medium | [CVE-2026-88257](https://www.cve.org/CVERecord?id=CVE-2026-88257) | `0.10.1` | the advertised input schema was enforced at the top level only |
| [GHSA-x58h-5gfm-x4p8](https://github.com/ScriptKittyOS/beam_mcp/security/advisories/GHSA-x58h-5gfm-x4p8) | Medium | not requested: it needs a host defect to trigger | `0.10.1` | a malformed catalog answer was reported to the client with the host's terms |
| [GHSA-wv7p-j6qh-3hj4](https://github.com/ScriptKittyOS/beam_mcp/security/advisories/GHSA-wv7p-j6qh-3hj4) | Low | [CVE-2026-104634](https://www.cve.org/CVERecord?id=CVE-2026-104634) | `0.10.1` | tool arguments of JSON `true`, `false` and `null` reached dispatch as strings |
| [GHSA-8w6x-6m4v-6mpv](https://github.com/ScriptKittyOS/beam_mcp/security/advisories/GHSA-8w6x-6m4v-6mpv) | High | [CVE-2026-118892](https://www.cve.org/CVERecord?id=CVE-2026-118892) | `1.0.1` | over HTTP/2, a request body sent as many small DATA frames held far more memory than the 1 MiB body cap |
| [GHSA-vxq8-2jq2-2rg3](https://github.com/ScriptKittyOS/beam_mcp/security/advisories/GHSA-vxq8-2jq2-2rg3) | Medium | [CVE-2026-129345](https://www.cve.org/CVERecord?id=CVE-2026-129345) | `1.0.2` | the refusal for unknown argument properties could be thousands of times larger than the request; 1.0.1's bound did not hold for a key of one letter and many combining marks |

CVEs were first requested from GitHub, which cannot assign them for a hex.pm package, and then
from the EEF CNA, for three of the `0.10.1` advisories and `beam_mcp_signer`'s
[GHSA-mqx9-mg7p-vxf3](https://github.com/ScriptKittyOS/beam_mcp_signer/security/advisories/GHSA-mqx9-mg7p-vxf3).
On 2026-10-08 the CNA assigned two and scored them with CVSS (their severities above are its), and
found the other two do not qualify, since neither crosses a security boundary. Its decision is
final for a CVE; the advisories stand as published. The two later advisories were sent to the CNA before
publication, as described above, and published with the IDs it assigned.

## Supported versions

Fixes land on the latest published minor, as a patch release. Earlier minors are not
backported. A patch release changes no line of `docs/public-api.txt`. A security fix can
still change what a request is answered with, since refusing what was served is the fix; the
changelog entry then says who it changes, and `UPGRADING.md` lists those entries for each
patch release that has any.

| version | supported |
|---|---|
| `1.0.x` | yes |
| `0.13.x` | no, superseded |
| `0.12.x` | no, superseded |
| `0.11.x` | no, superseded |
| `0.10.x` | no, superseded |
| `0.9.x` | no, superseded |
| `0.8.x` | no, superseded |
| `0.7.x` | no, superseded |
| `0.6.x` | no, superseded |
| `0.5.x` | no, superseded |
| `0.4.x` | no, superseded |
| `0.3.x` | no, superseded |
| `0.2.x` | no, superseded |
| `0.1.x` | no, superseded |

A host that serves the HTTP transport should be on `Bandit` 1.15 or later: every release
before it carries published advisories (two fixed in 1.13, twelve in 1.14.0, one each in 1.14.1
and 1.15.0), and `0.11.0` requires `~> 1.15`. A host still on `0.10.x` should take `0.10.1`
(`0.10.0` and earlier carry the defects its CHANGELOG entry lists) and raise its own `Bandit`
requirement to `~> 1.15`, which `0.10.1`'s `~> 1.5` admits.

This table names what one deciding maintainer can actually keep. Read it with the acknowledgement
and assessment windows above, which are the commitments that matter more.
