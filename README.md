<!--
SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
SPDX-License-Identifier: Apache-2.0
-->

# BeamMCP

[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14774/badge)](https://www.bestpractices.dev/projects/14774)

A Model Context Protocol server core for the BEAM. Protocol handling, two transports (stdio and
a stateless Streamable HTTP `Plug`) and JSON Schema validation, with the tool catalog and the
dispatch function injected by the host.

The package holds no tools, no domain, and no policy. It decides what a well-formed request is
and refuses one that is not; what a tool *does* is the host's business.

```elixir
def deps do
  [{:beam_mcp, "~> 1.0"}]
end
```

**`~> 1.0`.** From `1.0.0` this package follows semantic versioning: the public surface in
`docs/public-api.txt` changes incompatibly only in a major release, after three minors of
`@deprecated` warning; a minor adds and deprecates; a patch fixes. So `~> 1.0` takes every
compatible release and stops before `2.0.0`. Before `1.0.0` the package documented breaks at
the **minor** position, and used that position six times: `0.2.0` removed two
fields from results for legacy-declared requests, `0.3.0` added the HTTP transport and the
`ttlMs`/`cacheScope` fields `2026-07-28` requires on `tools/list`, `0.4.0` replaced the
catalog behaviour a host implements (`BeamMCP.ToolCatalog` by `BeamMCP.Catalog`), a break in
the host contract rather than on the wire, and `0.5.0` reads a request's `_meta` at
`params._meta` and refuses it at the top level (on the wire), renames the one sign the package
writes and moves `schema_version` to `2` (in the exported bytes), and requires a catalog's
`resources` and `prompts` lists to hold the package's structs (the host contract), and `0.6.0`
names the canonical envelope's algorithm in its bytes and moves `schema_version` to `3` (in the
exported bytes), and `0.11.0` hands dispatch the request's context under a reserved `:mcp` key
(the host contract) and makes resource templates nodes, moving `schema_version` to `4` (the
exported bytes), each with a how-to-tell sentence in the changelog (`0.7.0` is an addition at
the minor, the signer seam; `0.8.0` a quiet minor in which no public entry moved; `0.9.0` two
additions at the minor, the `:server` seam and the scheme beside the signature; `0.10.0` a
quiet minor again; `0.12.0` a quiet minor again; `0.13.0` one refusal no legitimate catalog meets, a
property named `__struct__`; none a break). `1.0.0` moved nothing: its public
surface, wire, exported bytes and host contract are `0.13.0`'s. What the pin buys is written
down: [`docs/api-stability.md`](docs/api-stability.md) says what is public (what ex_doc lists,
`docs/public-api.txt` line by line), how a deprecation runs (three steps, three minors), and
what a break must say; a census holds the surface to that record.
[`UPGRADING.md`](UPGRADING.md) lists every break so far, one line each.

**From `0.6.0`, the tarball is attested, and the attestation binds to the checksum hex.pm
shows.** On a release tag, CI builds the tarball with `tools/release_tarball.sh`, the
one way that gives the same bytes on every machine (`mix hex.build` on a working tree carries
that machine's file modes and directory order), attests its SHA-256 with GitHub's
build-provenance attestation, and verifies the attestation against the bytes hex.pm serves. A
release verifies when it was published with the same script; `gh attestation verify
beam_mcp-<version>.tar --repo ScriptKittyOS/beam_mcp` checks it. `0.5.0` and earlier carry no
attestation ([`docs/provenance.md`](docs/provenance.md)).

**From `1.0.0`, each tarball also carries a release signature** made with the project's own
keys: ML-DSA-87 (FIPS 204) and ECDSA P-384 (FIPS 186-5), held in AWS KMS. It is a post-quantum
check that doesn't depend on hex.pm's registry key or on Sigstore.
`tools/release_signature.exs verify beam_mcp-<version>.tar signature.json --package beam_mcp
--version <version>` checks it under the public keys in `release-keys/`
([`docs/provenance.md`](docs/provenance.md), "The release signature"). Every release is preceded
by a security pass over the checklist in [`docs/security-review.md`](docs/security-review.md).

## Two contracts

Injection without a specification is a claim with nothing behind it, so both are declared.

**`BeamMCP.Catalog`**: the host names what it offers.

`capabilities/0` returns a map with three required keys. `tools` holds `BeamMCP.ToolSpec`
structs; `resources` holds `BeamMCP.ResourceSpec` and `BeamMCP.ResourceTemplateSpec` structs
(one list, two kinds, no `uri` or `uri_template` twice), and a catalog that lists either
also exports `read_resource/1`;
`prompts` holds `BeamMCP.PromptSpec` structs, each with its `BeamMCP.PromptArgument` list,
and a catalog that lists a prompt exports `get_prompt/2`.
**An absent key is a malformed catalog, not an empty one**, and `BeamMCP.Server.new/1`
refuses it at startup rather than at the first request, as it refuses a `resources` or
`prompts` entry that is not its struct, a repeated key, and a listed resource, template or
prompt with no reader.

```elixir
defmodule MyApp.Catalog do
  @behaviour BeamMCP.Catalog

  @impl true
  def capabilities do
    %{
      resources: [
        %BeamMCP.ResourceSpec{uri: "weather://places", name: "places", mime_type: "text/plain"},
        %BeamMCP.ResourceTemplateSpec{uri_template: "weather://place/{name}", name: "place"}
      ],
      prompts: [
        %BeamMCP.PromptSpec{
          name: "forecast",
          description: "Ask for a forecast.",
          arguments: [%BeamMCP.PromptArgument{name: "place", required: true}]
        }
      ],
      tools: [
      %BeamMCP.ToolSpec{
        name: :get_weather,
        command_class: :observe,
        mode: :read_only,
        description: "Read the current weather for a place.",
        input_schema: %{
          "type" => "object",
          "properties" => %{"place" => %{"type" => "string"}},
          "required" => ["place"],
          "additionalProperties" => false
        }
      }
        ]
    }
  end

  @impl true
  def read_resource("weather://places"), do: {:ok, [%{uri: "weather://places", text: "Oslo\nLima"}]}
  def read_resource("weather://place/" <> name), do: {:ok, [%{uri: "weather://place/#{name}", text: "12°C"}]}

  @impl true
  def get_prompt("forecast", %{place: place}),
    do: {:ok, %{messages: [%{role: :user, text: "What is the forecast for #{place}?"}]}}
end
```

**Resources are advertised and read from one reader.** `resources/list` and
`resources/templates/list` serve what `capabilities/0` names, sorted by `uri` and
`uriTemplate`; `resources/read` accepts a uri only when that same list names it or a listed
template matches it (RFC 6570 `{var}` for one non-empty segment, `{+var}` across segments;
nothing more is claimed, and a template with any other expression, or a bare brace, is
refused at startup) and refuses any other as not found before the reader runs (`-32602`
with the uri as data under `2026-07-28`, `-32002` under `2025-11-25`, the code each revision
names for it), so what is advertised and what is readable cannot drift. **The uri reaches
`read_resource/1` as the client sent it, not percent-decoded and not normalised.** So a
`{var}` is one segment whichever way it is read: it does not match `/` or `\`, `%2F` or
`%5C`, a `?` or `#` raw or encoded, or a dot segment (`.`, `..`, with `%2E` read as the
dot); in an authority it takes nothing that divides one (`:`, `@`, `[`, `]`); and no template
matches a uri holding a control character or the encoding of one, or percent-escapes that do
not decode to UTF-8. Under `{+var}` separators and `..`
are matched, because reserved expansion carries them, and what a path may be is the
reader's to decide; so is anything a file system does with a name. The read is the
catalog's `read_resource/1`: `{:ok, contents}` with `text` as a string or `blob` as raw bytes
(base64 on the wire), or `{:error, reason}`, carried to the client as the same not-found code
with the reason as data. Both lists are
paginated by one opaque cursor (`BeamMCP.Cursor`, keyed on the item rather than an offset, so
a list that changes between pages never skips an item that was there before); the page size
is `BeamMCP.Server.new/1`'s `page_size:` (default 50), and a cursor from another list is
refused by name. `ttlMs` and `cacheScope` on the three results are `resources_ttl_ms:` and
`resources_cache_scope:`, defaulting to `0` and `"private"` for the reasons the tools pair
does. The server sends no notifications: `resources` is advertised with `listChanged: false`
and `subscribe: false`.

