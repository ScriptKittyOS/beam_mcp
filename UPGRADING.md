<!--
SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
SPDX-License-Identifier: Apache-2.0
-->

# Upgrading

From any `0.x` to the next, and to `1.0`. The policy this follows is
`docs/api-stability.md`; the surface it applies to is `docs/public-api.txt`; every break below
has its full entry in `CHANGELOG.md` under the heading the table names: from `0.5.0` on with
a "how to tell whether you are affected" sentence, and from `0.6.0` on under a heading that
says **BREAKING**, which the census requires.

## The rule from `1.0.0`

The package follows semantic versioning: an incompatible change to any line of
`docs/public-api.txt` ships only in a major, after three minors of `@deprecated` warning; a
minor adds and deprecates; a patch fixes. Pin `~> 1.0`.

## From `1.0.2` to `1.1.0`: the OTP 28 floor

Two lines are added to `docs/public-api.txt` (`BeamMCP.Schema.validate/3` and
`BeamMCP.Catalog.validate/2`), none changes, and the pin stays `~> 1.0`. A support floor moves at
a minor (`docs/api-stability.md`, "Support floors"). Each row has its entry in `CHANGELOG.md`
under `1.1.0`.

| who | what changes | what to do |
| --- | --- | --- |
| a host on Erlang/OTP 27, or on Elixir 1.17 or 1.18 before 1.18.4 | `mix.exs` refuses the build: the floor is OTP 28 and Elixir 1.18.4. On OTP 27 a stdio line that is not UTF-8 was served as Latin-1, and a schema's pattern check could not always be stopped | move to OTP 28.5.0.9 or later and Elixir 1.18.4 or later; or pin `~> 1.0.2`, whose page says what OTP 27 does not hold, and which receives no further fixes (`SECURITY.md`) |
| a client that sends more than 16,384 values (each value one, each key one more) to a method other than `tools/call`, or to a tool the catalog does not list; or a `tools/call` carrying more values than its tool's `inputSchema` admits | `-32600` before the body is decoded, with the request's id, where it got the method's answer, `-32601`, or the tool's schema refusal | nothing for an honest client of a host whose tools declare what they take; a host whose tool takes more than its schema says widens the schema (`maxItems`, `maxProperties`) |
| a host that runs a server module above the core serving tools its `:catalog` option does not list | a call to such a tool may carry 16,384 values | list the tool in the catalog the transport is given |
| an HTTP client that sends a POST with no `Content-Type` | `415` / `-32600` before the body is read, where `1.0.2` served it. The TypeScript and Python SDKs, the Inspector and the conformance suite all send `application/json` | send `Content-Type: application/json`; or, for a client you cannot change, pass `allow_missing_content_type: true` to `BeamMCP.Transport.HTTP` |
| a host whose tool schema has a `pattern` that ECMA-262 does not read (an atomic group, a possessive quantifier, `\Q`, inline options such as `(?i)`, `\A`, `\z`, `\h`, `\x{...}`, a POSIX class, a verb, a recursion, `\X`) | `BeamMCP.Server.new/1` refuses the catalog, naming the construct and the character it stands at: the stdio transport does not start, and the HTTP transport answers every request `500` / `-32603` and logs the reason (a host that starts `{BeamMCP.Catalog, catalog: ...}` before it does not come up). A few patterns ECMA-262 reads are refused the same way, where the runtime would read them otherwise (a back-reference into a repeated group or a lookbehind, an unbounded lookbehind, a count above 65,535) | write it as ECMA-262 reads it, which is how a client's validator reads it; or pass `pattern_dialect: :pcre` to `BeamMCP.Server.new/1` (a transport hands it on) to read every pattern as `1.0.2` did |
| a client whose string holds the no-break space, U+2028, U+FEFF or another space ECMA-262 counts, against a pattern such as `^\S+$`; or a carriage return, U+2028 or U+2029 against a `.` | refused, as the client's own validator refuses it, where `1.0.2` admitted it | nothing for an honest client; a host that needs the old reading passes `pattern_dialect: :pcre` |
| a host that calls `BeamMCP.Schema.validate/2` or `BeamMCP.Catalog.validate/1` itself | both read a pattern as ECMA-262 reads it | call `validate/3` or `validate/2` with `pattern_dialect: :pcre` for the old reading |
| a stdio host with a filter or audit proxy in front that reads lines | nothing by default; `legacy_framing: false` is new | pass `legacy_framing: false` to `BeamMCP.Transport.Stdio.run/1`, and the filter sees every request served. The default turns to `false` at 2.0; a host whose client sends `Content-Length` frames passes `true` before then |