**Prompts take the tools' own validation path.** `prompts/list` serves what `capabilities/0`
names, sorted by name and paginated by the same cursor; `prompts/get` renders only a prompt
the list names (an unknown name is `-32602` with the name as data, before the reader runs),
and its arguments are validated by the tools validator over a JSON Schema derived from the
declared argument list (`BeamMCP.PromptSpec.argument_schema/1`: one `string` property per
argument, `required` from the flags, nothing undeclared admitted), then handed to
`get_prompt/2` keyed by the declared names, as a tool's arguments reach its dispatch. One
validator, one normaliser, two callers; a caller's argument name becomes an atom on neither
path, measured over 10,000 distinct keys. The reader answers `{:ok, %{messages: [%{role:
:user | :assistant, text: ...}], description: ...}}` (text content only, as for tools) or
`{:error, reason}`, carried as `-32602` with the reason as data. `prompts/list` carries
`prompts_ttl_ms:` / `prompts_cache_scope:` (defaults `0` / `"private"`); `prompts/get` is
not cacheable and carries neither. `prompts` is advertised with `listChanged: false`;
`completion/complete` belongs to the separate `completions` capability, which this package
does not advertise.

**The dispatch callback**: the host does the work.

```elixir
@type dispatch :: (atom(), map(), keyword() -> {:ok, term()} | {:error, term()})
```

The third argument is the host's own `dispatch_opts` plus one reserved key, `:mcp`: the
request's context, `%{meta: ..., client_capabilities: ..., protocol_version: ...}`, where
`meta` is the request's `params._meta` exactly as the client sent it. Fields added later join
that map, so match the keys you read.

## Running it

```elixir
BeamMCP.Transport.Stdio.run(
  catalog: MyApp.Catalog,
  dispatch: &MyApp.Dispatch.call/3,
  server_name: "my-app"
)
```

`:catalog` is required. `:dispatch` is required for `tools/call`. `:server_name` defaults
to `beam_mcp`, and a host that wants its own name in `initialize` says so.

### The OTP floor

This package requires **Erlang/OTP 28 or newer** and **Elixir 1.18.4 or newer** (1.18.4 is the
oldest Elixir with a build for OTP 28, so the two minimums are one coherent pair), the OTP half
enforced at compile time:
`mix.exs` reads `:erlang.system_info(:otp_release)` at `project/0` and a below-floor build fails
with a message that names the floor and why, rather than compiling and failing later in a way
that looks like a defect here. The reason, so the floor is not lowered by the next person who
finds it inconvenient: on OTP 27, standard input read in line mode is not byte-exact, so the
stdio transport cannot refuse a line that is not UTF-8, and the regular-expression library
(PCRE 8) can stop counting a match's work, so a schema's `pattern` check cannot be stopped.
OTP 28 (PCRE2) has neither fault. The connectome tracer's need is older and lower: the
trace sessions OTP 27.0 added (`:trace.session_create/3`, `docs/connectome-observed.md`). OTP 28 is
the oldest release this project *supports*: the lowest leg the CI matrix runs the suite on, so
that support is a measurement and not a hope. The suite runs on OTP 28 and 29 in CI (the floor
pair exactly, the pinned line and the newest pair the compatibility table lists; `mix format`
is measured on the pinned line only, the formatter being one program) and on 28 on the
maintainers' machines; releases older than 28 are neither tested nor supported. A host on
OTP 27 can stay on `~> 1.0.2`, whose page says what OTP 27 does not hold; it receives no
further fixes (`SECURITY.md`).

## One schema, one source

A tool's schema lives on its `BeamMCP.ToolSpec`. `tools/list` advertises **that** schema and
`tools/call` enforces **that** schema, so the contract a client is shown and the contract it is
held to cannot drift apart. Argument keys are derived from the schema's `properties` and reach
`dispatch` as **atoms**: a tool declaring `"place"` is dispatched `%{place: "Oslo"}`, not
`%{"place" => "Oslo"}`. Values are passed through unchanged (JSON `true`, `false` and `null`
arrive as `true`, `false` and `nil`), because turning a string into a domain term is the host's
job and a generic layer that guesses has acquired someone else's domain.

A `BeamMCP.ToolSpec` that omits `input_schema` is a tool with no arguments: it advertises an open
empty object, so `tools/call` refuses nothing and dispatch is handed `%{}` whatever the client
sent.

Dispatch's arguments are the declared properties only: a property outside `properties` is held to
`additionalProperties` (refused when it is `false`, checked when it is a schema) and is not
passed on.

Validation is a deliberately small subset of JSON Schema, enforced at every depth: `type`,
`enum`, `const`, `properties`, `required`, `additionalProperties`, `items`, the size bounds
(`minProperties`, `maxProperties`, `minItems`, `maxItems`, `uniqueItems`, `minLength`,
`maxLength`), `pattern`, and the numeric bounds (`minimum`, `maximum`, `exclusiveMinimum`,
`exclusiveMaximum`). Annotations (`title`, `description`, `default`, `examples`, `format` and
the like, and any `x-` key) are allowed and not enforced. Any other keyword (`oneOf`, `$ref`,
`if` and the rest) is refused when the catalog is loaded, naming the tool and the keyword: a
server that advertised a keyword it did not enforce would hold the client to less than it
showed. It refuses rather than guesses, and it is not a general validator.

## Transports

**stdio**: `BeamMCP.Transport.Stdio.run/1`, newline-delimited JSON-RPC over a pipe. Standard
output is the protocol's: the transport writes nothing else there, and reports a host fault on
standard error, as one line of at most 4,096 bytes: the exception's type and the message it
holds, escaped and cut, or the shape of an exit's term, never the values a call was made with
(both transports; the [threat model](docs/threat-model.md) has the rule). A host running
stdio must keep its own output off standard output too, which for Elixir's `Logger` means its
console handler writing to standard error
(`config :logger, :default_handler, config: [type: :standard_error]`).
The reader places every byte of its input or stops: a line that is not JSON, or a
`Content-Length` frame it cannot place, is answered once and nothing after it is served (the
module's documentation lists what ends the reading).
By default it also reads the older `Content-Length` framing, which no MCP revision has: a
filter or audit proxy in front must then frame both ways, or it does not see a request sent
in a frame. `legacy_framing: false` turns that mode off: every message is a line, a line that
is not a message is answered and the next one read, and a filter written for lines sees every
request served. The default turns to `false` at 2.0.
The stdio process serves one client, and that client decides how long: `shutdown` or `exit`
ends the loop, and the client chooses the revision it is served under (narrow it with
`supported_versions:`).

**HTTP**: `BeamMCP.Transport.HTTP`, a `Plug` serving the `2026-07-28` stateless model at one
endpoint: no sessions, no `Mcp-Session-Id`, no SSE resumability. `plug` and `bandit` are optional
dependencies; a stdio-only host does not pull them in.

**Both transports take `:server`, a module above the core.** Default `BeamMCP.Server`; the
transports call `new/1` and `handle_message/2` through it (stdio `shutdown?/1` too, since its
loop must know when it ends) and never by name, so a host can put a wrapper above the core: one
that answers a method itself and hands the rest to `BeamMCP.Server`, or holds the state of a
multi-round-trip request the core will never hold. Pass nothing and nothing changes. The
callbacks are declared on `BeamMCP.Server`, so a wrapper writes `@behaviour BeamMCP.Server`;
the transport checks the exports at init, not the declaration, and raises naming them. The seam
carries no state and decides no authority: what the wrapper does is the wrapper's business,
with one exception: a wrapper that returns no response to a request (a message with an id and
a method) is answered for by the transport, `-32603`, and the fault is logged.

Three things a wrapper's author needs to know. **A fault loses the state it changed.** On
stdio, when `handle_message/2` raises, the transport answers `-32603` and goes on with the
state from before that message; a wrapper that counts, or records a round trip, and then
calls a core whose dispatch raises has lost that change unless it catches the fault itself.
(Over HTTP every request has a state of its own.) **The core's checks are the core's.** A
message a wrapper answers without handing it to `BeamMCP.Server` has passed only what the
wrapper checks: the core refuses a message with no `jsonrpc` member or a top-level `_meta`,
and a wrapper that answers one has answered it. **Two things never reach it:** a batch, and a
message whose `id` is not a string or an integer; both transports refuse those first.

**If you add `plug` to a host that already has this package compiled, run
`mix deps.compile beam_mcp --force`.** The module is guarded by `Code.ensure_loaded?(Plug)`,
which is evaluated once at compile time and is not a tracked compile-time dependency, so adding
the dependency afterwards does not rebuild this package: `mix compile` reports success and
`BeamMCP.Transport.HTTP` does not exist. Changing this package's version rebuilds it and needs
no such step.

```elixir
Bandit.child_spec(
  plug: {BeamMCP.Transport.HTTP,
         catalog: MyApp.Catalog,
         dispatch: &MyApp.Dispatch.call/3,
         authorize: &MyApp.Auth.check/1,
         allowed_origins: ["https://app.example.com"]},
  port: 4000,
  ip: {127, 0, 0, 1}
)
```

Or mounted inside an existing router, where `forward` matches on a path prefix and the Plug
serves everything under it:

```elixir
defmodule MyApp.Router do
  use Plug.Router
  plug :match
  plug :dispatch

  forward "/mcp",
    to: BeamMCP.Transport.HTTP,
    init_opts: [
      catalog: MyApp.Catalog,
      dispatch: &MyApp.Dispatch.call/3,
      authorize: &MyApp.Auth.check/1,
      allowed_origins: ["https://app.example.com"]
    ]

  match _, do: send_resp(conn, 404, "")
end
```

**The catalog is checked at startup only if you ask.** The Plug's initialisation checks that
the catalog module exports `capabilities/0` and does not call it, because under `forward` (and
any `Plug.Builder` pipeline) it runs at your compile time. A catalog `BeamMCP.Server.new/1`
refuses, such as a tool whose `pattern` ECMA-262 does not read or two tools with one name, is
then answered `500` on every request. To refuse it when your application starts instead, put
the check before the server in your supervision tree:

```elixir
children = [
  {BeamMCP.Catalog, catalog: MyApp.Catalog},
  {Bandit, plug: {BeamMCP.Transport.HTTP, catalog: MyApp.Catalog, ...}, port: 4000}
]
```

It keeps no process. A catalog it refuses stops the start, with the reason. Pass it the same
`pattern_dialect:` you pass the transport.

**`authorize` and `allowed_origins` are required and have no defaults.** Omit either and the Plug
raises when it is initialised: at start, not on the first request.

That is deliberate. This package cannot decide who may call your tools: it has no view of your
identity model, and deciding for you would be claiming something it cannot keep. But serving
`tools/call` to anyone who can reach the port is a confused-deputy surface, and a README sentence
telling you to authenticate is documentation rather than a control. **A required argument with no
default is a contract, because you cannot start without answering it.** To accept every caller,
say so: `authorize: fn _conn -> :ok end`.

**`authorize/1` must not read the request body.** It runs before this Plug reads it, and
`Plug.Conn.read_body/2` can be called once: a host that consumes the body in `authorize/1`
leaves the transport nothing to parse, and the request fails as a parse error rather than as
whatever the host meant. Authorize on the `Plug.Conn` (headers, peer, assigns set by an earlier
plug), and if a decision genuinely needs the payload, make it in `dispatch/3`, which is handed
the decoded arguments.

Said plainly, because it is a real limitation and not a preference: **body-signature
authentication is not possible in `authorize/1`.** The callback runs before the body is read and
returns `:ok | {:error, reason}`, with no way to hand back the `conn` it read from. A host that
reads the body there does not get an error: a small request appears to work because the body is
already in the adapter's buffer, and a larger one hangs until `read_timeout:` lapses and then
returns `408` with the connection dead. Measured: 119 bytes `200`, 16 KiB and 200 KiB both `408`
after 15.0 s. Today the workarounds are a plug in front of this one that reads the body and re-supplies it,
or deciding in `dispatch/3`.

### `authorize_body/2`, the optional post-read hook

That design question is settled, and not by changing `authorize/1`. **`authorize/1` keeps its
position before the body read**, because that is what refuses an unauthenticated caller without
buffering megabytes on their behalf. A second, **optional** hook sits beside it:

```elixir
authorize_body: fn conn, body -> MyApp.Auth.verify_signature(conn, body) end
```

**`:authorize_body` is called after the body is read and before it is decoded, and the second
argument is the request body exactly as received.** Not a re-encoding of it: a signature covers
bytes, so a hook handed `Jason.encode!(Jason.decode!(body))` would reject every correct signature
while looking like a fault in the host's cryptography.

It is optional: absent, it is skipped and nothing changes. Present, it must be a 2-arity
function or the Plug raises at `init/1`, so a wrong arity is a startup failure rather than a
per-request one.

A refusal is opaque: **the reason goes to the log, never to the caller**, exactly as with
`authorize/1`, so a client cannot tell "no signature" from "bad signature". A refusal here
answers `403`; a hook that raises answers `500` and tells the caller nothing.

**A post-read refusal does not close the connection.** The pre-read refusals do, because the body
is still on the wire and the adapter would drain it; by the time this hook runs the body is read,
the connection is clean, and an ordinary response is possible.

**This Plug performs no cryptography.** The hook is named `:authorize_body` rather than
`:verify_signature` because verifying is the host's work; making it possible is this module's.

### Resources this Plug bounds, and the ones it does not

`@max_body_bytes` caps a single body at 1 MiB. Three things that is **not**:

- It is not an aggregate bound. Each in-flight request at the cap costs about 1.05 MiB while
  its body is being read, measured linear with no plateau to 8,000 concurrent (+8.16 GiB RSS).
  Decoding it costs more, for the tens of milliseconds a decode takes: a 1 MiB body made of the
  shortest values (262,143 one-byte strings) needs a heap of 49 MiB to decode and leaves a
  value of about 10 MiB for as long as the handler runs, while a body that is one long string
  adds almost nothing (measured on OTP 28 and 29, shape by shape in the threat model). So a
  request is held to a count of values before it is decoded: 16,384, and for a `tools/call`
  that many plus what the tool's `inputSchema` admits in its arguments (`maxItems` times
  `items`; the declared properties under `additionalProperties: false`; `maxProperties` times
  the largest property). Each value is one, each key one more. A body past its count is
  refused with -32600 before anything is built. The heap a decode needs, by count and at the
  cap (OTP 28 and 29):

  | the body | heap to decode |
  | --- | --- |
  | 16,384 values | 2 to 4 MiB |
  | 65,536 values | 5 to 9 MiB |
  | 131,072 values | 14 to 18 MiB |
  | 1 MiB of empty objects (349,524) | 22 MiB |
  | 1 MiB of single digits (524,287) | 28 MiB |
  | 1 MiB of short floats (262,143) or of `{"k":0}` (131,071) | 41 MiB |
  | 1 MiB of one-byte strings (262,143) | 49 MiB |
  | 1 MiB that is one string | under 2 MiB |

  A tool whose schema bounds nothing admits what the cap does, which is how a tool that takes
  a vector or a table is still served. Size a host by the largest count its tools admit, or by
  the decoded figure for a tool that bounds nothing. The concurrent-request ceiling is
  your HTTP server's. For `Bandit`/`ThousandIsland` the number of *connections* is
  `num_acceptors * num_connections`, defaulting to 100 × 16,384 = **1,638,400**, and over
  HTTP/1 a connection carries one request at a time. HTTP/2 is on by default on the same
  port, and there a connection carries up to `max_concurrent_streams` requests at once (500
  by default in `Bandit` 1.15), each in a process of its own, with one more process from this
  Plug for each stream that owes a body. Measured: one connection with 200 streams owing a
  body added 403 processes and 3,139 KiB of process memory. So the ceiling on requests in
  flight is connections times streams, not connections. Setting it (the two numbers above,
  `max_concurrent_streams`, or HTTP/2 off) is the host's capacity decision, and a number this
  package picked for you would be one it cannot keep.