A correction to the `1.0.2` table below: its row for a catalog with a tool name that is not an
atom, or two tools with one name, says `BeamMCP.Server.new/1` and both transports refuse it at
startup. The stdio transport does; the HTTP transport did not, and does not: it answers every
request `500` / `-32603`. From `1.1.0` an HTTP host gets the refusal at startup by putting
`{BeamMCP.Catalog, catalog: MyApp.Catalog}` before the server in its supervision tree
(`BeamMCP.Catalog.child_spec/1`).

## From `1.0.1` to `1.0.2`: a patch whose fixes change some answers

No line of `docs/public-api.txt` changes, and the pin stays `~> 1.0`. `1.0.2` is a security
release, and several of its fixes refuse what `1.0.1` served. Each row has its entry in
`CHANGELOG.md` under `1.0.2`, "Fixed", with the measurement.

| who | what changes | what to do |
| --- | --- | --- |
| a client that sends a body with a `Content-Type` other than `application/json`, or with a `Content-Encoding` | `415` over HTTP, before the body is read | send `application/json` (with `charset=utf-8` or none), uncompressed |
| a client whose request `id` is `null`, a boolean, an object, an array, or a number with a fraction or an exponent | `-32600`, nothing runs | send a string or an integer, as MCP requires |
| a client that sends `shutdown`, or `exit` with an `id`, over HTTP | `404`, `-32601` (`exit` without an `id` is a notification and is still `202`) | nothing: HTTP has no session to end |
| a stdio client that sends `exit` or `notifications/initialized` with an `id` | `-32601`: with an `id` it is a request, and there is no such method; the server does not end and the session is not marked initialized (`1.0.1` acted on it and answered nothing) | send both as notifications, without an `id`, as MCP has them |
| a client whose `protocolVersion`, in `initialize` or in `params._meta`, is not a string | `-32602` where it was `-32022`; an `initialize` whose `protocolVersion` is `null` or `false` was served as if none had been given, and is refused | send the revision as a string |
| a client that reads the message of a refused `resources/read` or `prompts/get` | the message is `Resource not found` or `Invalid params: unknown prompt`, and the uri or the name is in `data` alone (it was in the message as well) | read `data.uri` or `data.name` |
| a host whose `:server` module returns no response to a request | its client is answered `-32603` and one line is logged, where the client was left waiting | return a response to every request |
| a host that calls `BeamMCP.JSON.decode/1` and matched `%Jason.DecodeError{}` in its error | the reason is `{:invalid_json, term}`, and `{:number_too_long, 1024}` is new | match `{:error, _}`; the term inside `:invalid_json` stays unspecified |
| a host that matches the error of `BeamMCP.Connectome.Declared.build/1` for a tool named twice | `{:error, {:invalid, :catalog, message}}` where it was `{:error, {:graph, {:duplicate_node, id}}}`; such a catalog no longer starts a server either | name each tool once |
| a stdio host that passes `supported_versions:` without `"2025-11-25"`, and its clients | a request with no `params._meta` is refused, and so is every `initialize` | a client of such a host names the revision in `params._meta` on every request |
| a host whose dispatch returns `{:error, exception}` | the client receives the exception's type, not its message | return the message yourself if a client should read it: `{:error, Exception.message(e)}` |
| a host whose `authorize/1` reads `Mcp-Name` or an `Mcp-Param-*` header | the hook is handed one spelling of the value, the plain one where the value allows it | a rule that compared the plain name now also holds for a client that sent it Base64-encoded; a rule that decoded for itself still works |
| a host with a resource template | `{var}` matches one path segment: not `.` or `..`, and nothing holding a separator, raw or percent-encoded; a control character is refused anywhere | use `{+var}` where a value spans segments; the reader is still handed the uri undecoded |
| a host whose catalog has a tool name that is not an atom, or two tools with one name | `BeamMCP.Server.new/1` and both transports refuse it at startup | fix the catalog: it raised at the first `tools/list`, or enforced the wrong schema |
| a host that reads its log for faults | a fault is one line, at most 4,096 bytes, with the message quoted and escaped and no values from an exit | read the `[:beam_mcp, :dispatch, :exception]` telemetry event for the reason as raised |
| a host that gates on `opts[:mcp].client_capabilities` over stdio | a request carrying `_meta` gets the capabilities it carries, or `nil`, never an earlier `initialize`'s | treat `nil` as none declared |
| a client that changes a `nextCursor` before handing it back (adds padding, decodes and encodes it again) | `-32602`, as for any cursor the server cannot read | hand back the string as it was given; a cursor is opaque |
| a client that sends a number longer than 1,024 characters | `-32600` on both transports | none expected: no MCP field needs one |
| a client that reads the text of a `tools/call` refusal | `unknown properties: a.x, a.y` now reads `unknown properties in a: x, y` | read the structured fields, not the text |
| a host that locks `jason` at `1.4.0` | the requirement is `~> 1.4 and >= 1.4.1` | `mix deps.update jason` |
| a stdio client that uses `Content-Length` framing and sends a frame the reader cannot place | the reading ends, where `1.0.1` read on into the frame's bytes | send well-formed frames, or lines |
| a script that runs `tools/release_signature.exs verify` without `--package` and `--version` | exit 2: both are required | pass both, as `docs/provenance.md` shows; check the exit status, not the text |
| anyone who ran `tools/release_signature.exs statement <tarball>` | exit 2: it needs `--against STATEMENT.txt` | pass the statement whose signatures you checked |
| a clone that ran `tools/install-hooks.sh` before `1.0.2` | `core.hooksPath` still points at the tracked `tools/hooks/`, where a checked-out branch's hook runs; the tracked hooks refuse a commit there and say so | run the installer again: it unsets that and copies the two hooks and the terms script into `.git/hooks` |
| a host with a resource template (more) | `{var}` takes no raw `?` or `#`; a template literal with a `%` that begins no percent-encoded byte is refused at startup; a uri over 8,192 bytes matches no template | use `{+var}` (percent-encoding the `?` or `#` does not help: the row marked third below); write `%25`; list a long uri as a resource of its own |
| a client that sends an `Mcp-*` header on more than one line | `400`, before `authorize/1` | send each once |
| a client that sends an integer `Mcp-Param-*` header as a number in another spelling than the integer's decimal string (`42.0`, `42.00`, `-0`, `0.0`) | `400`, `-32020`, once the body is read; `1.0.1` served these | send the decimal string, as the specification has a client write it |
| a client that sends an `Mcp-*` header whose value is not UTF-8, as sent or once its Base64 form is decoded | `400`, before `authorize/1` and before the body is read, so with no id | send text; the Base64 form is for text a plain header value cannot carry |
| a host whose `authorize/1` reads an `Mcp-Param-*` header whose value is not plain text | the hook reads a value that cannot be plain in its encoded form, however sent | decode the encoded form as before |
| a host whose `pattern` does much more than read its string once | the string is refused, `could not be matched against the required pattern in the work its length allows`, at any length (a string of 256 bytes or less has a bound of its own, and the pattern checks of one call share a second, two microseconds a byte and eight a check) | anchor the pattern, or bound the string with `maxLength`. On OTP 27 a pattern holding a backtracking verb, one that recurses into the whole of itself (`(?R)`) or one that does not compile inside a group has no bound on its time (the 16,384-byte rule and the frame limit below hold there too); write it without, or run OTP 28 |
| a host whose `pattern` holds `\X`, a back-reference (`\1`, `\k<name>`) or a script run (`(*sr:...)`) and whose strings are over 16,384 bytes | the string is refused with the same words, whatever it holds (on OTP 27, for a back-reference only) | bound the string with `maxLength`, or write the pattern without them; none of the three can be stopped on a long string. The three are looked for as characters anywhere in the pattern, so an escaped backslash before a digit (`\\1`) counts |
| a host whose `pattern` repeats a group (`(\w+\s?)*`, `(?:[A-Za-z0-9+/]{4})*`) over a long string | past 65,536 frames the string is refused with `... could not be matched against the required pattern in the memory a check may hold`: a group of one letter after 32,766 repetitions, a group of four after 262 KB, words after 109 KB (measured). `1.0.1` served these, holding up to 545 MB (OTP 28), 592 MB (OTP 29) or 789 MB (OTP 27) for a megabyte | make the group possessive (`(?:[A-Za-z0-9+/]{4})*+`) where nothing after it needs a repetition given back, or use a class (`[ab]*`): neither keeps a frame for each repetition. Or bound the string with `maxLength` |
| a host with a `pattern` in any schema | each check of a string against a pattern runs in a process of its own (two for a string over 256 bytes, and for a string of any length when the pattern holds a backtracking verb, recurses into the whole of itself or does not compile inside a group; one for any other string), where `1.0.1` ran it in the caller: a check of a short string costs 2.3 microseconds where it cost 0.4, and the 349,525 empty strings a body of 1 MiB can hold are checked in 0.8 s (measured, OTP 28). A match the runtime ends (a pattern that recurses or sets a heap limit, on a long string) is refused as not matching and the runtime writes an error to the log itself | nothing for most; a host that counted on a pattern check starting no process (a process limit set close to its load) allows for one or two a check, one check at a time for each request |
| a client that reads the text of an `enum` or `const` refusal | at most 16 entries, each cut at 32 characters, then `and N more` | read the schema from `tools/list` |
| a client that shows the text of a `tools/call` result | one line of JSON, not indented | indent it for display; it parses to the same value |
| a stdio client that sends a line that is not JSON, a line over 1 MiB, a line the decoder refuses (nesting, a repeated key, a long number) or a carriage return inside a line, and goes on | it is answered once (the message ends `; reading stops here`) and nothing after it is served | send one JSON message a line; start the server again after such an answer |
| a stdio client whose last line has no line feed, or whose input ends inside a `Content-Length` body | answered, not served | end every line with a line feed; send whole frames |
| a stdio client that ends the header lines of a `Content-Length` block with a line feed alone | the reading ends | end them with a carriage return and a line feed, as the base protocol does, or send lines |
| a host that reads the stdio server's standard error | when the reading stops (the rows above) one line is written there: `beam_mcp: standard input could not be framed (...)` with the cause's name and none of the input | nothing; the line is new |
| a stdio client on OTP 27 that sends a `Content-Length` frame holding a character from U+0080 to U+00FF (`é`) | the frame is refused and the reading ends: that release cannot tell whether such a character was one byte on the pipe or two, so the frame's length cannot be counted | send lines (the same request on a line is served), or run OTP 28, which counts bytes |
| a host that calls `BeamMCP.Transport.Stdio.run/1` again after it stopped | the first run read standard input to its end before it returned, so the second reads nothing and returns `:ok`; after a stop `run/1` returns when the client closes its end | restart the server process with a fresh standard input |
| a host with a resource template (third) | `{var}` takes no `%23` or `%3F`; in an authority it takes no `:`, `@`, `[` or `]`, raw or encoded; a uri whose percent-escapes do not decode to UTF-8 matches no template | use `{+var}`; write a port or a user as a literal or a variable of its own; list such a uri as a resource of its own |
| a script that pipes `jq '.predicate'` into `tools/release_signature.exs verify` | still works; the page now hands the tool the attested statement itself, with `--attested` | follow `docs/provenance.md`: jq keeps the last of two equal keys and says nothing, and the tool refuses a repeat only in bytes it reads |