- It is not a ceiling on bytes read. From 1.1.0 a body whose `content-length` is over the cap
  is refused `413` before any of it is read, on both protocols, after every other check
  (measured on `Bandit` 1.15.0: nothing read, over HTTP/1 and over HTTP/2 under windows of
  65,535, 2 MiB and 16 MiB, where 1.0.2 read up to the window). Over HTTP/1 every body declares
  its length (`transfer-encoding` is refused `411`), so that is every body over the cap; the
  read itself stops at the cap, and before 1.1.0 a declared 32 MiB body was refused after
  `read_body/2` returned a partial of exactly **1,048,576 bytes**,
  constant across six socket-buffer settings and four runs. Over HTTP/2 a body may declare no length, or a false
  one, and then the read is the cap plus the piece that crosses it, and a piece is whatever the
  adapter had queued for the stream, merged into one: it is not one frame. Measured on
  `Bandit` 1.15.0 with its default settings, the read went up to 425,984 bytes past the cap
  (100 runs, five ways of sending). What the adapter queues for a stream is bounded by the
  stream's receive window, which it refills to 1 MiB, or to `initial_window_size` if you set
  that higher: under a 16 MiB window one read took 14,680,064 bytes past the cap before the
  `413`. Until 1.0.2 this page said "at most 16 KiB", which was the frame size and not what
  was measured. A host that raises the window raises what one stream that declares no length,
  or a false one, can make the server hold. A refusal before the read closes the connection, as
  every such refusal does, so an HTTP/1 client that sends its whole body at once may find the
  connection closed before it reads the `413` (measured, 20 runs each on `Bandit` 1.15.0: a
  2 MiB body 12 times, where 1.0.2 answered it every time; a 16 MiB body 13 times, 14 on 1.0.2;
  a `415` for comparison 8 times, 11 on 1.0.2). A client that waits before sending its body is
  answered `413` at once, where 1.0.2 waited for it until `:read_timeout` and answered `408`. How much the
  **client** got onto the wire by then is a different quantity and not a property of this
  package: the same 24 measurements put it between 1.125 MiB and 7.438 MiB, varying run to run
  at one fixed buffer size, so there is no number to design against there, only the
  server-side constant above.
- It is a time bound, and the bound is yours: `read_timeout:` (default 15,000 ms, a chosen
  number with its reasoning beside the constant) is one whole-body deadline, this package's own:
  the body is read in pieces against one clock, each read given what remains, so a drip client
  is answered `408` when it lapses, however many bytes arrived and however the adapter splits
  the reads (the adapter's own `:read_timeout` is a per-read clock: a cap-sized body is two
  adapter reads and got two deadlines, 1,909 ms for 1,000; over HTTP/2, which `Bandit` serves on
  the same listener, its reader gathers DATA frames on a per-frame clock and a
  one-byte-per-frame drip of a valid call was served after 20 s under a 300 ms deadline; both
  measured by review lanes, 2026-09-16, and both closed: over HTTP/2 the reader is asked for
  less than one frame, so every DATA frame, an empty one included, returns to this clock).
  Measured through a real `Bandit` listener: `408` at 300, 301, 327 ms for a 300 ms deadline
  and 1,500, 1,500, 1,501 ms for 1,500 ms; over HTTP/2 a twenty-frame drip answered at the
  deadline. A control frame does not hold the read: on `Bandit` 1.15, this package's floor, a
  stream fed WINDOW_UPDATE, PING, SETTINGS or PRIORITY frames while its body is owed is answered
  `408` at the deadline (measured 2026-11-29, 301 to 329 ms for 300), and a HEADERS without
  END_STREAM is reset as a malformed request, an error this transport hands back to the adapter
  rather than answering it. Before `Bandit` 1.14 a WINDOW_UPDATE re-armed the adapter's own wait
  and held a stream past the deadline, the residue the threat model's row recorded; a test per
  frame kind now pins the bound. `connection_timeout:` (default twice `read_timeout`) closes a
  connection whose body read is still waiting at that deadline, with nothing else on it still
  within its own, using a `GOAWAY` the client can read: the backstop against an adapter that
  holds a read again, and a bound you can set below `read_timeout`. Its cost is per connection
  (the client's other streams still open on it end with the `GOAWAY`; a host multiplexing long
  streams raises `connection_timeout`). Behind a proxy that carries several clients on one
  HTTP/2 connection, "the client's other streams" are other clients' requests.
  The `408` is this package's refusal: the JSON-RPC error object
  every refusal carries, with `connection: close` over HTTP/1.1 as for every refusal issued
  before the body is read (over HTTP/2 the stream ends with the response; the header would be a
  malformed one there, and a client answered with it saw a stream reset in place of the refusal;
  measured, and closed for every pre-body refusal). Nothing is written to the host's log for a
  `408`: the adapter's own error-level line at its read timeout no longer fires, since the
  deadline is this package's. A body must declare its length: `transfer-encoding: chunked` is
  refused with `411` before the body is read, because the adapter reads a chunked body chunk by
  chunk on a per-chunk clock and a client sending one byte per chunk was served after 43 s under
  a 15 s deadline (a review lane, 2026-09-16); an MCP request is one complete JSON message
  under the cap, and a chunked body defeats every whole-body bound; no MCP client this package
  has been run against sends one. For two releases this package passed no deadline at all, and
  the value in force was `Bandit`'s default for such a call, which the README called "inherited
  from the server"; it was neither a server option nor a choice.
- It does not bound **headers**. `@max_body_bytes` is a body limit; the number and size of
  request headers are your HTTP server's settings, as the read timeout was until it became
  `read_timeout:`.
- It bounds **nesting** separately. A body under the cap can still nest half its bytes deep,
  and decoding one that did cost a 38 MiB heap for one request (measured); so every body, on
  both transports, is refused by name past 64 levels of nesting before the decoder runs
  (`-32600`, `400`). That removes the one shape; what a flat body costs to decode is the
  figure above.

Every vector on the wire (refused, bounded, or delegated to your HTTP server), with the
test that enforces each, is [`docs/threat-model.md`](docs/threat-model.md). Mount this Plug
ahead of `Plug.Parsers` or exclude its path: behind the parsers the body is already consumed
and every request is a parse error.

**The body is JSON, and a request that says otherwise is refused.** A `Content-Type` that is
not `application/json` (alone or with `charset=utf-8`) and any `Content-Encoding` but
`identity` are answered `415` before the body is read and before `authorize/1` is asked, so
what a proxy in front inspects as JSON is what this Plug serves as JSON. From 1.1.0 a request
with no `Content-Type` is answered `415` too: the specification does not ask a client to send
one, but every client checked sends `application/json` (the TypeScript and Python SDKs, the
Inspector, the conformance suite). For a client that omits it, `allow_missing_content_type:
true` serves the request as 1.0.x did; a filter in front that inspects only bodies labelled
JSON then does not inspect it.

**A refusal issued before the body is read ends the connection, and says so.** The `Origin`
`403`, the `405`, `authorize/1`'s refusals and the body-cap `413` are all issued before this
Plug has read the request body, so each carries `connection: close`. Without it your server reads
that body anyway, on behalf of a caller this Plug has already refused (`Bandit` drains up to
8 MB, waiting up to its read timeout to do it), and past that it gives up and drops the
connection with nothing said to the client. A refusal issued *after* the body has been read
keeps the connection, because by then there is nothing left to drain. What this does not do is
get a pipelined second request answered: it cannot, and declining to read a refused caller's
body is the point.

`allowed_origins` is separate because the specification makes validating `Origin` a MUST, to
prevent DNS rebinding; which origins are legitimate is yours to say. `:any` is available and must
be chosen deliberately. The specification also says a locally-running server **SHOULD** bind to
localhost rather than all interfaces; that is your `Bandit` option, above, and this package
cannot enforce it for you.

**What the header requirement does and does not close.** The transport requires an
`MCP-Protocol-Version` header on every POST and requires it to match the body, so a request that
establishes no **protocol era** is malformed and refused; that part of the stdio caveat below
does not apply here.

It does not close the **lifecycle**. `tools/call` over HTTP runs without `initialize` having been
seen, because `2026-07-28` has no `initialize` and every request stands alone. That is the
revision's design rather than a gap, but an earlier draft of this section said "a request with no
era established is malformed and refused" in a way that read as covering both, and a reviewer was
right that it claimed more than the code supports. Who may call is `authorize/1`'s question, and
it is yours.

**Over HTTP/2 your code can be stopped at any instant, and `authorize/1` runs for requests
already abandoned.** Each stream runs in a process of its own. When its connection ends under
it (the client goes away, the adapter's limit on resets is passed, this Plug's connection
deadline closes it, or the connection has been silent for `ThousandIsland`'s `read_timeout`,
60 seconds by default), that process is killed, and code in `authorize/1`, `authorize_body/2`
or a tool stops where it is: an `after` block does not run. Measured with a 1 second
connection `read_timeout`: a hook written `try ... after` sent its first message and neither
its last nor the one in `after`. So what must be released is held by a process that monitors
the caller, not by `after`; and a tool that runs longer than the connection's idle timeout
while its client says nothing is ended mid-call. A stream the client reset straight after its
headers still reaches `authorize/1` (measured: 50 of 50, the reset already in the process's
mailbox), so a hook that calls a database pays for each; `Bandit` bounds resets at 500 per 10
seconds per connection. Keep the hook cheap.

## What of `2026-07-28` this transport implements

Stated as a list rather than left to be inferred, because a transport that advertises a feature
and does not enforce it is worse than one that never advertised it.

**Implemented.** One POST endpoint; `MCP-Protocol-Version` required and matched against the
body's `params._meta`; `Mcp-Method`, `Mcp-Name` and `Mcp-Param-{Name}` required where the revision
requires them and validated against the corresponding body values; `=?base64?…?=` header values
decoded before comparison, and handed to the host's hooks in one spelling (plain when the value
can be a plain header value, encoded when it cannot), so a rule a hook writes on a tool's name
holds whichever way the client spelled it; `Origin` validated against a host-supplied allow list; a body size
bound; `405` on non-POST; `404` for an unimplemented method and `200` with a JSON-RPC error for
an unknown tool. Every header is checked in **all** of its values, not the first: a duplicated
header is the smuggling primitive the specification's validation MUST exists to prevent.

**A hop in front that decides on `Mcp-Name` or `Mcp-Param-{Name}` must decode them.** The
specification lets a client send either header as `=?base64?…?=` and requires "servers and
intermediaries that need to inspect these values" to decode. This package decodes before it
compares and before it calls your hooks. It cannot do that for a gateway, a WAF or a proxy
standing in front: one that allows or denies a tool by the raw header string reads
`=?base64?d2lwZQ==?=` for the tool this server runs as `wipe`. An integer parameter has
one spelling once decoded: the integer's decimal string, and no other, so
`Mcp-Param-MaxRows: 42.0` is refused, `400`, once the body is read (`1.0.1` served it as the
body's `42`; the specification advises a server to compare the two as numbers, and this one
does not, so that a hook and a hop that decodes read one string for every request served).
The encoded form is still decoded first, for an integer as for any value:
`=?base64?NDI=?=` is served as `42`, and a hop that reads the raw header must decode it. And each `Mcp-*` header is one line of UTF-8: a request that sends
one twice, or one whose value is not UTF-8 as sent or once its encoded form is decoded, is
refused, `400`, before either hook runs, so
`Plug.Conn.get_req_header/2` returns a list of one.

`Mcp-Param-{Name}` is enforced because `tool_definition/1` passes a schema's `x-mcp-header`
annotation through to `tools/list` verbatim. Advertising that a header is authoritative and then
ignoring it gives a client that believes you a silent divergence between the value it routed on
and the value that ran.