## The rule for `0.x` (to `0.13.0`)

Breaks landed at the **minor** position and nowhere else. Pin `~> 0.13.0` (the current minor,
three numbers), not `~> 0.13`: the tighter pin stops at the next minor, which is where the
next documented break can be, so a routine `mix deps.update` never carries you across one.
To move a minor: read the release's rows below and their CHANGELOG entries, apply each "how
to tell" sentence to your host, then raise the pin.

## The breaks so far, one line each

| release | where it breaks | CHANGELOG heading | what to do |
| --- | --- | --- | --- |
| `0.2.0` | the wire, for clients whose `_meta` names `2025-11-25` | "Changed: two fields are REMOVED from results for legacy-declared requests" | results no longer carry `resultType` or `_meta.io.modelcontextprotocol/serverInfo`; a client reading either must stop |
| `0.3.0` | the wire, on `tools/list`, and an addition placed at the minor by policy | "Added: `ttlMs` and `cacheScope` on `tools/list`" and "Added: stateless Streamable HTTP transport" | `tools/list` results carry the `ttlMs`/`cacheScope` fields `2026-07-28` requires; the HTTP transport arrives as an optional dependency pair (`plug`, `bandit`): a stdio-only host changes nothing, an HTTP host supplies the two options that have no defaults |
| `0.4.0` | the host contract | "Changed: BREAKING, and it breaks a host contract rather than the wire" | `BeamMCP.ToolCatalog` is replaced by `BeamMCP.Catalog`, `all/0` by `capabilities/0`; every catalog implementation changes |
| `0.5.0` | the wire, the exported bytes, the host contract | "Changed (BREAKING): the request `_meta` …", "Changed (BREAKING): the sign vocabulary …", and the structs requirement under the "Added: the resources primitive" and "Added: the prompts primitive" entries | a request's `_meta` is read at `params._meta` and refused at the top level; the sign vocabulary renames the one sign the package writes and `schema_version` becomes `2`; a catalog's `resources` and `prompts` lists must hold the package's structs |
| `0.6.0` | the exported bytes | "Changed (BREAKING, the exported bytes): the canonical envelope names its algorithm; `schema_version` 3 …" | a verifier that pins `schema_version: 2` or hashes without reading the algorithm must be updated (`docs/connectome-canonical.md`, "Versions") |
| `0.9.0` | nothing breaks: two additions placed at the minor by policy | "Added: the server seam, `:server` on both transports, a module above the core" and "Added: the scheme beside the signature, `scheme:` and `key_id:` in `signature/3`'s return" | a host that passes no `:server` and reads no `scheme:` changes nothing; a host putting a wrapper above the core passes its module under `:server` (`@behaviour BeamMCP.Server`; HTTP reaches `new/1` and `handle_message/2`, stdio those and `shutdown?/1`); a host matching `signature/3`'s return exactly reads five members now, the two new ones `nil` unless it passed them |
| `0.11.0` | the host contract, the exported bytes | "Changed (BREAKING, the host contract): the request's context reaches dispatch under `:mcp`" and "Changed (BREAKING, the exported bytes): `schema_version` 4 and the `resource_template` node kind" | rename any `:mcp` key in your `dispatch_opts`, and match or fetch the keys your dispatch reads rather than its whole third argument; a verifier that pins `schema_version` `3`, or matches a node's kind exhaustively, accepts `4` and `resource_template` (bytes at `3` still verify, `docs/connectome-canonical.md`, "Versions"); a host serving the HTTP transport resolves `Bandit` `~> 1.15` |