**An `x-mcp-header` annotation the specification forbids is the host's fault, not the caller's.**
The revision allows the annotation only on primitive parameters (integer, string, boolean) and
requires its values to be case-insensitively unique. A schema breaking either is refused,
`500` with `-32603`, and the diagnosis names the tool and the offending annotation in the log.
Nothing about it reaches the caller: the request was well formed and it is the server that is
misconfigured. Every call to that tool is refused until the schema is corrected, rather than a
subset of what `tools/list` advertised being enforced silently. A property with **no** declared
type is left alone, because it cannot be judged from the schema and judging it on the caller's
value instead would turn a wrong-shaped request into a host fault.

**Not implemented, by design of the revision.** Sessions, `Mcp-Session-Id`, SSE streaming, and
SSE resumability, all removed from this revision's transport; and the `initialize` /
`notifications/initialized` handshake, which `2026-07-28` deleted along with `ping`.

Those three are **refused** here rather than merely absent: `404` with `-32601`. The distinction
is not pedantry. The package's core is dual-era and its `initialize` clause deliberately
outranks `_meta`, because over stdio an `initialize` *is* the era discriminator; so before this
was refused at the transport, an HTTP caller declaring `2026-07-28` could send `initialize` and
receive `200` with `protocolVersion: "2025-11-25"`, a different revision's version number, while
this section said it was not implemented. The refusal lives in the transport and not in the core
because HTTP is the carrier that stamps every request modern; stdio's dual-era rule is untouched.

**Not implemented, and yours.** Binding to localhost (a `Bandit` option), TLS, request timeouts
and connection limits (your HTTP server's settings, not this Plug's), and authentication:
`authorize/1` is where you put it, and it is required precisely so the decision is yours.

**Post-quantum TLS, measured.** TLS is your listener's, through OTP's `ssl`, but this repository
measures what it gives. `test/beam_mcp/transport/pq_tls_test.exs` serves this Plug from `Bandit`
over HTTPS and completes real TLS 1.3 handshakes in which client and server each allow only a
post-quantum key exchange, then answers an MCP request over the connection:

- **X25519MLKEM768**, the hybrid most clients offer, on OTP 28 linked to OpenSSL 3.5 or later,
  outside FIPS mode. OTP's default groups accept it.