`0.6.0` also restates the OTP floor's reason (OTP 27's trace sessions, which the connectome
tracer now runs in), not a new floor (27 was already the floor), and changes what the tracer
does beside a host's own tracer (`docs/connectome-observed.md`); neither removes, renames or
hides a public entry.

**`0.7.0` has no row: it breaks nothing.** It adds the signer seam, `BeamMCP.Signer` (one
callback, `sign/2`), `BeamMCP.Signer.None` and `BeamMCP.Connectome.Canonical.signature/3`,
under "Added: the signer seam" in the CHANGELOG. A host that does not sign changes nothing;
one that does adds the separate package `beam_mcp_signer` and passes its module and key to
`signature/3`. Raise the pin to `~> 0.7.0` when you take it; `~> 0.6.0` stops before it by the
rule, not because anything moved.

**`0.8.0` has no row either: it is the quiet minor.** No public entry was added, removed,
renamed, hidden or changed in arity (`docs/public-api.txt` is line for line `0.7.0`'s, and the
release step wrote nothing into it), and no wire byte or envelope byte moved. What changed is
instruments (the gate diffs the baseline against `origin/main`; the pull-request summary waits
for running legs) and pages (the Scorecard's measured figures on the governance page). Raise
the pin to `~> 0.8.0`. **A host on `beam_mcp_signer` waits for that package's release that
admits `0.8.0`**: its `0.1.0` requires `beam_mcp ~> 0.7.0` (three numbers, by the same rule as
this page's pin), so `{:beam_mcp, "~> 0.8.0"}` beside `{:beam_mcp_signer, "~> 0.1.0"}` does not
resolve until it does. That is the cost of the three-number pin, paid once per minor, on the
signer's side. *Appended 2026-09-21:* that release exists: `beam_mcp_signer` `0.1.1`
(2026-09-19) requires `~> 0.7`, two numbers, so it resolves beside `~> 0.8.0` and `~> 0.9.0`
alike; the paragraph above is history and the cost it names was paid once.

**`0.9.0` has a row above, and it is not a break.** Two additions at the minor: `:server` on
`BeamMCP.Transport.HTTP` and `BeamMCP.Transport.Stdio.run/1` (default `BeamMCP.Server`, which is
now the behaviour a wrapper implements: `new/1`, `handle_message/2`, and `shutdown?/1` optional),
and `scheme:` and `key_id:` beside the signature `BeamMCP.Connectome.Canonical.signature/3`
returns, copied from the host's options and verified by nothing here; the canonical bytes and
`schema_version` do not move. Raise the pin to `~> 0.9.0`. A host on `beam_mcp_signer` `0.1.1`
(requirement `~> 0.7`) resolves beside `{:beam_mcp, "~> 0.9.0"}` without a signer release.

**`0.10.0` has no row: it is the quiet minor again.** No public entry was added, removed,
renamed, hidden or changed in arity (`docs/public-api.txt` did not move, and the release step
wrote nothing into it), and no wire byte or envelope byte moved. What changed is instruments
and pages: the suite runs in FIPS mode in CI on the validated OpenSSL provider, each release
carries an attested SBOM, `docs/fips.md` reads measurements, and the pages are free of em
dashes, the CHANGELOG's released headings included (the quotations below and above follow them).
Raise the pin to `~> 0.10.0`. `beam_mcp_signer` `0.1.1` and `0.2.0` (requirement `~> 0.7`)
resolve beside it without a signer release.

**`0.10.1` is a security patch, and two behaviours change because the old ones were the
defects.** JSON `true`, `false` and `null` reach `dispatch` as `true`, `false` and `nil` (they
arrived as strings); a host that compared against `"true"` compares against `true`. A tool's
`input_schema` is enforced at every depth, and a keyword outside the README's subset (`oneOf`,
`$ref` and the rest) makes `BeamMCP.Server.new/1` raise at startup, naming the tool and the
keyword, where it had been advertised and ignored. No public entry moved; `~> 0.10.0` admits
the patch. Take `beam_mcp_signer` `0.2.1` beside it.

**`1.0.1` is a security patch.** Take it. It bounds the size of argument-validation refusals,
makes the stdio transport byte-exact on a real pipe, and fixes two HTTP/2 resource issues and a
crash on a struct in a host's result (CHANGELOG, 1.0.1). No public entry moved. A host that
sends or receives non-ASCII text over stdio now gets it unchanged, where it was mangled before.
`~> 1.0` already admits it, so run `mix deps.update beam_mcp`.

**`1.0.0` breaks nothing.** No public entry, wire byte, exported byte, default or host
contract moved; the code under `lib/` is `0.13.0`'s. It uses no `0.x` documented-break
sentence. Raise the pin to `~> 1.0`. `beam_mcp_signer` `1.0.0` resolves beside it; its `0.5.0`
(requirement `~> 0.7`) stops before `1.0.0` and does not.

**`0.13.0` breaks nothing a legitimate catalog uses.** One refusal is added: a schema that
declares a property named `__struct__`, at any depth, is refused when the catalog is validated
at startup, with the reason, before any atom is made (CHANGELOG, "Changed: a declared property
named `__struct__` is refused"). How to tell whether you are affected: search your catalog's
input schemas for a property of that name; a catalog without one changes nothing. No
public entry, wire byte, exported byte or default moved. Raise the pin to `~> 0.13.0`.
`beam_mcp_signer` `0.5.0` (requirement `~> 0.7`) resolves beside it.

**`0.12.0` breaks nothing.** No public entry, wire byte, exported byte or default moved; the
package's code is `0.11.0`'s. Raise the pin to `~> 0.12.0`. `beam_mcp_signer` `0.4.0`
(requirement `~> 0.7`) resolves beside it.

**`0.11.0` breaks two things, and raises a security floor.** Dispatch's third argument is your
`dispatch_opts` followed by one reserved key, `:mcp`, holding the request's `_meta`, the
client's capabilities and the revision it is served under: a host whose `dispatch_opts` has
its own `:mcp`, or whose dispatch matches, compares or closed-validates that argument whole, is
affected (the CHANGELOG entry's how-to-tell sentence lists the shapes). Resource templates are
nodes of the kind `:resource_template`, and the canonical bytes move to `schema_version` `4`; a
graph with no template differs from its `3` bytes in the version alone, and `3` bytes still
verify. The optional `Bandit` requirement is `~> 1.15` (it was `~> 1.5` in `0.10.1`), for the
advisories fixed in 1.13, 1.14 and 1.15; if `mix deps.get` reports a conflict, raise your own.
No public function was added, removed or renamed. Raise the pin to `~> 0.11.0`.
`beam_mcp_signer` `0.3.0` (requirement `~> 0.7`) resolves beside it.

## The road to `1.0.0`, in order

Stated here so nobody infers it from a plan's label or a folder's name:

1. **`0.6.0`**, everything since `0.5.0`, the assessability snapshot. One documented break at
   the minor (the exported bytes).
2. **`0.7.0`**, the signer seam, `BeamMCP.Signer` (a behaviour added to the public
   surface; no authority passes through it), the last intentional addition before `1.0.0`.
   An addition, not a break; `~> 0.6.0` stops at it all the same, by the rule.
   *Superseded 2026-09-21, appended not edited:* it was not the last: `0.9.0` adds the
   `:server` seam and the scheme members, because a consumer's composed system needs the seam
   from this package before `1.0.0` can be an honest freeze; the stand at `0.8.0` ended for
   that reason and no other.
3. **`0.8.0`**, the quiet minor. Documentation, the Scorecard's rows,
   instrument leftovers. No public entry added, removed, renamed or hidden: the "full minor
   release unchanged" the README's `1.0.0` condition requires, measured by
   `docs/public-api.txt` not moving (the gate now diffs it against `origin/main` on every run).
4. **`0.9.0`**: the `:server` seam on both transports and `scheme:`/`key_id:`
   beside the signature. Two additions, no break; four public entries added; the clock the
   README's condition names restarts here.
5. **`0.10.0`**, the quiet minor again: instruments and pages (the suite in FIPS
   mode in CI, an attested SBOM at release, the em-dash sweep), no public entry moved.
6. **`1.0.0`**, after `0.10.0` has stood: the surface frozen as `docs/api-stability.md` says.
   *Superseded 2026-11-29, appended not edited:* `0.10.0` stood, but the freeze-readiness
   work had to land first, so that `1.0.0` freezes this package's own call surface and nothing
   a shared contract or a sibling system may still move; it changed the host contract, so the
   clock restarts at `0.11.0`.
7. **`0.11.0`**: freeze-readiness and a security floor. Two documented breaks
   (the host contract, the exported bytes), the wire's bytes stable across OTP releases, the
   growth table, and `Bandit` `~> 1.15`.
8. **`0.12.0`**, the quiet minor: the "full minor release unchanged" for
   `0.11.0`'s surface, measured by `docs/public-api.txt` not moving. Instruments and pages: the
   patched OTP floors of 2026-11-24, the suite in FIPS mode under two validated OpenSSL FIPS
   providers (3.5.9, which approves ML-DSA, and 3.1.2), the weekly advisory watch, and
   `docs/fips.md` on running where a provider's certificate names no platform of yours.
9. **`1.0.0`**, after `0.12.0` has stood: the surface frozen as `docs/api-stability.md` says.
   *Superseded 2026-11-30, appended not edited:* `0.12.0` stood, and `0.13.0` came before the
   freeze with the public API and the stated threat model unchanged, so the stand holds.
10. **`0.13.0`**: the `__struct__` refusal, an ML-DSA-87 certificate over
   ML-KEM-1024 measured in TLS 1.3 (in CI, and in FIPS mode under provider 3.5.9), a provisional
   CycloneDX cryptographic bill of materials, and "Release trust" in `docs/provenance.md`.
   `docs/public-api.txt` and `docs/threat-model.md` did not move.
11. **`1.0.0`**, after `0.13.0`: the surface frozen as `docs/api-stability.md` says.
   *Shipped 2026-11-30, appended not edited:* `1.0.0` is this release. The surface is
   `0.13.0`'s, frozen, and each release's tarball carries a release signature (ML-DSA-87 and
   ECDSA P-384, `docs/provenance.md`).

## What `1.0` will ask

The `1.0.0` release freezes `docs/public-api.txt` as it stands at that release: from then on
an incompatible change to any line of it ships only in a major, after three minors of
`@deprecated` warning. The README states the condition for cutting it (`1.0.0` follows once
the public API and the stated threat model have each survived a full minor release unchanged)
and nothing here adds to it. The cycle that cuts `1.0.0` itself still reads `0.x` in
`mix.exs`, so it may still use the `0.x` documented-break sentence, as SemVer allows before
the first stable release; that release's row will say so if it does. What a `0.x` consumer
must do to reach `1.0` is, today, nothing beyond the minors above: no entry is deprecated at
the time of writing (`docs/public-api.txt` carries no `deprecated_since` marker), so there is
no removal to prepare for. Each `0.x` release after this page adds its row to the table above
and, if it deprecates an entry, names the replacement here.

*At `1.0.0`, appended not edited:* it asked nothing. No entry carried a `deprecated_since`
marker, no `0.x` documented-break sentence was used, and a host on `~> 0.13.0` moves by raising
the pin to `~> 1.0`.