- **SecP384r1MLKEM1024 and ML-KEM-1024**, the ML-KEM parameter set on the CNSA 2.0 algorithm
  list, outside FIPS mode and in FIPS mode under OpenSSL FIPS provider 3.5.9 (CMVP #5586). For a
  CNSA 2.0 policy they differ: ML-KEM-1024 alone is the listed key exchange; SecP384r1MLKEM1024
  is a hybrid that adds P-384. In FIPS mode X25519MLKEM768 is not offered: X25519 is not an
  approved algorithm.
- **An ML-DSA-87 certificate over ML-KEM-1024**: ML-DSA-87 as the only signature algorithm and
  ML-KEM-1024 as the only group, so the handshake uses only the CNSA 2.0 list's public-key
  algorithms. The peer certificate's signature is id-ml-dsa-87, a client that allows only ECDSA
  P-384 is refused, and `s_client` reports `Signature type: mldsa87`. The test chain is made by
  OTP's own `public_key:pkix_test_data/1`.

Each key exchange is held from both sides. A server that allows only a classical group refuses
the same client, and OpenSSL's own `s_client` reports `Negotiated TLS1.3 group:` with the group's
name. CI
runs them on the box leg (aarch64, the image's OpenSSL 3.5) and in the FIPS leg under 3.5.9, and
those legs fail rather than skip if they do not run. An OTP linked to OpenSSL 3.0 has no ML-KEM
group. To require post-quantum key exchange, list only those groups in your listener's options:

```elixir
{Bandit,
 plug: {BeamMCP.Transport.HTTP, opts},
 scheme: :https,
 thousand_island_options: [
   transport_options: [
     versions: [:"tlsv1.3"],
     supported_groups: [:mlkem1024],
     # with an ML-DSA-87 certificate and key, to sign with ML-DSA-87 only:
     signature_algs: [:mldsa87],
     certfile: "...", keyfile: "..."
   ]
 ]}
```

Under FIPS provider 3.1.2 (CMVP #4985, no ML-KEM), OTP still lists the ML-KEM groups, and a
handshake with one exits instead of alerting. Do not configure them there.

## What it speaks

Newline-delimited JSON-RPC over stdio, **dual-era**: it serves both the current revision and
one legacy revision.

| | `2026-07-28` (modern) | `2025-11-25` (legacy) |
|---|---|---|
| opens with | any request, or `server/discover` | `initialize`, or `_meta` naming it |
| version travels in | `params._meta` on every request | the `initialize` params, or `params._meta` |
| session | none; each request stands alone | tracked, not enforced; see below |
| `ping` | removed from the revision, refused | answered |
| result envelope | `resultType` and `_meta` `serverInfo` | neither; both are `2026-07-28` additions |

`server/discover`, `tools/list`, `resources/list`, `resources/templates/list`, `resources/read`,
`prompts/list`, `prompts/get`, `tools/call`, `shutdown`, `exit` at both eras; `initialize` and
`notifications/initialized` at legacy only.

A request's `id` is a string or an integer. Any other id, `null` and `1.0` included, is refused
`-32600` with a null id and nothing is done for the message. A message with an id and a method
is a request and is answered: `exit` and `notifications/initialized` are notifications, and
with an id they are method not found. `shutdown` and `exit` are this package's own and end a
stdio loop; over HTTP, where there is no session, they are method not found, as `initialize`
and `ping` are.

**A revision, not a carrier, decides the semantics.** `params._meta` (the request's `_meta`
lives inside `params`, the schema's one position; a `_meta` at the top level of the request is
refused as invalid params, not read as a fallback) decides only that a request is served
statelessly. Which revision it *names* then decides the method table and the
result envelope, so a `ping` declaring `2025-11-25` through `_meta` is answered and its result
carries no `resultType`. This matters because `-32022` tells a client to pick from `supported`
(which lists `2025-11-25`) and retry the request, so a `_meta` naming the legacy revision is
a message this server asks clients to send.

**Two exceptions, and they are exceptions to the row above.** `server/discover` and
`initialize` are matched *before* the revision switch, so neither is affected by what a `_meta`
declares. `server/discover` is matched first on purpose: **on stdio it is the era probe**, sent
by a client that does not yet know what it is talking to, and it is answered bare. Its result
is the `2026-07-28` `DiscoverResult` in full (`supportedVersions`, `capabilities`,
`resultType`, `ttlMs`, `cacheScope`, and the server's identity in `_meta`), because a client
reading a bare result has grounds to classify the server as legacy. `initialize` is the
legacy opener and its result is legacy-shaped. **Over HTTP there is no era probe:** every
POST must carry `mcp-protocol-version`, a headerless `server/discover` is refused like any
other request, and the transport advertises only the revision it serves: `supportedVersions`
is `["2026-07-28"]` there. Dual-era is a stdio fact.

**The session is tracked, not enforced.** Nothing in this package refuses a request because
`initialize` has not been seen: every method it implements is served bare, `tools/call`
included, and `tools/call` executes through the host's dispatch. On stdio that is defensible,
because whoever can write to the transport already has the host's privileges. **On any
transport where that is not true, refusing unestablished callers is the host's job, and this
package does not do it for you.**

A request naming a revision the server does not support gets `UnsupportedProtocolVersionError`
(**`-32022`**) listing what it does support. **`2024-11-05` is not supported**: it predates
the two chosen revisions.

**JSON-RPC batching is refused.** It was added in `2025-03-26` and removed in `2025-06-18`, so
it is required by exactly one revision of five and by neither of ours.

## Conformance, as two rows

Measured against the official MCP conformance suite, `@modelcontextprotocol/conformance`
**0.2.0-alpha.11** (pinned by exact version in `tools/conformance.sh`; the npm `latest` line has
no `2026-07-28` scenarios), with each revision's frozen requirement set (`--requirements`),
against this package's HTTP transport on Bandit with the harness catalog in
`conformance/server.exs`. Both rows come from the suite's own `checks.json` and are never
typed; both ship together or neither does.

| revision | suite totals (scored server scenarios) | claimed-surface totals | measured |
| -- | -- | -- | -- |
| `2026-07-28` | **16 / 37** | **5 / 6**; `server-stateless`: 21 of 30 checks pass, 5 are skipped (no subscription capability, by decision), 4 need diagnostic tools this harness does not invent | 2026-09-15, `tools/conformance.sh` |
| `2025-11-25` over HTTP | **0 / 30** | 0 / 5 | 2026-09-15, `tools/conformance.sh` |

**Suite totals do not hide the failures.** The twenty-one `2026-07-28` failures are surfaces
this package holds out by decision (completion, content types beyond text, progress
notifications) and scenarios that need diagnostic tools this harness does not invent
(subscriptions are skipped checks, not failures), each named with its reason word in
`conformance/baseline-2026-07-28.yml`; the
suite exits 1 on a regression *or* on a baselined scenario that starts passing (the resource
and prompt scenarios left the file the day they passed). A scenario passes when none of its checks is `FAILURE` or `WARNING`,
the suite's rule under `--expected-failures`, which ticks two fewer scored scenarios than
its plain console summary. **Claimed-surface totals** count only the six scenarios named
in `conformance/README.md`: `server/discover` and the stateless rules, `tools/list`,
`tools/call` with text content and tool errors, the origin rules, concurrent POSTs.
**The `2025-11-25` row is the design meeting the suite, not a failure:** the HTTP transport
serves `2026-07-28` only, and `2025-11-25` lives on stdio, which the suite cannot drive (it
has no stdio server mode). `conformance/README.md` has the rest.

**Reproduce it:** `tools/conformance.sh`, one command, for anyone with Node ≥ 22 and
`python3`. **The trade, stated:** this package has two dependencies; producing this number
costs a second toolchain, so the step runs in a CI job of its own (`conformance.yml`, Node 22
pinned) and never in the local gate, which stays the seventeen steps a contributor with Elixir
and Erlang runs green with nothing else installed (Dialyzer among them, on the OTP binary; its
PLT is built once per machine, about a minute, and kept under `_build`). The gate needs hex.pm (two steps resolve
dependencies); of those, the dependency audit is the one that refuses an answer hex gives
without reaching the registry: it says NOT MEASURED rather than passing from the cache, and
CI requires the measurement. The CI job fails loudly when the toolchain is absent; it never
skips.

## The connectome

The package exports a composed system's call graph (its wiring diagram) twice, and diffs the
two. Every export is canonical JSON that names the digest it is hashed with (SHA-256 unless
the host chooses SHA-384 or SHA-512 by option), so the same graph gives the same bytes whoever
wrote it, and a verifier reads the algorithm from the bytes
([`docs/connectome-canonical.md`](docs/connectome-canonical.md); the package's whole
cryptographic posture, and what a FIPS-mode host needs from it, are
[`docs/crypto-posture.md`](docs/crypto-posture.md) and [`docs/fips.md`](docs/fips.md)).

- **Declared**: `BeamMCP.Connectome.Declared.build/1` reads what *can* happen: the catalog,
  the call edges of the modules in scope from their beams (OTP's `:xref`), and a grouping of
  modules by OTP application. Beside the graph it returns a completeness bound: every dynamic
  dispatch site and callee outside the scope, enumerated rather than guessed.
- **Observed**: `BeamMCP.Connectome.Observed` reads what *did* happen: a `:telemetry` span on
  the one dispatch site and a host-started ETS collector, plus an optional, off-by-default,
  guarded tracer for module-level edges (`BeamMCP.Connectome.Tracer`). Edge identity only:
  never a payload byte. The collector's per-call cost is measured and gated at 1.5 µs per
  `tools/call`: the owner's ceiling, set 2026-09-14 with its reasoning in `bench/overhead.exs`;
  a ceiling on an optional feature and not a performance promise.
- **Canonical bytes**: `BeamMCP.Connectome.Canonical` writes RFC 8785-style key order, NFC
  strings and one float rule, specified in [`docs/connectome-canonical.md`](docs/connectome-canonical.md)
  completely enough that three blind re-derivations reproduced the hash.
- **The diff**: `BeamMCP.Connectome.Diff.run/3` puts every edge of either graph in exactly
  one of four classes: declared and observed, declared and never observed (dead authority),
  observed but undeclared (a drift finding), changed sign. It gives ten coverage counts the
  consumer divides. [`docs/connectome-diff.md`](docs/connectome-diff.md).

**On the wire, as a host chooses.** `BeamMCP.Connectome.Surface` gives a host three read-only
resources (`connectome://declared`, `connectome://observed`, `connectome://diff`) to put in
its own catalog, and `call/2` for the one `:observe` tool a host that exposes tools only
writes itself (the package holds no tool; the spec to copy is in the moduledoc); each answers
the canonical bytes, byte-identical to the file export (the tool carries them verbatim under
`bytes` with their hash beside, keyed by the algorithm's name, `sha256` unless the host's
`algorithm:` says otherwise), and nothing else. The host's `read_resource/1` and
dispatch delegate to `read/2` and `call/2` with the builder's options, the collector's name
and the consumer's window. **A declared build reads every beam in its scope**: 119 ms for this
package's 61 modules, 1.4 s for a 648-module scope. From 1.1.0 the graph is kept between reads
until what it was built from changes (the options, the scope's modules, what the build takes
from the catalog, each beam's bytes), so a later read of that scope took 19 ms; and a read that
arrives while a build runs is answered at once with `{:error, :connectome_building}`, so 64
reads at once ran one build, in 2.1 s and +174 MiB, where `1.0.2` took 16 s and 3.8 GiB
(measured; the threat model has the table). The first read after start or a code change still
builds, so put the surface behind an `authorize/1` that admits only clients allowed to see your
call graph. A host that builds the graph once at start and serves what it kept, as the
moduledoc shows, still can; a test holds those bytes to what `read/2` answers.
Read-only by construction and by test: the package's state is
compared term for term before and after a call (the tool's own call is a dispatch, which a
running collector records like any other; the moduledoc says so). Nothing else on the wire
moves when a host adds them: a recording of the five advertising methods, on the core (what
stdio writes) and through the HTTP transport, before and after, differs by exactly the
entries.

**What it never does.** It populates no sign (`:allow`, `:deny`, `:hold` and `:ungoverned` are
a consumer's to write, and the package writes only `:unset`), signs no finding, holds no key and decides
no authority; a census test over `lib/` holds that. It claims no MCP capability the
specification does not define: neither protocol revision has a topology primitive, so nothing
on the wire changes and no capability is invented; `connectome://` is a URI scheme of this
package's own, served by the resources primitive like any other resource.

[`livebooks/connectome.livemd`](https://github.com/ScriptKittyOS/beam_mcp/blob/main/livebooks/connectome.livemd) renders the declared graph, the
observed graph with its weights and the diff, from the JSON export alone: it installs Kino
and a JSON decoder and no `beam_mcp`, so a reader with only the export sees what a reader
with the package sees. The vocabulary is in [`docs/connectome.md`](docs/connectome.md); the
collector, the tracer and its stated threat model in
[`docs/connectome-observed.md`](docs/connectome-observed.md).

## What this package is, and is not

**Shipping now.** The protocol core for `2026-07-28` and `2025-11-25`; the stdio and stateless
Streamable HTTP transports; JSON Schema validation of tool arguments; the catalog contract:
tools, resources and prompts declared by the host (`BeamMCP.ToolSpec`, `BeamMCP.ResourceSpec`
and `BeamMCP.ResourceTemplateSpec`, `BeamMCP.PromptSpec`), tools dispatched through the host's
function, resources read and prompts rendered through its two optional callbacks, the resource
and prompt lists paginated by one keyset cursor (`BeamMCP.Cursor`; `tools/list` is not yet);
the `:server` seam on both transports (a module above the core, `BeamMCP.Server` the default
and the behaviour a wrapper implements) and, beside a signature, the `scheme:` and `key_id:`
the host asserts (`BeamMCP.Connectome.Canonical.signature/3`); the connectome spine above (declared, observed, canonical bytes, diff) with the Livebook
that renders it and the read-only surface a host puts on the wire
(`BeamMCP.Connectome.Surface`); and reachability queries over a graph
(`BeamMCP.Connectome.Reach`: can an entry reach an effect, can it do so without crossing a
gate (with a witness path made of the graph's own edges), does a gate dominate an effect, and
which nodes every path must cross; on OTP's `:digraph`, dominators by Lengauer–Tarjan, no new
dependency; [`docs/connectome-reach.md`](docs/connectome-reach.md)). Every module named in
this paragraph is held by a census to the set compiled from `lib/`, and any module named in
the three paragraphs below is held absent from it (none names one today).

**Decided and not built.** Settled by an owner decision, with no code behind it yet: a
federation seam for merging graphs from several nodes; and effective connectivity, the
observed graph weighted into the declared one. Multi-round-trip requests are decided
*against* ([`docs/will-not-implement.md`](docs/will-not-implement.md), entry 12).

**Scheduled.** In this order, each an addition at the minor position: the federation seam,
then effective connectivity, then the Tasks extension of the `2026-07-28` revision (not built
today, and not refused either). `1.0.0` shipped once the public API and the stated threat model
had each survived a full minor release unchanged (`0.12.0`, then `0.13.0`).
[`docs/roadmap.md`](docs/roadmap.md) holds the order. Who decides, how a change lands, and what happens if the one
maintainer stops: [`docs/governance.md`](docs/governance.md) and
[`docs/succession.md`](docs/succession.md), stated as they are.

**Deliberately out.** Tools, domain and policy; risk tiers, approvals, receipts and egress
masking; authority: the verdict on an edge, the key that signs it, the decision that acts on
it. These are absent by decision, not by immaturity: they live on the consumer's side of a
boundary this project chose on its first day, and the package exists partly to keep them
there. A small surface can look unfinished from the outside; this one is a commodity layer
that says which it is. The list is derived, not typed: the thesis sentence at the top of this
README, the census test that no line under `lib/` writes a sign other than `:unset`, and a
test that no line under `lib/` names a receipt, an approval, a risk tier or egress. The full
boundary (thirteen entries, each with the test that enforces it by path and by name) is
[`docs/will-not-implement.md`](docs/will-not-implement.md), held to the tests in both
directions by a census of its own; a request to cross it is answered by pointing there. What
the package defends against on the wire, and what it hands to the server or the host, is
[`docs/threat-model.md`](docs/threat-model.md), held the same way.

## Status

`1.x`, under semantic versioning: the public surface listed in
`docs/public-api.txt` changes incompatibly only in a major release, after
three minors of deprecation warnings; a minor adds and deprecates, a patch fixes, and a support
floor moves at a minor ([`docs/api-stability.md`](docs/api-stability.md)). Pin `~> 1.0`. What
comes next, in order, is [`docs/roadmap.md`](docs/roadmap.md). Known gaps are listed above and in
[`CONVENTIONS.md`](https://github.com/ScriptKittyOS/beam_mcp/blob/main/CONVENTIONS.md), which is
not shipped in the package and so is linked rather than named. It also
records how this package is developed: the gate takes no baseline, a probe's population is
derived the way the checked mechanism derives it, and CI is unproven until a run exists.

Consumers today: Ultraviolet, and Trinity as a candidate under its own evaluation.

## Licence

Apache-2.0. See `LICENSE`, and `NOTICE` for attribution.

## Export control

A plain-language statement for the compliance reader, of fact where it is about this package
and of the maintainer's reading where it is about the regulations. **It is not legal advice,
and it has not been reviewed by counsel**. That sentence leaves this paragraph only when one
has.

`beam_mcp` is open-source software, published publicly under the Apache License 2.0 on GitHub
and on hex.pm. **Its own code contains no encryption.** Its only cryptographic operation is a
SHA-2 message digest (SHA-256 by default, SHA-384 or SHA-512 by option), computed by
Erlang/OTP's `:crypto` (OpenSSL on the builds the maintainers run) at one call site, used
solely for integrity hashing of canonical bytes ([`docs/crypto-posture.md`](docs/crypto-posture.md));
it holds no key material, and a census in its test suite refuses any other `:crypto.` call
and any key by name. The optional HTTP transport's dependencies (`plug`, `bandit`) bring their
own libraries (`plug_crypto` carries AES) into an integrator's build; those are outside this
package's tarball and are the integrator's classification, as the last sentence says. Under **15 CFR 734.7(a)(4)**, unclassified
software made available to the public without restriction ("posting on the Internet on
sites available to the public") is published and thus not subject to the Export
Administration Regulations; the exception in **734.7(b)** for published *encryption* software
classified under ECCN 5D002 (which, with **742.15(b)**, keeps such software subject to the EAR
unless its source is publicly available and, for "non-standard cryptography", notified) does
not reach a library whose only cryptographic function is a standard message digest, the
maintainer's reading; the regulation's own definitions (15 CFR 772.1) limit "cryptography" to
transformations using "secret parameters" and "encryption software" to programs that provide
"encryption functions or confidentiality of information", and an unkeyed digest is neither. This software is not
designed for any article on the United States Munitions List, and no commodity-jurisdiction
determination has been sought for it; whether it is ITAR-controlled is a classification
conclusion this paragraph does not make. Downstream integrators remain responsible for the
export classification of the products that incorporate it.
