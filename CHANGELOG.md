<!--
SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
SPDX-License-Identifier: Apache-2.0
-->

# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- **A refusal could still be over a hundred times the size of the request** (since `0.10.1`;
  the `1.0.1` fix did not hold for this input). `1.0.1` cut each key a refusal shows to 32
  characters with `String.slice/3`, which counts graphemes, and a grapheme has no size limit:
  a letter followed by any number of combining marks is one. A key built that way came back
  whole, once in the path and again before every one of up to 64 names, so a 1 MB `tools/call`
  body drew a 128 MB refusal (measured on `1.0.1`: 1,000,993 bytes in, 128,001,239 out, in
  about half a second). A key is now cut at 32 code points, which is at most 128 bytes, and
  the path is written once per refusal, not once per name. Measured: the same request now
  draws 1,123 bytes, and the largest refusal any request drew is under 27 KB (64 names made of
  control characters, which JSON writes as six bytes each, under a schema three objects
  deep). The tests assert the size in bytes, with keys that are long in bytes and short in
  graphemes; the `1.0.1` test used an ASCII key, where the two units agree. The text of the
  refusal changes with it: `unknown properties: a.x, a.y` now reads
  `unknown properties in a: x, y`. A refusal at the top level reads as before.
- **A refused `resources/read` or `prompts/get` spelled the client's own uri or name twice**,
  in the message and again in `data`, so the refusal was twice the request. It is now in
  `data` only: `Resource not found`, as the specification's example reads, and
  `Invalid params: unknown prompt`.
- **An `enum` was compared by copying the client's value once for every allowed entry.** With
  no `type` beside it, a 1 MB array against an `enum` of 1,000 entries cost 6.8 s of CPU for
  one request (measured on `1.0.1`; 698 ms against 100 entries). The value is now put in its
  comparable form once: the same two requests cost 20 ms and under a millisecond. The size
  keywords (`maxItems`, `maxLength`, `maxProperties` and their minimums) are now read before
  `enum`, `const` and the walk into the value, so a bound a host wrote is read before the work
  it was written to prevent. A value that breaks a size keyword and another keyword at once is
  now refused for its size, where it was refused for the other.
- **The length of a number was bounded only by the decoder, and only on some versions of it.**
  Jason `1.4.0`, which the requirement `~> 1.4` admitted, decodes an integer of any length,
  and a million digits cost seconds of CPU for one request; from `1.4.1` Jason refuses past
  1,024, as a parse error and by a setting a host can raise. The requirement is now
  `~> 1.4 and >= 1.4.1`, and the walk that bounds nesting also refuses a number longer than
  1,024 characters (its digits and its sign) before the decoder runs: `-32600`, "Request body
  carries a number longer than 1024 characters", `400` over HTTP, on both transports. A run of
  digits in a fraction or an exponent counts as one in an integer does, so a number with more
  than 1,024 digits after the point, decoded until now, is refused.
  `BeamMCP.JSON.decode/1` returns `{:error, {:number_too_long, 1024}}` for it; that reason is
  among the unspecified ones in this release.
- **A rule on `Mcp-Name` in the host's `authorize/1` could be passed by spelling the name in
  Base64.** The HTTP transport accepts `Mcp-Name` and `Mcp-Param-{Name}` either plain or as
  `=?base64?…?=`, as the specification requires, and decoded them only when it compared them
  with the body. `authorize/1` runs before the body and was handed the headers as sent. A hook
  that denied the tool `wipe` by that header answered `403` to `wipe` and passed
  `=?base64?d2lwZQ==?=`, and the tool was dispatched (measured on `1.0.1`). An allow list
  failed closed; a deny list or a per-tool rule failed open. Each value of those headers is
  now put in one spelling before `authorize/1` and `authorize_body/2` run: plain when the
  decoded value can be a plain header value (printable ASCII, no space at either end, not
  shaped like the encoding), encoded when it cannot. The encoded form is still accepted on
  the wire; the specification does not let a server refuse it. Two things a host can see: a
  hook now reads `wipe` where a client sent the encoding of it, and a hook that verifies a
  signature over these two headers verifies the one spelling. A gateway or proxy in front
  that decides on the raw header is not fixed by this, and the README now says it must
  decode.
- **On stdio, a request inside a malformed `Content-Length` frame was served.** The stdio
  transport reads MCP's lines, and also the older `Content-Length` framing. In that framing it
  skips bytes it does not decode (the header block, and the body of a frame it refuses), and
  in three cases it lost its place and read the rest of the frame as new lines (measured over
  a real pipe on `1.0.1`, OTP 27 and 28; in each a request inside the frame was answered). A
  length that did not parse (`Content-Length: -1`) was answered and the block after it read as
  lines. A second `Content-Length` was skipped unread, so the first one framed the body. A
  header line over the line bound, after a length over the cap, ended the header skip early,
  and the body's last bytes were left on the pipe. On OTP 27, where the device hands over
  characters and not bytes, two more: a length that ended inside a character, and a body of
  bytes that are not UTF-8, each counted as two. Now the header block is always read to its
  empty line, and a frame the reader cannot place exactly is the last thing it reads: it is
  answered once, one line goes to standard error, and `run/1` returns `:ok`. That covers a
  length that is not plain decimal digits (a sign, a leading zero, any other character, more
  than 18 digits; `Integer.parse/1` had read `+5` and `05`), a second `Content-Length`, a
  header line that is not a name, a colon and a value, and a line of spaces where the empty
  line should be. A frame it can place and will not serve, over the cap or with a header over
  the line bound, is refused by name and skipped to its last byte as before, and the loop
  goes on. Two things a client can see. The answer to a bad length now ends
  `; reading stops here`, and the loop ends with it, where it went on. And on OTP 27 a
  `Content-Length` frame holding a character from U+0080 to U+00FF (`é`, for one) is refused
  and ends the loop, because that release cannot tell whether such a character was one byte
  on the pipe or two; the same request on a line is served, and OTP 28 and later count bytes.
  A filter in front of this transport that reads lines only does not see a request sent in a
  `Content-Length` frame, and that is not changed by this: the moduledoc now says a filter has
  to frame as the reader does.
- **A template's `{var}` matched more than one segment.** `resources/read` hands the uri to
  the catalog's reader as the client sent it, undecoded, after a listed template has matched
  it. `{var}` was any run of bytes without a raw `/`, so `file:///docs/{name}` matched
  `file:///docs/..`, `file:///docs/..%2F..%2Fetc%2Fpasswd`, `file:///docs/a%00` and a name
  with a line break in it, and a reader that decodes what it is given, or maps it to a path,
  was handed each as one segment (measured on `1.0.1` with such a reader). Now a `{var}` does
  not match `/` or `\`, `%2F` or `%5C` in either case, or a dot segment (`.` or `..`, with
  `%2E` read as the dot), and no template matches a uri that holds a control character
  (`0x00` to `0x1F`, `0x7F`) or the percent-encoding of one. `{+var}` still matches
  separators and `..`: reserved expansion carries them by definition, and what a path under
  it may be is the reader's to decide. The README, `BeamMCP.Catalog.readable?/2` and
  `BeamMCP.ResourceTemplateSpec` now say the uri arrives undecoded and what is left to the
  reader (a second decoding, what a file system does with a name). Who is affected: a host
  whose `{var}` values hold a backslash, an encoded slash or a control character, and one
  that relied on a line break under `{+var}`; a uri listed by its own `BeamMCP.ResourceSpec` is
  matched as itself, as before. Spaces, other scripts, a bare `%` and other encoded bytes
  are matched as before.
- **Matching a uri against a template could cost the square of its length: 37 seconds for one
  request.** The matcher turned a template into a regular expression, and the library that
  ran it backtracks. With two variables in one segment (`{name}.{ext}`, `{owner}-{repo}`)
  one `resources/read` of a 600 KB uri that did not match cost 37 s of CPU, 1.7 s at 128 KB
  and 104 ms at 32 KB; with three (`v{major}.{minor}.{patch}`) 4.4 s from 8 KB up, which is
  the library's own step limit (measured on `1.0.1`, on the matcher alone). A catalog with no
  such template was not affected. The matcher now reads the uri once and keeps the set of
  places in the template the match may be at, so the cost is the uri's length times the
  template's: the same uris cost 44 ms and 58 ms, and the most any 1 MB uri measured costs is
  208 ms (a template whose literal is 64 of one letter, against a uri of that letter). A long
  value with nothing in it a token is waiting for is passed in one search: a 1 MB id costs
  1.3 ms. The answers are the ones the expression gave, with one exception below: a uri
  matches when there is some way to give every variable a value. That is held by a property
  test against a second matcher that tries every way, on 20,000 generated templates and uris
  a run. The exception: the dot-segment rule of the entry above is now asked of every way to
  place the variables, where a first cut asked it of one. No regular expression is compiled
  per read any more. The reach census gains `:binary` (the search) and four bit operations.
- **Over HTTP, a request was served whatever it said its body was** (since the first release).
  Neither `Content-Type` nor `Content-Encoding` was read: a `tools/call` sent as `text/plain`,
  or marked `content-encoding: gzip` over plain JSON, was answered 200 and the tool ran. A
  proxy or filter in front that inspects the bodies it is told are JSON inspected none of
  those. The body is read as UTF-8 JSON and as nothing else, so a request that says otherwise
  is now refused with `415` before the body is read and before `authorize/1` is asked: any
  `Content-Encoding` but `identity`, and a `Content-Type` that is not `application/json`,
  alone or with `charset=utf-8` (a second `Content-Type` line, a second `charset` or any other
  parameter is refused too). The `415` carries `Accept` or `Accept-Encoding` naming what is
  read. A request with no `Content-Type` is still served, because the specification does not
  ask a client to send one; a host behind a filter that inspects only labelled JSON refuses
  the absence in `authorize/1` (`docs/threat-model.md` has the line). What this changes for a
  client: one that posts JSON under another label is refused, and `curl -d` without a
  `content-type: application/json` header is one, since it labels the body a form.
- **A request was served whatever its `id` was.** MCP's request id is a string or an integer
  and must not be null. A `tools/call` whose id was `null`, an object, a boolean or `1.5` ran
  the tool and was answered with that id. A reader of JSON-RPC takes a null id for a
  notification, so a hop in front saw a message nothing would answer while the tool ran behind
  it. An id of any other type is now refused `-32600` with a null id, and nothing is done for
  the message: by the core ahead of every method, and by both transports ahead of every other
  check (`400` over HTTP). A number written with a fraction or an exponent is not an id
  either, `1.0` included: it is read as a float, and an answer must carry the id that was
  sent.
- **A message with an id could be acted on and never answered.** `exit` and
  `notifications/initialized` are notifications. Sent with an id, each was acted on (the stdio
  loop ended; the session was marked initialized) and got no response: over HTTP, `202` and no
  body. With an id they are now requests by a name that is no method: `-32601`, and nothing is
  done. Over HTTP `shutdown` was answered `200` with a result although there is no session to
  end; it is now `404` / `-32601`, as `initialize` and `ping` are, and `exit` without an id is
  accepted and dropped before the server sees it. A module passed as `:server` that returns no
  response to a request (a message with an id and a method) is now answered for: `-32603` with
  the id, and a log line naming the module. Before, its client waited.
- **A protocol version that was not a string was answered as a version the server lacks**:
  `-32022` with `"requested": null` (or the number), where the schema says `requested` is a
  string; over HTTP a null version also skipped the comparison with the header. It is now
  `-32602` naming the field, `400` over HTTP, in `params._meta` and in `initialize`. An
  `initialize` whose `protocolVersion` was `null` or `false` was served as `2025-11-25` and is
  now refused; one with no `protocolVersion` is served as before.
- **A fault in the host's code could write a client's text into the host's log, as lines of
  its own** (since the first release). A fault was logged as it was raised, with only the
  stacktrace reduced to arities. A tool that raised with its argument in the message gave a
  client the log: measured on `1.0.1`, one `tools/call` whose argument held a line break, a
  forged log line and a terminal escape wrote ten lines with the escape intact, over HTTP to
  `Logger` and on stdio to standard error, which an MCP client application often shows to its
  own model; a 1 MB argument wrote 1,000,979 bytes. An exit carried more than a message: an
  `authorize/1` that called `GenServer.call(pid, {:check, conn})` on a dead process logged
  the conn, `Authorization` header included, and so did a hook that failed to match the conn
  (a `MatchError` prints its term). A fault is now one line of at most 4,096 bytes: the
  exception's type; the message it holds, if it holds one as a string, in quotes, cut at 256
  bytes, with control characters, line separators and bidirectional controls written as
  escapes; for an exception whose message is computed from its fields, an exit or a throw,
  the shape of the term and none of its values (`{:noproc, GenServer.call/3}`); then the
  frames. Measured on the fix: the same requests write one line each, 1,008 and 1,240 bytes
  on stdio, with no escape and no header value. A host that wants the reason as raised has
  it in the `[:beam_mcp, :dispatch, :exception]` telemetry event. A reason the host returns
  from `authorize/1` or `authorize_body/2` is still logged as a term, now on one line and cut
  at 1,024 bytes; a hook that returns something else is told the shape of what it returned.
  A result that cannot be written as JSON (a string that is not UTF-8) is still a
  `Jason.EncodeError` and a `-32603`; its message no longer quotes the bytes.
- **An exception the host returned was sent to the client with its message.** `1.0.1` made
  `{:error, exception}` from a dispatch encodable as the exception's type and message. A
  message is written by whatever raised the exception, and the standard ones print the term
  they failed on: a host that returned a `KeyError` from a lookup in its own data sent the
  client `key :t not found in: %{token: "SECRET"}` (measured on `1.0.1`). An exception is now
  its type alone, as any other struct is. A host that wants a client to read a message
  returns the message: `{:error, Exception.message(e)}` or a map of its own.
- **A schema that turned bad after startup was refused with the host's key in Elixir
  syntax**: `-32603` with `property name :mode is not a string`. It now reads
  `a property name is an atom, not a string`. The startup check is unchanged.
- **A request that carried `_meta` could be handed the capabilities of an earlier
  `initialize`.** A request that names its revision in `params._meta` is served from what it
  carries. On stdio, one that named `2025-11-25` and carried no capabilities was handed the
  ones the last `initialize` declared, so a host that gates on declared capabilities read a
  session's where the request had none. It is now handed its own or `nil`. A request with no
  `_meta` is the session's, as before. A second `initialize` is accepted and replaces what
  the first declared, as before; that is now documented.
- **`supported_versions: ["2026-07-28"]` still served `2025-11-25` to a request that named no
  revision.** The option narrowed what a request could name in `params._meta`, and a request
  with no `_meta` is served as `2025-11-25`: on such a server `tools/list`, `tools/call` and
  `ping` without `_meta` were served, and `initialize` asking for `2026-07-28` was answered
  as a handshake (measured on `1.0.1`). Now a request with no `_meta` is refused, `-32602`
  naming the member it lacks and nothing run, and every `initialize` is refused, `-32022`
  listing the versions served. `server/discover`, `shutdown` and notifications are served as
  before. **Who this changes:** a stdio host that passes `supported_versions:` without
  `"2025-11-25"`; a client of such a host that sent `initialize` or requests without `_meta`
  is now refused where it was served. The default serves both revisions and is unchanged,
  and the HTTP transport always refused these.
- **`BeamMCP.Connectome.Observed.snapshot/1` could raise where its spec says
  `{:error, :not_started}`.** If the collector died between the lookup of its table and the
  read, the read raised `ArgumentError` (0 to 7 times in 200,000 reads while the collector
  was killed every millisecond, over four runs on `1.0.1`). `snapshot/1`, `latency/1`,
  `rows/1` and `size/1` now answer the not-started case.
- **The docs did not say what a module passed as `:server` keeps, or what it is handed.** On
  stdio, when `handle_message/2` raises, the loop goes on with the state from before that
  message, so a module that changes its state and then faults has lost the change unless it
  catches the fault itself. The core's checks on a message (the `jsonrpc` member, where
  `_meta` sits) are the core's: a message the module answers without the core is held to
  what the module checks. A batch and a message whose `id` is not a string or an integer
  are refused by both transports before the module is called. Stated in the README and on
  the callback, with tests. `docs/connectome-observed.md` now says that an observed edge
  records a call that reached the host's dispatch, whatever dispatch answered.
- **`BeamMCP.Catalog.validate/1` accepted a tool name that was not an atom, and two tools with
  one name**, though it refuses both for prompts and resources. A name that was a string
  passed startup and raised at the first `tools/list`. Two tools with one name were both
  advertised and the first one's schema was enforced for both, so a call the second schema
  refuses was dispatched (measured on `1.0.1`). Both are now refused at startup, by
  `validate/1` and so by `BeamMCP.Server.new/1` and both transports. A host whose catalog
  has either now fails to start, naming it. `BeamMCP.Connectome.Declared.build/1` answers
  such a catalog `{:error, {:invalid, :catalog, message}}`, where a tool named twice was
  answered `{:error, {:graph, {:duplicate_node, id}}}`.
- **`BeamMCP.Schema` said `pattern` reads ECMA-262's character classes. Two of them it does
  not.** A pattern is compiled by the BEAM's PCRE. `\d`, `\w` and `$` read as ECMA-262 reads
  them. `\s` is the six ASCII white-space characters only, so `\S` also matches the no-break
  space, U+2028, U+2029, U+FEFF and the other spaces ECMA-262 counts as white space; and `.`
  stops only at a line feed, not at a carriage return, U+2028 or U+2029. A host that
  advertised `^\S+$` as "no white space" admitted `a`, a no-break space, `b`, which a client's
  own validator refuses. The code is unchanged: no option of the library gives ECMA-262's
  two, and translating a host's pattern is not a patch. The module's documentation now
  states both differences, measured on OTP 27 and 28, and tells a host to write an allowlist
  as the characters it admits (`^[A-Za-z0-9_.-]+$`); a test pins each. Who this changes: a
  host whose pattern relies on `\S`, `[^\s]` or `.` to keep a kind of character out should
  read it again.
- **One page position had many cursors that were read.** `BeamMCP.Cursor` says the same
  position is the same bytes. That held for what it wrote and not for what it read: a cursor
  with Base64 padding, with the unused bits of its last character set, or whose JSON carried
  space, another member order, an escape for a plain character, a line end after it or a
  member the codec does not write was read as the same position (seven spellings tried, seven
  read). A hop that compares cursors as strings, a cache or a rule on a request seen before,
  then saw different requests where this server saw one. `decode/2` now admits the bytes
  `encode/2` writes for the position and nothing else; any other spelling is the same
  `-32602` an unreadable cursor gets. Who this changes: nobody who hands back the `nextCursor`
  they were given, which is all MCP allows a client to do with one.
- **The README and the threat model gave the ceiling on requests in flight as the number of
  connections.** HTTP/2 is on by default in `Bandit`, and a connection carries up to 500
  streams, each in its own process, with one more process from this Plug for a stream that
  owes a body: one connection with 200 such streams added 403 processes (measured). Both
  pages now say connections times streams.
- **The pages said a read before a `413` over HTTP/2 overshoots the cap by "at most 16 KiB".**
  That was the frame size. The adapter merges what it has queued for a stream into one piece,
  so the read is the cap plus a piece: up to 425,984 bytes past the cap with `Bandit`
  1.15.0's defaults (measured, 100 runs), and 14,680,064 past it under a 16 MiB
  `initial_window_size`. The pages now give the measurements and what bounds them (the
  stream's receive window). No code changed: the bytes are in the adapter's memory before
  this Plug is handed them.
- **Nothing told a host that over HTTP/2 its code can be killed mid-call.** When a connection
  ends under a stream, the stream's process is killed and an `after` block in `authorize/1`
  or a tool does not run (measured); `authorize/1` also runs for a stream the client has
  already reset (50 of 50). The README now says both and what to do about each, and that a
  stdio client can end the server and chooses the revision.
- **`SECURITY.md` still called the package pre-1.0**, in two places. Corrected, with what a
  patch release may change.
- **A connectome read whose client went away left an `:xref` server behind, for the life of
  the VM** (measured on `1.0.1`; the code is the same from `0.4.0`, by reading it).
  `BeamMCP.Connectome.Declared.build/1`
  stopped its `:xref` server in an `after`, and an `after` does not run in a process that is
  killed, which is what happens to a request process when its client closes the connection
  mid-request. Each such read left a server holding the scope's call graph: 300 aborted
  HTTP/2 reads of `connectome://declared` left 299 servers and 330 MiB (measured on `1.0.1`
  through a Bandit listener). The server is now started by a keeper process that watches the
  caller and kills the server if the caller dies first. The same 300 reads leave no server
  and the memory where it was. The caller is linked to neither process: a caller that traps
  exits gets no message, and a server that dies ends the build as an exit in its caller, as
  before. The reach census lists the three functions this needs (`spawn_monitor/1`,
  `demonitor/2`, `exit/2`), and a new census holds every place the package starts a process
  to a list that says what ends it.
- **Nothing said what a connectome read costs.** `BeamMCP.Connectome.Surface.read/2` and
  `call/2` build the graph on every call, and a declared build reads every beam in its scope:
  1.2 s for one read of a 629-module scope, and 16 s and 3.8 GiB at their peak for 64 at once
  (measured). The moduledoc, the README and a new threat-model row now state the cost with
  its table, say the surface belongs behind `authorize/1`, and show building the declared
  graph once at start and serving what was kept; a test holds that recipe to the bytes
  `read/2` answers. Nothing in the package bounds or reuses a build yet: a cache is not in
  this release.
- **Decoding a body at the cap could need a 93 MiB heap, and the README said a request cost
  its size.** The README and the threat model said each in-flight request at the cap costs
  about 1.05 MiB and that the nesting bound keeps it there. That figure is what a body costs
  while it is being read. Decoding a flat 1 MiB body needed a heap of up to 93 MiB (349,524
  empty objects; 78 MiB for 262,143 one-byte strings; 70 MiB for one string of `\n` escapes;
  measured on `1.0.1`). The reader asked Jason for ordered objects and then walked them into
  maps, so every container was built twice, and a string of escapes cost Jason many times its
  size. The wire is now read by OTP's `:json` (in stdlib from OTP 27, this package's floor),
  which holds a body once: those three bodies need 22 MiB, 49 MiB and under 2 MiB (measured on
  OTP 28 and 29). The 49 MiB is the most any shape measured needs, and it is what the terms
  cost: a list cell and a value for four bytes of body. The README and the threat model now
  state that figure, shape by shape, and no longer say a decode costs the body's size. A bound
  on how many values a body may carry is not in this release. Before the reader changed, the
  two readers were run against each other on 4.2 million generated and mutated bodies across
  OTP 27, 28 and 29, and answered alike on every one: the same bodies admitted, the same
  values, the same refusals, the same key named when one repeats. One thing a caller of
  `BeamMCP.JSON.decode/1` can see: its unspecified reason for a body that is not JSON was a
  `Jason.DecodeError` and is now `{:invalid_json, term}`. It stays unspecified. Jason remains
  a dependency, as the writer. `:json` reads a number of any length, so the bound in the
  entry above is the one that holds.

### Fixed: the repository's tools and workflows

`tools/` and `.github/` are not in the package: they are what a maintainer and a release's
reader run from the repository. `docs/provenance.md`, which gives the reader's commands, is.

- **`tools/release_signature.exs verify` could print a line reading `verified:` on a run that
  failed.** The signature document is a file anyone can write, and its `key` field was printed
  as it came in the failure message: a `key` holding a line break put a second line on the
  terminal, and that line could say anything. The exit status was 1, so a script that checked
  the status was not fooled; a person or an agent reading the terminal could be. Nothing from
  the document is printed now but a `key` that is `sha256:` and 64 hex digits, a value from the
  command line or a tarball is printed quoted with every character outside printable ASCII as
  an escape, and a run that stops on anything unforeseen ends in one line, not a stacktrace.
  The document is read up to 65,536 bytes (a real one is under 8,000).
- **`verify` without `--package` and `--version` accepted any release the keys had signed**:
  the other package's tarball, or an older release, in this one's place (measured with two
  releases signed by test keys: `verified: other_pkg 9.9.8`, exit 0). Every documented command
  gave both flags. They are now required, and a run without them exits 2. **Who this
  changes:** a script that called `verify` with neither flag; give it both.
- **`tools/release_signature.exs statement` read inside a tarball nothing had vouched for.**
  The page sent a reader who had checked the signatures with OpenSSL to this command, and it
  scanned the tarball's `metadata.config` (Erlang terms) straight away: the class `1.0.1`
  closed in `verify`. It now takes `--against STATEMENT.txt`, compares the tarball's two digests
  with that statement's before it reads anything inside, and exits 0 only when the tarball's
  own metadata names the same release. **Who this changes:** anyone who ran `statement
  <tarball>` alone; it exits 2 and says what to pass. ``docs/provenance.md`` gives the command.
- **No test ran `verify`.** One file now does, in a VM of its own as a consumer runs it, with
  keys made in the test: a release that verifies, and a changed tarball, another package, an
  older version, a tarball naming itself twice, a signature by a key that is not published, and
  the forged-line document, each of which must exit non-zero and print `verified:` nowhere.
  The published `1.0.1` release verifies under the changed tool.
- **The page verified a release tag with `git tag -v` after importing every key on a GitHub
  account**, and asked the reader to compare the fingerprint by eye. `git tag -v` says "Good
  signature" for any key in the keyring. The commands now use a keyring of their own and pass
  only when the signature's primary key has the fingerprint the page gives.
- **``docs/provenance.md`` said a key that signed a release stays in `release-keys/`**, with no rule for a
  key that is compromised. It now says such a key's file is deleted, and why that matters:
  `verify` accepts any key in the directory that a document names.
- **`tools/advisory_watch.exs` passed over advisories it could not match.** It read each
  locked package's repository advisories and kept only the entries whose ecosystem and package
  name were spelled exactly as Hex spells them: an entry under the ecosystem `other`, with no
  ecosystem, or with the name in another spelling was dropped as clean. It took the first
  GitHub link in a package's registry entry as its repository, whatever that link was. And it
  saw nothing filed in a repository other than the package's own. Now an entry that is not
  plainly about another package is held to the locked version, an advisory that names no
  package at all is `NOT MEASURED`, every GitHub repository the registry entry links to is
  read, and GitHub's global advisory database is asked about each package and version beside
  the repositories. Not in their place: on 2026-12-02 the global database held 7 advisories
  for `bandit`, the newest from May, and Bandit's repository published 28. Advisory text is
  printed quoted, as it goes into a CI log.
- **`.github/workflows/provenance.yml`, five things a review read in it.** A manual run's `ref`
  was given to `git show`, and what that printed to `mix local.hex`, before any step held the
  ref to a release tag: it is now held to this run's commit or an existing `v` tag first, and
  the Hex version read is held to a version. The built version and digest were pasted into
  scripts by expression; they arrive through `env:`. The attest job's checkout left the job's
  token in `.git/config`; it no longer does. Its three in-run attestation checks did not
  name the workflow that must have attested; they do, as the consumer's check already did.
  Tests lift the first step from the file and run it against refs that are not release tags.
- **`tools/install-hooks.sh` pointed `core.hooksPath` at the tracked `tools/hooks/`**, and git
  runs every hook it finds there: a branch that added `tools/hooks/post-checkout` had it run on
  checkout, before anyone had read it, in any clone that had opted in (measured in a scratch
  repository). The installer now copies the two hooks into the clone's own `.git/hooks`, where
  no checkout changes them; a hook says so when the tracked file has come to differ from it,
  and `--status` shows which. **Who this changes:** a clone that ran the installer before; run
  it again, and it unsets the old setting. `tools/probe_install_hooks.sh` plants both cases.
- **The `1.0.1` fix to the HTTP/2 body read had no test of its own.** `1.0.1` made the body one
  binary where it had been a list with a cell per DATA frame. A test now reads a body a byte
  at a time, and after 200,000 empty pieces, through an adapter that reports what the reading
  process holds; with the list put back it fails at 1,727,361 words held against a bound of
  100,000.

## [1.0.1] - 2026-11-30

Fixes from a security pass over `1.0.0` (four independent review lanes over
`docs/security-review.md`'s checklist; each finding reproduced before it was fixed). No public
entry moves.

### Fixed

- **A refusal could be hundreds of times the size of the request** (since `0.10.1`). An
  "unknown properties" refusal spelled the whole path again for every unknown key, and a path
  segment is a key the client chose, so a schema with an object under `additionalProperties`
  let a 13 KB body build a 4 MB refusal, and a body at the 1 MiB cap gigabytes. A refusal now
  shows each key to at most 32 characters, lists at most 64 names with a count of the rest, and
  builds the path once: about 2.7 KB at any request size, measured. Refusals within those
  bounds read exactly as before.
- **The stdio transport was not byte-exact on a real pipe** (since the first release). Elixir
  starts standard I/O in unicode mode under `-noshell`, and on such a device `IO.binread/2`
  returned one latin1 byte per character, refused a character above U+00FF and dropped the
  buffered rest, and `IO.binwrite/2` encoded every non-ASCII byte twice. A request with `é` was
  answered `-32700`, one with `€` could lose the next request, and a response's non-ASCII text
  went out double-encoded. The transport now sets the device's mode before its first read, and
  refuses to start on a device that won't take it. From OTP 28 that's latin1 mode, where reads
  and writes move bytes unchanged. On OTP 27 the device decodes UTF-8 whatever its mode, so
  there it's unicode mode, read as characters, whose UTF-8 is exactly the bytes sent. On OTP 27
  a byte that isn't UTF-8 reaches the decoder as its latin1 reading rather than being refused.
  A test drives a real pipe into a separate `elixir` process on every CI leg. The tests before
  drove a latin1 `StringIO`, which hid it.
- **Over HTTP/2, the body read held a list cell per DATA frame.** A million one-byte frames held
  about 56 MiB under the 1 MiB cap, and empty frames grew the list with nothing counted against
  it. The body is now one binary, appended in place.
- **Over HTTP/2, a client that hung up mid-read left the connection watchdog running** until the
  connection deadline (30 s by default), one per stream, outside every limit the host sets. The
  watchdog now monitors its stream and stands down when the stream goes.
- **A host error or result holding a struct crashed the request.** `{:error, %RuntimeError{}}`
  or a `DateTime` in a result raised inside the encoder, and the log carried the inspected
  struct. A struct is now encoded by rule: an exception as its type and message, a calendar
  value as its ISO 8601 text, any other struct as its type alone, never its fields.
- **The observed collector**: a host tool named `_` (a legal MCP name) made the collector's
  update a match-spec wildcard, so the update raised and telemetry detached the collector for
  every tool. A collector restarted under a supervisor could also lose its new handler to the
  dead incarnation's late detach. The key is now compared in a guard, and each incarnation
  attaches under its own id.

### Changed: who can cause a release signature, stated

- `docs/provenance.md` now says who can cause a release signature: a `v*` tag that only the
  repository admin can push (a tag ruleset, added 2026-11-30), and a signing run approved by a
  required reviewer. Before that day any account with push access could have pushed a `v*` tag
  carrying its own workflow. The signing service's log shows no signature in that time other
  than this project's own runs. The release-trust row now says what the signature does not
  hold against: a compromise of the GitHub accounts that tag and approve.
- Smaller page corrections: the jobs that hold write permission (`docs/governance.md`,
  `docs/assurance-case.md`), and two checklist items in `docs/security-review.md`.

## [1.0.0] - 2026-11-30

The first stable release. `docs/public-api.txt` is frozen as it stands here: from now on an
incompatible change to any line of it ships only in a major, after three minors of
`@deprecated` warning (`docs/api-stability.md`). Nothing moved from `0.13.0`: no public entry,
wire byte, exported byte, default or host contract, and the code under `lib/` is `0.13.0`'s.
`docs/threat-model.md` is unchanged. This release uses no `0.x` documented-break sentence.
Raise the pin to `~> 1.0`.

### Added: a release signature

- Each release tarball is signed with the project's release keys, ML-DSA-87 (FIPS 204) and
  ECDSA P-384 (FIPS 186-5), both held in AWS KMS. The signatures cover a five-line statement
  that names the tarball by its SHA-256 (hex.pm's checksum) and its SHA-512. `provenance.yml`
  signs on a run that claims a release, after holding the tarball to the bytes hex.pm serves.
  The signature document is attested over the tarball's digest.
  `tools/release_signature.exs verify` checks it under the keys in `release-keys/`, with every
  algorithm the reader names required (`docs/provenance.md`). This is the independent
  post-quantum check the release-trust table asked for. `0.13.0` is signed after its release by
  a manual run with `ref: v0.13.0`, which `provenance.yml` now takes, as `beam_mcp_signer`'s
  does. No code in the package changes. The public API and the threat model are unchanged.
- The check a consumer runs is its own CI job, holding no signing credential. It fetches every
  attestation for the digest and selects the release signature by its predicate type, because
  GitHub's attestation search refuses a type it does not know. `mode: check-only` re-checks a
  release already signed.

### Changed: the README recommends `~> 1.0`

- From `1.0.0` a minor is compatible, so the README's requirement is `~> 1.0`, which stops
  before `2.0.0`. The `0.x` advice, the current minor at three numbers, ends here.

## [0.13.0] - 2026-11-30

The public API (`docs/public-api.txt`) and the stated threat model (`docs/threat-model.md`) are
unchanged, so `1.0.0` can follow this minor.

### Changed: a declared property named `__struct__` is refused

- `BeamMCP.Schema` refuses a schema with a property named `__struct__`, at any depth, when the
  catalog is validated at startup and again on every call. A declared top-level property becomes
  an atom key of the arguments the host receives, and a map whose `:__struct__` key a caller
  fills is the shape of a forged struct: the class of hex.pm's CVE-2026-129514. No legitimate
  schema needs the name; a catalog that used it fails at startup with the reason, before any
  atom is made.

### Added: an ML-DSA-87 certificate over ML-KEM-1024, measured (tests and pages)

- `test/beam_mcp/transport/pq_tls_test.exs` also completes a TLS 1.3 handshake in which ML-DSA-87
  is the only signature algorithm and ML-KEM-1024 the only group, the CNSA 2.0 list's two
  public-key algorithms in one handshake, and answers an MCP request over it. The peer
  certificate is checked as signed id-ml-dsa-87, a client allowing only ECDSA P-384 is refused,
  and OpenSSL's `s_client` reports `Signature type: mldsa87`. The chain comes from OTP's own
  `public_key:pkix_test_data/1`. CI's box leg and the FIPS leg's 3.5.9 rows must run it.

### Added: a provisional cryptographic bill of materials

- `docs/cbom.cdx.json`, CycloneDX 1.6 (strict-schema valid): the package's own cryptography,
  the canonical digest (SHA-256, SHA-384, SHA-512), and, marked host-configured, the TLS groups
  and signature the tests measure, each with its OID or IANA codepoint. A test holds it to
  `BeamMCP.Connectome.Canonical.algorithms/0` and to the TLS tests. It ships in the package.
  Provisional until the CBOM minimum elements settle.

### Documentation

- `docs/provenance.md`, "Release trust": what each channel proves and with what algorithm,
  hex.pm's registry key (RSA, not rotated after its 2026-11-24 incident), the SLSA and SBOM
  attestations (Sigstore, ECDSA P-256), the signed tag (Ed25519); all classical today, and the
  ML-DSA-87 release signature planned before `1.0.0`.
- `docs/fips.md`: `:sha512` where the hash is signed by ML-DSA-87 (FIPS 204 section 5.4, 256-bit
  collision strength), `:sha384` matched under ECDSA P-384; ML-KEM-1024 alone is the CNSA 2.0
  key exchange, SecP384r1MLKEM1024 a hybrid adding P-384. The README's TLS section and its
  example say the same.
- `docs/roadmap.md`: `0.13.0` now, `1.0.0` next, and after it TypeScript and Python verifiers on
  npm and PyPI held to shared conformance vectors.

## [0.12.1] - 2026-11-30

### Fixed: the README

- A notice at the top of the README, which `0.12.0` shipped and which did not belong in this
  package, is removed. No code, wire byte, exported byte or public entry changes.

### Added: post-quantum TLS, measured (tests and pages; no public entry)

- `test/beam_mcp/transport/pq_tls_test.exs` serves the HTTP transport from `Bandit` over HTTPS and
  completes TLS 1.3 handshakes in which both sides allow only one post-quantum key exchange:
  X25519MLKEM768, SecP384r1MLKEM1024 and ML-KEM-1024. It answers an MCP request over each, has a
  classical-only server refuse each, and has OpenSSL's `s_client` name the negotiated group. The
  groups are found by a real handshake, not `ssl:groups/0`, which in FIPS mode under provider
  3.1.2 lists ML-KEM groups whose handshake then exits. CI's box leg must run all of them; the
  FIPS leg's 3.5.9 rows must run the two ML-KEM-1024 groups (in FIPS mode X25519MLKEM768 is not
  offered). The README's "Post-quantum TLS, measured" says what a host configures.
- `docs/crypto-posture.md` says the post-quantum signature exists (`beam_mcp_signer` `0.3.0`,
  KMS-held keys in `0.4.0`); `docs/fips.md` gains the FIPS-mode measurement.

## [0.12.0] - 2026-11-30

### Documented: running on a platform the provider's certificate does not name

- `docs/fips.md` quotes the FIPS 140-3 CMVP Management Manual's section 7.9.2: a user may port a
  validated Level 1 software module, built unmodified as its security policy says, to another
  general-purpose platform with the listed or a compatible operating system, and affirm its
  continued validation; the CMVP makes no statement about such a port. It names the two
  modules with aarch64 Linux among their tested environments (AWS-LC 4, #5595; Chainguard's
  OpenSSL 3.6 provider, #5523) and corrects the earlier line that no OpenSSL provider had one.

### Changed: patched OTP floors, and a second validated FIPS provider in CI (instruments; no public entry)

- `tools/otp-floors` moves every line to the releases of 2026-11-24: 27.3.4.20, 28.5.0.9 and
  29.1.3. They fix ten EEF CNA advisories, five of them in the runtime itself
  (CVE-2026-115747, CVE-2026-116293, CVE-2026-117642, CVE-2026-120961, CVE-2026-125658), and
  CVE-2026-124286, a critical TLS 1.2 client defect (servers are not affected; a host's node is
  a client wherever it calls out). The box leg, the flake hunt and the FIPS leg run 28.5.0.9.
- The FIPS leg runs twice on each architecture: with OpenSSL FIPS provider 3.5.9 (CMVP #5586,
  which approves ML-DSA-44/65/87) and with 3.1.2 (CMVP #4985), both over OpenSSL 3.5.9's
  libcrypto. Before any test, the same VM checks that ML-DSA-87 signs and verifies under 3.5.9
  and is refused under 3.1.2. This package signs nothing, but a signer behind
  `BeamMCP.Signer` runs in the same VM, and the row records what each provider gives it.
- Fixed: the FIPS leg's negative control could not fail. It asked `crypto:info_fips()` without
  starting the `crypto` application, so FIPS mode was never requested and the check failed
  whether or not a provider was configured. It now starts the application, and it requires the
  failure OTP documents (the `crypto` NIF refusing to load). FIPS mode itself was always
  checked by the positive assertion before it.
- `docs/fips.md` names both providers, their certificates and what neither validates: no
  OpenSSL FIPS provider is validated for Linux on aarch64 today.

### Added: a weekly advisory watch on main (instruments; no public entry)

- `.github/workflows/advisory-watch.yml` reads the lock on `main` every Monday, and by hand,
  with two readers: `mix hex.audit` (OSV and retired packages, `tools/audit.sh`), and
  `tools/advisory_watch.exs`, which reads each locked package's GitHub repository's published
  advisories and holds the locked version to each one's range. The second exists because OSV
  imports a repository's advisory some time after the repository publishes it: on 2026-11-29 two
  of Bandit's advisories against 1.13.1 were in its repository and not in OSV, so the audit
  alone passed a lock they cover. Each finding says whether OSV has it yet. A finding is a failed
  scheduled run, which GitHub reports to the maintainer; it never runs on a push or a pull
  request, where the gate's own audit runs.

## [0.11.0] - 2026-11-29

Freeze-readiness, and a security floor. Two documented breaks, each with how to tell whether
you are affected: the request's context reaches dispatch under a reserved `:mcp` key (the host
contract), and resource templates become nodes, so the canonical bytes move to
`schema_version` `4` (the exported bytes; bytes at `3` still verify). Beside them: the wire's
bytes no longer depend on the OTP release, a growth table says which value sets may grow, and
the optional `Bandit` requirement rises from `0.10.1`'s `~> 1.5` to `~> 1.15`, for the sixteen
advisories fixed in 1.13, 1.14 and 1.15 (both Security entries below). No public function was added, removed or renamed (`docs/public-api.txt` did not move).
Because the host contract changed, the stand `1.0.0` waits for restarts here: `0.12.0` is the
quiet minor in which this surface must stand unchanged, then `1.0.0`. Move with
`{:beam_mcp, "~> 0.11.0"}` after reading the two breaks. `beam_mcp_signer` `0.3.0`
(requirement `~> 0.7`) resolves beside it, and the `BeamMCP.Signer` behaviour it implements is
unchanged.

### Changed (BREAKING, the host contract): the request's context reaches dispatch under `:mcp`

- The host's dispatch function receives, in its third argument, its own `dispatch_opts`
  followed by one reserved key, `:mcp`: a map of the request's `params._meta` as the client
  sent it (string keys, `%{}` when it sent none), the client's capabilities (the request's own
  in `_meta`, else what `initialize` declared; `nil` when there are none, or when they are not
  an object), and the protocol revision the request is served under (the one its `_meta` names,
  else `2025-11-25`). It is the client's word: authorise on the transport's hooks, not on it. Before, the core stripped `params._meta` before
  `tools/call` was matched and kept no client capabilities, so a host could not see a trace id
  or a capability the client declared. Fields added later join this map at a minor.
  `BeamMCP.Server.new/1` refuses `dispatch_opts` carrying `:mcp`, and so does
  `BeamMCP.Transport.HTTP` at init.
  **How to tell whether you are affected:** your `dispatch_opts` has a key named `:mcp` (rename it); or your dispatch
  function checks its third argument as a whole: matches it exactly (`fn _, _, [secret: s] ->`),
  compares it (`opts == []`), or validates it against a closed key list (`Keyword.validate!/2`,
  `NimbleOptions.validate!/2`, which now raise on `:mcp`): match or fetch the keys you read
  (`Keyword.fetch!(opts, :secret)`); or you log or forward the whole of it, which now carries
  the client's `_meta`: drop `:mcp` first (`Keyword.delete(opts, :mcp)`).

### Changed (BREAKING, the exported bytes): `schema_version` 4 and the `resource_template` node kind

- A resource template is a node of the declared connectome, of the new kind
  `:resource_template`, identified by its uri template (`srv/resource_template/<template>`), in
  a key space of its own. Before, every template a catalog offered was enumerated as an
  unreadable catalog entry and had no node. The canonical bytes move to `schema_version` `4`
  because their node vocabulary grew; the envelope's shape is unchanged, so a graph with no
  template differs from its `3` bytes in the version alone, and bytes at `3` stay verifiable
  by the same rule (`docs/connectome-canonical.md`, *Versions*).
  **How to tell whether you are affected:** you verify or store the canonical bytes and pin `schema_version` `3`, or you
  match a node's kind exhaustively (accept `4`, and `resource_template`); or you build a graph
  with a literal `schema_version: 3` (`BeamMCP.Connectome.Graph.new/1` now refuses it, as it refused `2` in
  0.6.0: pass `BeamMCP.Connectome.Graph.schema_version()`); or your catalog offers resource
  templates and you read the bound's `unreadable_catalog_entries` (now empty) or track the
  diff record's `declared_nodes` and `nodes_in_both` over time: both count one more per
  template, while the diff record's own `schema_version` stays `3`, because its bytes carry
  node ids and never a node's kind.

### Changed: the wire's bytes are the same on every OTP release

- Every JSON value the transports write has its object keys in sorted order at every depth,
  the tool result written as text inside `content` included, and a refusal names the first
  offending property, and lists unknown ones, in sorted order. A struct is written by its own
  `Jason.Encoder`, as before; no struct reaches the wire from this package today. A map of more than 32 keys
  iterates in hash order, and that order differs between OTP releases: one `tools/list` whose
  schema had 40 properties was measured hashing differently on OTP 28.5.0.8 and OTP 29.1.
  The content is unchanged; a client that compares decoded JSON sees nothing, and one that
  hashes or caches the bytes now sees one answer per content.

### Added: what may grow, and how (`docs/api-stability.md`)

- A growth table marks every union of atoms in a public type OPEN (it may gain a value at a
  minor, so code keeps a catch-all) or CLOSED; every one is OPEN today, and so is every value
  set not in the table, error reasons included. It is held by a census over the compiled
  types. The page also states that encodings a shared contract governs are versioned, not
  frozen; that the request context grows inside `:mcp`; that the wire's bytes are stable in
  1.x; and that a callback joins a behaviour only as optional.
- `BeamMCP.JSON.decode/1` promises its two named error reasons and leaves every other reason
  unspecified (it is the decoder's); its spec says `term()` where it said `struct()`.

### Changed: the will-not-implement page gains entry 13, and entry 12 draws its line at `input_required`

- Entry 13: the package never advertises a change notification it does not deliver: every
  `listChanged` and `subscribe` flag is `false` while `subscriptions/listen` is not served,
  and `subscriptions/listen` and `resources/subscribe` are answered `-32601` (`404` over HTTP).
  Nothing a client sees changes; the rule is written down and held by a test.
- Entry 12 now says the package never writes an `input_required` result, where it said the one
  result type written is `complete`, so that another result type the specification defines
  can be added without crossing the boundary.

### Changed: a request the HTTP adapter rejects is the adapter's to answer

- An exception raised inside a call this transport makes into the adapter (reading the
  body, sending the response, asking the protocol) is handed back to the adapter unchanged,
  so its own pipeline answers it. Before, one carrying no `:plug_status` was answered as a
  fault of this package: `500`, `-32603` "Internal error", and an error-level stacktrace in
  the host's log. **How to tell whether you are affected:** a host on `Bandit` 1.13 or later
  serving HTTP/2. `Bandit` 1.13 rejects a mid-body HTTP/2 HEADERS frame without END_STREAM
  as malformed (RFC 9113, 8.1) and now resets the stream with `PROTOCOL_ERROR`, logged by
  `Bandit`'s own `log_protocol_errors` setting, where 0.10.1 answered `500`. Host code's own
  exceptions are unchanged: still `-32603` inside the envelope, with the request's id. The
  send counts as the adapter's call including the `before_send` callbacks that plugs ahead of
  this one registered, which Plug runs inside `send_resp`: an exception from one of them now
  reaches the adapter's error handling, as it would in any Plug stack, rather than this
  package's `-32603`. A client that resets the connection before the answer is sent no longer
  leaves error lines from this package in the host's log.
- The adapter's read timeout is still answered by this package as its `408` JSON-RPC
  refusal: the whole-body deadline is this package's.

### Security: Bandit 1.15 or later

- The optional requirement moves to `{:bandit, "~> 1.15"}`, from the `~> 1.13` of the entry
  below, which was set first and is released only with this one: from `0.10.1`, the
  requirement moves from `~> 1.5` to `~> 1.15`. `Bandit` published fourteen advisories against
  1.13 after it shipped. Twelve, fixed in 1.14.0, cover
  HTTP/2 flow control and the stream count, HPACK and SETTINGS work, 1-byte chunked and
  WebSocket frames, chunk extensions that smuggle a request, `Content-Length` parsing, and the
  body read timeout reset by control frames. GHSA-pxjf-g536-7r93 (1-byte HTTP/2 DATA frames)
  is fixed in 1.14.1, and GHSA-j9wq-h5xx-5qx5 (logging HTTP/2 trailers) in 1.15.0. This
  package's HTTP transport serves HTTP/2 by default, so a host that serves it on an older
  `Bandit` is exposed. A host that has `Bandit` beside this package now resolves a fixed one;
  a host on the stdio transport alone, or on another adapter, is unaffected (the dependency
  stays optional). **If `mix deps.get` reports a conflict,** your own requirement holds
  `Bandit` below 1.15: raise it to `"~> 1.15"`. `Bandit` 1.15 needs the same `plug`,
  `thousand_island`, `hpax` and Elixir floors as 1.13. Its changes a host may see:
  HTTP/2 now allows 500 concurrent streams per connection by default (set
  `max_concurrent_streams` to change it), an HTTP/2 request whose `host` disagrees with
  `:authority` is reset, responses under 300 bytes are not compressed, and an idle connection
  process hibernates after 15 s (its CHANGELOG).
- On the new floor, the HTTP/2 residue the threat model stated is closed by the adapter. Before
  `Bandit` 1.14 a stream kept open by WINDOW_UPDATE frames alone was held past `read_timeout`;
  on 1.15 a stream fed WINDOW_UPDATE, PING, SETTINGS or PRIORITY frames while its body is owed
  is answered `408` at the deadline, and a test per frame kind pins it. `connection_timeout:`
  is unchanged and stays as the backstop: at its default the read now ends first, and a host
  that sets it below `read_timeout` has a connection whose body is still owed at that deadline
  closed with a `GOAWAY`, before the stream's own `408`. The README, the threat model's row and
  the transport's documentation say so.
- `plug` 1.20.3 carries EEF-CVE-2026-120287, in `Plug.Parsers.MULTIPART`, and `plug_crypto`
  2.2.0 carries EEF-CVE-2026-105963, in `Plug.Crypto`. This package calls neither, so its
  `plug` requirement is unchanged. A host that uses them should take `plug` 1.20.4 and
  `plug_crypto` 2.2.1.
- This repository's own lock moves `bandit` 1.13.1 to 1.15.0, `plug` 1.20.3 to 1.20.4,
  `plug_crypto` 2.2.0 to 2.2.1 and `telemetry` 1.4.2 to 1.4.3 (and `ex_doc` to 0.40.5 for the
  pages).

### Security: Bandit 1.13 or later

- The optional requirement moves from `{:bandit, "~> 1.5"}` to `{:bandit, "~> 1.13"}`, for
  EEF-CVE-2026-105659 (HTTP/2 blocked-send deadlines reset on every WINDOW_UPDATE) and
  EEF-CVE-2026-105660 (an HTTP/1 request target choosing `conn.host` and `conn.port`), both
  fixed in `Bandit` 1.13.0. A host that has `Bandit` beside this package now resolves a fixed
  one; a host on the stdio transport alone, or on another adapter, is unaffected (the
  dependency stays optional). **If `mix deps.get` reports a conflict,** your own requirement
  holds `Bandit` below 1.13: raise it to `"~> 1.13"`. `Bandit` 1.13 requires `plug` 1.18 or
  later, `thousand_island` 1.6 and `hpax` 1.1, and Elixir 1.13 or later (this package's own
  floor, 1.17, is above it). Its other changes a host may see: HTTP/1.1 requests without a
  valid `Host` are refused, and idle connections that send nothing are closed without a `408`
  (its CHANGELOG). This package reads the `Origin` header for its own check, never
  `conn.host`; an `authorize/1` that reads `conn.host` or `conn.port` needed the fix.
- This repository's own lock moves `bandit` 1.12.5 to 1.13.1, with `thousand_island` 1.6.0
  and `hpax` 1.1.0.

### Added: CVE IDs for 0.10.1's advisories

- The Erlang Ecosystem Foundation's CNA assigned two of 0.10.1's CVEs:
  CVE-2026-104634 is GHSA-wv7p-j6qh-3hj4 ("JSON `true`, `false` and `null` reach dispatch as
  themselves"), and CVE-2026-88257 is GHSA-mrg2-4747-fmpw ("the advertised schema is enforced
  at every depth"). GHSA-rq49-3p32-pggg and GHSA-x58h-5gfm-x4p8 have no CVE ID yet.

### Changed: CVE IDs come from the EEF CNA (SECURITY.md)

- `SECURITY.md` said GitHub assigns this package's CVEs. GitHub is a CNA but does not assign
  for a package another CNA covers, and the Erlang Ecosystem Foundation's CNA covers every
  active package on hex.pm, so the CVE requests made to GitHub for 0.10.1's advisories were
  never answered. The section now follows the EEF CNA's maintainer process, and its pin
  (`security_policy_test.exs`) holds the corrected sentence.

Follow-ups from the first human review of 0.10.1 (Sean MacGuire). No public entry moves.

### Changed: a schema that becomes unenforceable after startup is a server fault

- `tools/call` against a tool whose schema the catalog changed, after startup, to one this
  package cannot enforce (`oneOf` and the rest; startup refuses it) is answered `-32603`
  naming the tool and the keyword. 0.10.1 answered it as a tool result saying "invalid
  arguments", which blamed the client for the server's defect. **How to tell whether you are
  affected:** only a catalog whose `capabilities/0` answer changes after
  `BeamMCP.Server.new/1`.

### Added: tests the review found missing

- `additionalProperties` given as a schema (each undeclared property held to it, the path
  named), a list-form `type` refusing a value of none of its types, and each keyword the
  README lists accepted with a well-formed value. The clause that accepted "any other
  enforced keyword" is removed: every keyword has its own clause, so it could never run.

### Changed: pages

- The threat model's arguments row says what `pattern` costs: the host's pattern against the
  client's string, bounded by PCRE's match limit and refused past it. Not a new threat or
  status: the row's claim is unchanged.
- Recorded late for 0.10.1: a tool error whose reason is `nil` now reads `null` in the result
  text (it read `nil`), as JSON writes it.

## [0.10.1] - 2026-09-26

A security release. Found by the project's own security review (three independent review
lanes, their findings reproduced before any fix). No public entry added, removed, renamed,
hidden or changed in arity (`docs/public-api.txt` did not move). Two behaviours change because
the old ones were the defects; each entry says how to tell whether you are affected. Take the
patch: `~> 0.10.0` already admits it. `beam_mcp_signer` `0.2.1` is released beside it.

### Security: JSON `true`, `false` and `null` reach dispatch as themselves

- A tool argument of JSON `false` reached `dispatch` as the string `"false"`, `true` as
  `"true"` and `null` as `"nil"`, at any depth; a string is truthy, so a host testing
  `if args.dry_run` ran the non-dry path on `"dry_run": false`. They now arrive as `false`,
  `true` and `nil`, and a host result carrying them goes out as JSON booleans and `null`.
  **How to tell whether you are affected:** a tool that takes a boolean or a nullable argument.
  A host that compared against the strings (`args.flag == "true"`) must compare against the
  booleans.

### Security: the advertised schema is enforced at every depth; a keyword it would not enforce is refused

- `BeamMCP.Schema` checked `type`, `required` and `additionalProperties` at the top level
  only; nested objects, `enum`, `items`, `maxItems`, `maxLength`, `pattern` and the rest were
  advertised by `tools/list` and not held at `tools/call`. Every keyword of the subset the
  README lists is now enforced at every depth, a refusal naming the path (`opts.mode`,
  `tags[1]`). A keyword outside the subset (`oneOf`, `anyOf`, `$ref`, `if`, `not` and the
  rest) is refused when the catalog is loaded (`BeamMCP.Server.new/1` raises, naming the tool
  and the keyword) rather than advertised and ignored; annotations (`title`, `description`,
  `default`, `examples`, `format` and the like, and `x-` keys) remain allowed. **How to tell
  whether you are affected:** a tool whose `input_schema` nests objects or uses any keyword
  beyond `type`, `properties`, `required` and `additionalProperties`. A catalog using an
  unsupported keyword now fails at startup: express the constraint in the subset, or check it
  in the host's dispatch.
- How the subset reads, stated in `BeamMCP.Schema`'s moduledoc: `pattern` uses ECMA-262's
  character classes and anchors (`\d`, `\w`, `\s` ASCII; `$` never before a trailing
  newline), so `^[a-z]+$` refuses `"abc\n"`; on OTP 27 only, `\w`, `\b` and the POSIX letter
  classes also match the Latin-1 letters U+00AA to U+00FF, since that release's `:re` has
  Latin-1 tables and no ASCII ones; `enum`, `const` and `uniqueItems` compare as JSON
  (`1` equals `1.0`); `integer` refuses `1.0`, stricter than JSON Schema, so a host typed for
  integers never receives a float. A property name that is not a string, and an `enum` or
  `const` value that is not JSON, are refused when the catalog is loaded.

### Security: on stdio, nothing but protocol messages reaches standard output

- The stdio transport logged a host fault through `Logger`, whose default console handler
  writes to standard output, the protocol's stream: the report (a stacktrace, a raise's
  message) reached the client as a line of the protocol. It now writes the report, with
  arities in place of arguments, to standard error. A response the encoder refuses (a host
  term that is not valid JSON) is answered `-32603` with its id, and the loop goes on where it
  had ended. The README now says to route a stdio host's own `Logger` to standard error.

### Security: a client-facing `-32603` names the contract, never the host's term

- A `read_resource/1` or `get_prompt/2` answer of the wrong shape was answered with a message
  that inspected the host's module and the term it returned. The message now names the
  callback and the defect only; the host's module and term stay on the host's side.

### Fixed: faults in the HTTP transport are logged with arities, never arguments

- A fault in a host hook, the catalog or the transport itself was logged with its raw
  stacktrace, whose top frame can carry the call's arguments: the `Plug.Conn` (its
  `Authorization` header) and the body. Every such log now goes through
  `BeamMCP.Stacktrace.arities/1`, as the telemetry event already did. The exception's own
  message is still logged as raised: a host hook whose `MatchError` prints the conn is the
  host's code writing to the host's log.

### Fixed: the pagination cursor is read by the wire's one JSON reader

- A cursor was decoded by `Jason` directly, outside the nesting bound and the repeated-key
  refusal every message is held to. It now goes through `BeamMCP.JSON`; a cursor that the
  reader refuses is malformed.

### Fixed: a `method` or tool `name` that is not a string is refused by name

- A request whose `method` was not a string, or a `tools/call` whose `name` was not (JSON
  `true` among them), raised inside the core and was answered as a host fault. They are now
  `-32600 Invalid Request` and `-32602 Invalid params`. `initialize` with `params` that are
  not an object is answered, not raised on.

### Changed: the pages

- The threat model, the assurance case and the README say what the fixes above hold, and
  correct three claims that were broader than the code: the tracer's limits have defaults
  (bounded, never unbounded) rather than being required; a request with no `Origin` is
  admitted, and why; `BeamMCP.Catalog`'s moduledoc no longer says a stdio fault ends the loop.
  `docs/provenance.md`'s verify command pins `--signer-workflow`.

### Changed: the bus factor is two (copy)

- `docs/succession.md` and `docs/governance.md`: `znmead` knows the code (the maintainer's word,
  2026-09-23) and reviews pull requests from that date, so the knowledge to carry the project
  is held twice; his reviews are the public record of it. The Scorecard row's bus-factor note
  follows.

### Changed: the slice records leave the public tree; SLICES.md says what each slice committed

- The `slices/` archive (243 files: the plans, review logs and gate runs of slices 001 to 007)
  is removed from the public tree; the team's records live in its internal repository, where
  these were copied byte for byte first. `SLICES.md` takes its place: every slice that has
  landed, one line on what it committed, and its pull request. The publication step's
  allowlist is now empty, so the gate refuses any tracked path under `slices/`; `REUSE.toml`,
  which only annotated that archive, goes with it (the REUSE lint: 461 of 461 files carry
  copyright and licence information without it). Comments in `lib/` and the tests that cited a
  slice file now say which slice's record holds the measurement. Nothing is rewritten in the
  history: the files remain in earlier commits. Two tools whose only input was that archive
  (`tools/archive_sweep.sh`, `tools/probe_archive_tally.sh`) are removed.

## [0.10.0] - 2026-09-23

The quiet minor again: **no public entry added, removed, renamed, hidden or changed in arity**
(`docs/public-api.txt` did not move; `release_markers!("0.10.0")` wrote nothing), and no wire
byte or envelope byte moved: the recording's ten version lines are the only lines re-taken,
and every canonical golden is the same blob as at `0.9.0`. Instruments and pages only: the
suite in FIPS mode in CI on the validated OpenSSL FIPS provider, an attested SBOM at every
release, the pages the OpenSSF Best Practices badge asks for (silver on 2026-09-23), and the
documentation free of em dashes. The threat model's one edited row corrects a status (what
shipped), not what it defends. **How to tell whether you are affected:** you are not; raise
the pin to `~> 0.10.0`. `1.0.0` follows once this minor has stood (UPGRADING's road).

### Changed: the pages, copy only

- The em dash is gone from the public tree outside the archived `slices/` records: README,
  CHANGELOG (the released headings too: `## [0.8.0] - 2026-09-19`, `### Added: ...`,
  `### Changed (BREAKING): ...`), UPGRADING (its quotations follow), SECURITY, CONVENTIONS,
  every page under `docs/`, the livebook, and the docstrings and comments under `lib/`. No
  meaning, number, code span or link moved; ranges keep their en dash.
- README's "Scheduled" paragraph follows the road: the federation seam and effective
  connectivity come after `1.0.0`, as additions, and the Tasks extension of `2026-07-28` is
  named third (not built, not refused). `docs/roadmap.md` lists the same.

### Added: an SBOM at every release, attested to the tarball (no public entry moves)

- `tools/sbom.sh` and the release workflow: a CycloneDX 1.6 SBOM of the runtime dependency set,
  generated from the tag's tree outside `mix.exs` with the EEF's `mix_sbom` 0.11.0 (pinned by
  version and the release asset's SHA-256; nothing added to `mix.exs` or `mix.lock`), and
  attested to the tarball's digest beside the build provenance. The workflow verifies it and
  downloads it back the way `docs/provenance.md` tells a consumer to, comparing the result with
  what it generated. One workaround is named in the script: `mix_sbom` 0.11.0 cannot read the
  `tools: :optional` entry in `mix.exs`, so its scratch copy reads `:tools`; a fix is offered
  upstream. Measured locally: 15 components, the nine runtime Hex packages at their locked
  versions and six OTP/Elixir applications, no development or test dependency.
- `docs/threat-model.md`'s supply-chain row reads what shipped (provenance from `0.6.0`, the
  SBOM from `0.10.0`) in place of "scheduled slices, not shipped". A status corrected, not a
  change to what the model defends.

### Added: the suite in FIPS mode, in CI (no public entry moves)

- `.github/workflows/fips.yml`: the suite on Erlang/OTP 28.1.1 built with `--enable-fips`, over
  OpenSSL 3.5.8's libcrypto with the FIPS provider built from OpenSSL 3.1.2 (the source CMVP
  certificate #4985, FIPS 140-3, validates), every download checked against its published
  SHA-256. It asserts FIPS mode inside the VM before a test runs, with a negative control, and
  runs on pushes to `main`, pull requests touching the code, weekly and on demand; the
  toolchain is cached. Measured 2026-09-23: 11 properties, 729 tests, 0 failures in FIPS
  mode; MD5 refused, SHA-2 answering.
- `docs/fips.md`: a "Measured" section with those figures, and one correction the
  measurement made: with FIPS mode requested and no provider, `crypto` does not fail to
  start (the application answers `ok`); its module does not load, so a release boots and the
  first `:crypto` call raises. The page said the release does not boot. Not a validation
  claim, and the page says so.

### Added: pages for the OpenSSF Best Practices badge, and Credo's two security warnings on `lib/`

No public entry moves, no wire byte and no envelope byte; `lib/` changes by one comment.

- **`docs/architecture.md`**: the high-level design, the parts, the request path, and the
  properties the arrangement keeps. **`docs/assurance-case.md`**: the security claim, the
  threat model and trust boundaries it is made against (pointing at `docs/threat-model.md`),
  Saltzer and Schroeder's principles as applied, and the CWE weaknesses countered, each with
  its evidence. **`docs/roadmap.md`**: the next year in order (`0.10.0`, `1.0.0`, then the
  additive minors) and what the project will not do, gathered from `UPGRADING.md`, the README
  and `docs/will-not-implement.md`. All three are in the docs extras.
- **`CODE_OF_CONDUCT.md`**: the Contributor Covenant 2.1, under its own licence
  (`LICENSES/CC-BY-4.0.txt`); reports go to the address `SECURITY.md` names. Not in the
  tarball.
- **`CONTRIBUTING.md`**: how to set up, the coding style named (the formatter and Credo
  `--strict`, the community Elixir Style Guide), and the rule that behaviour arrives with its
  tests in the same pull request, written as a rule.
- **`docs/provenance.md`**: how to verify a release tag's OpenPGP signature, with the key's
  fingerprint and where to fetch it.
- **`docs/governance.md`**: the CII-Best-Practices row reads the badge: silver since
  2026-09-23 (passing the same day), and the Scorecard's figure from its last run. **README**: the badge, at the top.
- **`docs/security-review.md`**: how a security review is done (measured against `SECURITY.md`,
  the assurance case and the threat model; a nine-item checklist, each answered with what was
  read, tried and found) and its record, empty until the first review. **CONTRIBUTING**: a
  code-review section (how, what must be checked, what is acceptable, who reviews). In the docs
  extras.
- **`docs/succession.md`** and **`docs/governance.md`**: two people with access for continuity,
  `znmead` (Maintain on this repository) and Mike Hostetler (`maintainer` on hex.pm; invited
  to Maintain), the same on `beam_mcp_signer`; what that access covers and what it does not;
  the bus factor stays one for knowledge. Mike Hostetler has since accepted Maintain here too,
  so he alone covers every step from issue to published release; the organization requires
  secure two-factor authentication. The succession page's "no signing key to inherit" is corrected: release tags
  are signed with the maintainer's OpenPGP key, and a successor signs with their own.
- **`.credo.exs`**: Credo's defaults plus `UnsafeToAtom` and `LeakyEnvironment`, which its
  defaults leave off, on `lib/` only. The one site either flags, the argument-key atoms in
  `BeamMCP.Server` (keys the host declared, held by `argument_interning_test`), carries an
  inline disable with the reason; a planted `String.to_atom/1` elsewhere under `lib/` is red.

## [0.9.0] - 2026-09-21

Two additions placed at the minor by policy, and **no break**: the `:server` seam on both
transports (a module option, default `BeamMCP.Server`, and `BeamMCP.Server` a behaviour a wrapper
implements) and `scheme:` and `key_id:` beside the signature `BeamMCP.Connectome.Canonical.signature/3`
returns. No public entry is removed, renamed, hidden or changed in arity; no wire byte and no
canonical byte moves: the `0.8.0` wire recording and the canonical goldens are the same
bytes. Four public entries added, each `since=0.9.0` in `docs/public-api.txt`. A host that passes
no `:server` and reads no `scheme:` changes nothing. The stand at `0.8.0` ends here because a
consumer's composed system needs the seam from this package and nothing else; the road from
here, as `UPGRADING.md` states it: `0.10.0` a quiet minor in which no public entry moves
(instruments and pages: a FIPS leg, the SBOM at release), `1.0.0` after it has stood.

### Added: the server seam, `:server` on both transports, a module above the core

- **`:server`**, a module option on the `BeamMCP.Transport.HTTP` Plug (its `init/1`) and on
  `BeamMCP.Transport.Stdio.run/1`, default `BeamMCP.Server`. The transports reach the core
  through it and through no literal: HTTP calls `new/1` and `handle_message/2` per request,
  stdio those two once and per message and `shutdown?/1` after each (its loop must know when
  it ends, and a wrapper's state is the wrapper's). A host that puts a wrapper above the core
  (one that answers a method itself, or holds the state of a multi-round-trip request this
  core refuses to hold) passes its module; a host that passes nothing changes nothing: the
  `0.8.0` wire recording holds that on the core and through HTTP, and the seam's own tests
  hold it on stdio. Validated at init as `:catalog`
  is, structurally: `Code.ensure_compiled/1`, then the exports the transport reaches, or an
  `ArgumentError` naming them; not the behaviour, since a host may wrap without declaring.
  `:server` is the transport's own option and is not passed on to the module's `new/1`. **The
  seam carries no state and decides no authority**; will-not-implement entry 12 is unchanged
  and its two tests stand as they were.
- **`BeamMCP.Server` is a behaviour**: **`c:BeamMCP.Server.new/1`**,
  **`c:BeamMCP.Server.handle_message/2`** and **`c:BeamMCP.Server.shutdown?/1`** (optional,
  since the HTTP transport never asks it), typed as the three functions' own `@spec`s with the state
  left to the implementer, so a wrapper writes `@behaviour BeamMCP.Server` and `@impl true`
  and Dialyzer checks its shapes. Three public entries added, callbacks on functions that were
  already public: the behaviour names a commitment that existed. `BeamMCP.Server` does not
  declare it on itself. No public entry removed, renamed, hidden or changed in arity; no wire
  byte moves.
- **Censuses.** A new one, `test/beam_mcp/boundary/no_server_literal_test.exs`, three readings
  over the whole of `lib/` with no path or module listed: no line calls `BeamMCP.Server` by name
  but the core's own moduledoc example; no module but `BeamMCP.Server` itself has a call edge into
  it in the compiled artefact; and the atom `BeamMCP.Server` appears in another module's compiled
  forms exactly once per transport, as the default value (the reading that catches
  `Server |> then(& &1.new(x))`, which the other two pass; a review lane measured it). Red on
  the tree before the seam, where the four literal call sites were the plant. Two moved: the
  variable-module call list in `no_catalog_test.exs` gains the five calls through `:server`;
  the behaviour list in `no_signature_test.exs` gains `BeamMCP.Server` with its exact
  callbacks, so a fourth is a visible act.

### Added: the scheme beside the signature, `scheme:` and `key_id:` in `signature/3`'s return

- **`BeamMCP.Connectome.Canonical.signature/3` returns five members**, the three since `0.7.0`
  and `scheme:` and `key_id:` copied from the host's `opts`, `nil` for each the host did not
  pass. **The canonical bytes do not change**: no `schema_version` bump, every golden the same
  blob, the bytes the signer receives identical with or without a scheme. The digest algorithm
  is inside the bytes because it is part of what is hashed; a signature scheme cannot be, since
  the bytes are signed after they are complete, so it rides beside them. Both members are
  **asserted by the host, not verified by the package**; the binding of a key id to a scheme is
  the consumer's key registry's. `BeamMCP.Signer` stays one callback: a signer asserting its own
  scheme was the rejected alternative (the behaviour's moduledoc says a widening stops and asks,
  and the registry is the stronger check).
- **`t:BeamMCP.Connectome.Canonical.scheme/0`**, the vocabulary: `:ed25519`, `:ecdsa_p384_sha384`,
  `:mldsa87`, each defined in `docs/connectome.md` ("Scheme"), which the vocabulary test holds
  the type to. The names are the vocabulary a host asserts its scheme in (the released signer
  package implements the first); this package copies what the host asserts and refuses no
  name, so the spec admits `term()` beside `t:BeamMCP.Connectome.Canonical.scheme/0`.

## [0.8.0] - 2026-09-19

The quiet minor: **no public entry added, removed, renamed, hidden or changed in arity**:
`docs/public-api.txt` is line for line `0.7.0`'s, `release_markers!("0.8.0")` wrote nothing,
and the census holds an empty Unreleased section to that. No wire byte and no envelope byte
moves. Instruments and pages only, below. This is the "full minor release unchanged" the
README names as `1.0.0`'s condition for the public API; `1.0.0` follows once it has stood.

### Changed: instruments (no public entry moves)

- **The gate diffs `docs/public-api.txt` against `origin/main`** (a sixteenth step,
  `baseline`; `tools/baseline_diff.sh`, probed by `tools/probe_baseline_diff.sh`): a public
  entry's line deleted by hand, or a `since=`/`deprecated_since=`/`removed_in=` marker arriving
  with a release number not above the CHANGELOG's highest heading (one it lists, or a phantom
  between two releases) is a FAIL. The census reads the tree
  alone and passed both edits green (a review lane measured it); this step reads git. Where
  `origin/main` does not resolve the line says so and is not evidence.
- **The pull-request summary waits for running legs** on a body edit (`tools/ci_legs_verdict.sh`,
  polling the head SHA's leg check runs until each is completed, bounded at 20 minutes, a
  failed API read a poll spent rather than a verdict, probed offline by
  `tools/probe_ci_legs_verdict.sh` with a scripted `gh`): an edit during a synchronize run no
  longer fails on null conclusions and blocks the merge beside a later green.
- `tools/probe_gate_honesty.sh`'s "other steps not pass" count reads `pass (<detail>)` as pass
  (it counted every detailed line: 7 of its 13 names on a green gate, 10 of the 16 the gate
  prints now; 0 now).

### Changed: pages (copy)

- `docs/governance.md`'s Scorecard table carries the check's own figure beside each row
  (read 2026-09-19; aggregate 7), with the rule behind each low one (Maintained is 0 for any
  repository under 90 days old; Signed-Releases and Packaging read GitHub Releases and a
  publishing workflow, neither of which a Hex release has), and two rows the first result
  added (Packaging, CII-Best-Practices).
- `docs/provenance.md`'s example commands name `0.7.0`; `docs/connectome-canonical.md`'s
  `schema_version` history no longer says `0.6.0` "carries this note".

## [0.7.0] - 2026-09-19

The signer seam, and nothing else: three public entries added: `BeamMCP.Signer` (the
behaviour, `c:BeamMCP.Signer.sign/2`), `BeamMCP.Signer.None.sign/2` and
`BeamMCP.Connectome.Canonical.signature/3`, the last intentional addition to the public API
before `1.0.0`. **No break**: no public entry is removed, renamed or hidden, no wire byte and
no envelope byte moves. The signer that holds a key is the separate package `beam_mcp_signer`;
this package does not depend on it. The road from here, as `UPGRADING.md` states it: `0.8.0`
is a quiet minor in which no public entry is added, removed, renamed or hidden; `1.0.0`
follows once that minor has stood.

### Added: the signer seam: one behaviour, one no-op, one call site; the key stays outside

- **`BeamMCP.Signer`** is a behaviour with exactly one callback, **`c:BeamMCP.Signer.sign/2`**:
  `sign(canonical_bytes :: binary(), opts :: keyword()) :: {:ok, binary()} | {:error, term()}`.
  Bytes in, signature out, nothing else: two arguments with those names, and a census pins
  the module, the callback, the arity and the names, so any widening is a visible act
  (decided as the whole point of the seam: signing bytes publishes nothing about who decides
  what; a richer callback would).
- **`BeamMCP.Signer.None.sign/2`** is the one implementation in this package and signs nothing:
  `{:error, :no_signer}`, whatever the bytes and options.
- **`BeamMCP.Connectome.Canonical.signature/3`**, `signature(graph, signer, opts)`, is the one
  site that calls a signer: it encodes the graph with `encode/2`, hands exactly those bytes to
  the host-supplied module with the options as the host gave them (this package reads only
  `:algorithm` from them), and returns `{:ok, %{algorithm: algorithm, signature: signature,
  signer: module}}`. **The envelope's bytes do not move**; a signature sits beside them, never
  inside, and every golden and verifier is untouched. Refusals: the encode's own; a module that
  is no signer, `{:error, {:signer, {:not_a_signer, module}}}`; the signer's own error under
  `{:signer, reason}`; a non-binary answer, `{:signer, {:not_a_signature, x}}`; a signer that
  raises, raises.
- **The reference signer that holds a key is the separate package `beam_mcp_signer`**
  ([github.com/ScriptKittyOS/beam_mcp_signer](https://github.com/ScriptKittyOS/beam_mcp_signer)):
  `BeamMCP.Signer.Ed25519`, Ed25519 through OTP's `:crypto`, the 32-byte private key handed in
  by the host under `opts[:private_key]` on every call and read from nowhere else: no
  environment variable, no file, no application config. A host that wants signatures adds that
  package and attaches the module; this package does not depend on it and never will. This
  package still holds no key and calls no signing primitive; `docs/will-not-implement.md` entry 3, `docs/crypto-posture.md` and the threat
  model now say "makes no signature of its own" and name the seam, and the no-signature
  census pins it instead of forbidding it: red first on the tree without the seam, then red on
  each plant: a third callback argument, a renamed argument, a second `def sign`, a
  `:crypto.sign` call, a second signer call site, the no-op answering `{:ok, <<>>}`, and,
  after review, a second behaviour of the seam's shape, a widened return, a `def(sign(` and a
  hidden callback on an allowed behaviour.

## [0.6.0] - 2026-09-19

Everything since `0.5.0`, entry by entry below: the wire hardening that followed the threat model
(the stdio loop and JSON nesting fixes, the HTTP body read deadline, the HTTP/2 control-frame
residue bounded by a connection deadline), the threat-model page itself, the hash-agile
canonical envelope, then the install-floor work (slices 022–028): the OTP floor at compile
time, the CI matrix, the dependency audit, build provenance, the security policy, the
instruments, the tracer in its own trace session, the API-stability policy with the public
surface pinned; and governance, the export-control statement and REUSE compliance after it.
**One documented break at the minor**, in the exported bytes: the canonical envelope names its
algorithm and `schema_version` is `3` (its entry below, with the how-to-tell sentence). **The road from here,
as `UPGRADING.md` states it:** `0.7.0` carries the signer seam (`BeamMCP.Signer`, a behaviour
added to the public surface, and no authority), the last intentional addition to the public
API; `0.8.0` is a quiet minor in which no public entry is added, removed, renamed or hidden;
`1.0.0` follows once that minor has stood.

### Added: an export-control statement, and REUSE compliance by the specification's own tool

- **The README's "Export control" section** says, for the compliance reader, what the package
  is (public, Apache-2.0, on GitHub and hex.pm; no encryption; one SHA-2 digest site, SHA-256
  default and SHA-384/SHA-512 by option, for integrity hashing; no key material) and the
  maintainer's reading of 15 CFR 734.7(a)(4) (published software is not subject to the EAR),
  with 734.7(b) and 742.15(b) named for why the encryption exception does not reach a digest-only
  library, with 772.1's definitions of "cryptography" and "encryption software" named; it says
  what its own code contains and that the optional HTTP dependencies are the integrator's; it
  makes no ITAR classification conclusion. It says it is not legal advice and has not been
  reviewed by counsel; that sentence stays until one has. A census (`test/beam_mcp/export_control_test.exs`) holds every claim
  about the package to the code and refuses the stale citation the first draft carried
  (740.13(e) is "[Reserved]" in the current eCFR).
- **The tree is REUSE-compliant by `reuse lint`** (REUSE Specification 3.3), not only by the
  gate's header check: `REUSE.toml` annotates the slice archives, the two scripts that write or
  plant header text mark those lines for the tool, and CI runs the pinned tool over the whole
  tree in the conformance job. Measured before: four "invalid expressions" (two scripts'
  string literals, and the bare licence-identifier tag quoted with nothing after it in two
  archived files, one of them headered) and 198 archive files without information; after: 0
  and 648 of 648. (The tag is not spelled here for the same reason.)

### Added: governance and succession stated as they are; the Scorecard measured; the workflows pinned

- **`docs/governance.md`** says who decides (one maintainer, an org-owned repository, no
  second reviewer), how every change lands (a pull request under the ruleset, the fifteen-step
  gate on three pairs, review by tier, the merge word), and, check by check, what the OpenSSF
  Scorecard reads of it: which checks this project keeps, which it cannot (one maintainer
  cannot approve their own pull request) and which it has decided against (no CodeQL, no
  GitHub Release beside the Hex release), so a low mark reads as the decision it is.
- **`docs/succession.md`** says the bus factor is one, what survives the maintainer (the
  org-owned repository, the Hex releases, the attestations, the promises written in the tree),
  what does not (write control over the repository if the one owner's account is lost; the
  private records; the off-account archive is **not in place**, said, not promised), and the
  five things a successor needs, the Hex owner account named.
- **`CODEOWNERS`** names the maintainer for every path.
- **The Scorecard runs** (`.github/workflows/scorecard.yml`) on every push to `main` and once a
  week, publishing to the OpenSSF API and to the code-scanning tab; least privilege, pinned.
- **Every workflow action is pinned by commit SHA with its version beside it** (a tag can be
  moved), and every workflow declares top-level `permissions:` with no write; the two jobs
  that write hold it at the job, and no other job does. A census
  (`test/beam_mcp/governance_test.exs`) holds the pins, the top-level permissions (a
  `write-all` included), which jobs may write, CODEOWNERS and the pages' stated facts on
  every push; red first on the tree as it was (seven failures: no CODEOWNERS, no pages, two
  workflows unpinned and without permissions).

### Added: the API stability policy, the public surface pinned, and an upgrade guide

- **`docs/api-stability.md`** says what a `~>` pin can rely on: public is what ex_doc lists
  (`@moduledoc false` and `@doc false` are the private surface); `0.x` breaks land at the
  minor and say so; from `1.0.0` semantic versioning; a deprecation runs in three steps
  (`@deprecated` with the replacement already shipped, three minors of warning, removal on
  the record; on `1.x` the removal is in a major, and the release step refuses any other
  number), and a docs-hidden flip is a removal.
- **`docs/public-api.txt`** is the surface itself, one line per function, macro, callback or
  type with its default-argument count (26 modules, 128 entries at this writing), written
  by a command from the compiled application that adds, deprecates and removes lines' markers
  itself (`since`, `deprecated_since`, `removed_in`: a release number, or `Unreleased` until
  the release writes its number in) and never deletes a line. It ships in the tarball.
- **A census test holds the surface to the record**
  (`test/beam_mcp/public_api_census_test.exs`): a documented public entry may change
  only if, in the same change, the baseline moves, this file's Unreleased section names the
  exact `Module.name/arity`, and the kind's condition holds, with no OR between the kinds.
  Shown red before it was trusted, with the baseline unchanged: a public function deleted,
  renamed, hidden, a default argument dropped; with the baseline moved and this file silent;
  with a sibling deprecated instead; with this file naming it but the `@deprecated` first
  added in the same change; with the `0.x` sentence but no BREAKING heading or no how-to-tell
  sentence; on a `1.x` tree with two minors or with the `0.x` sentence; and each half of a
  deprecation without the other. Green: three minors of `deprecated_since` on the tree, or
  (`0.x` only) a bullet that says *documented break at the minor* under a BREAKING heading
  with the how-to-tell sentence. From this release a break's heading says BREAKING and its
  section carries that sentence; the census holds the Unreleased section to it. The rule is
  one pure function, run on the tree and on literal fixtures, so every path is held on a tree
  that has no deprecation yet; twenty mutants on it, twenty killed.
- **`UPGRADING.md`**: every `0.x` break so far in one table, the rule for moving a minor, and
  what `1.0` will ask (today: nothing beyond the minors, since no entry is deprecated).

### Changed: the connectome tracer runs in a trace session of its own

- **`BeamMCP.Connectome.Tracer` sets everything inside one OTP trace session**
  (`:trace.session_create/3`, OTP 27) whose tracer is the tracer process, and every clear is
  one `:trace.session_destroy/1`. What that changes for a host: a process the host already
  traces under its own tracer is traced by the session too, so its calls are edges (the
  legacy tracer skipped such a process silently: one tracer per process); a host's own
  pattern on a module the tracer names is neither fed by the tracer's pattern nor touched by
  its clear; the `processes:` refusal for a host-traced pid is gone (a name registered to a
  port, or whose holder exited between the check and the start, is the `init_failed` cause
  that remains); and nothing is left behind on any exit path: the double-kill window the
  observed page used to name closes by physics, since a session whose every handle is gone
  is destroyed by the BEAM. The public running term `{BeamMCP.Connectome.Tracer, :running}`
  and its stale, forged and malformed cases no longer exist; `stop/0` reads the tracer's
  claim (the flag and the session handle) and nothing else. The legacy `:erlang.trace_info/2`
  view does not show a session's settings: a host reading it finds none of the tracer's.
  Measured before the design, on OTP 28.1.1: both tracers receive a host-traced process's
  call; a host's legacy pattern and flags survive the session's destroy; the last holder of
  a handle dying destroys the session within 20 ms; a dead tracer's session still held keeps
  its patterns (the BEAM drops its flags) at a cost per call from the baseline's order to 2.4
  times it; a `:send` trace copies the sent term into the tracer's mailbox at its size (16 MB
  for a million-element list), said on the page now. 22 tracer mutants, 22 killed on the tree that ships; four
  equivalent-by-physics mutants removed as code with the reason.
- **The OTP floor's reason is now one number.** OTP 27.0's `trace` module is the hard
  requirement and 27 is the oldest supported release; `mix.exs`'s raise text, the README and
  the floor test say so (the previous reason, the keyed `process_info` read of OTP 26.2, put
  the hard requirement one major below the floor).

### Fixed: a tracer duration beyond the BEAM's timer range is refused, not accepted and ended at once

- **`max_duration_ms` above 4 294 967 295** (the largest timeout a `receive … after` takes)
  is `{:error, {:invalid, :max_duration_ms, value}}` now. It used to answer `{:ok, pid}`: the
  companion's deadline is that `after`, so it raised `:timeout_value` on its first
  instruction and the tracer left `{:shutdown, :companion_gone}` with an error log, having
  traced nothing. Found while measuring the session build; red first.

### Added: opt-in git hooks that run the gate

- **`tools/install-hooks.sh`** points a clone's `core.hooksPath` at the tracked `tools/hooks/`:
  `pre-commit` runs `tools/gate.sh` on the tree about to be committed, `commit-msg` reads the
  message through `tools/text_terms.sh` before the commit exists. Opt-in, once per clone,
  `--uninstall` to undo; `git commit --no-verify` remains git's own bypass. A probe
  (`tools/probe_install_hooks.sh`) drives a scratch repository through install, a red gate
  refused, a green one landed, a term refused, the bypass, uninstall, and a hook that is not
  executable refused by the installer.

### Added: the instruments: Dialyzer in the gate, a mutation harness that names a compiler kill and scores in scope, the pull-request body held to the gate's terms, and the gate pinning its own environment

- **Dialyzer is the gate's fifteenth step**, on the OTP binary, with a PLT under `_build`
  keyed by the OTP/Elixir pair and the lock, built cold once per machine (about a minute
  here; 84–107 s on a CI runner, once per cache key) and cached in CI; the analysis is a few
  seconds. Zero warnings on OTP 27, 28 and 29. What it found on the way: three opaque-`MapSet`
  warnings in the reachability DFS that were Dialyzer's known false positive; the DFS's
  `seen` set is a plain map now, the same set with nothing opaque.
- **The mutation harness** (`tools/mutate.sh`) reads a compilation failure as
  `COMPILER-KILL -- not a kill` (a mutant that orphans a symbol under `warnings_as_errors`
  used to read like a kill), and `SCOPE=derived` scores against the test files that name the
  target's module, re-scoring a survivor against the whole suite before calling it one: a
  tracer score in seconds, with no survivor bought by the speed-up. A probe plants both.
- **The pull-request body** is held to the same terms as commit messages (an attribution
  trailer, a session link, a board id, a consumer's name), by a CI job that reads it from the
  event; the terms live in one script, `tools/text_terms.sh`, that the gate's `messages` step
  reads too.
- **The gate pins its own environment** (`MIX_ENV`, `MIX_BUILD_ROOT` unset at the top): an
  inherited value had turned two steps red for reasons that were not the tree's. Record mode
  for the bench counts a breach only when the verdict is the script's last line; the audit
  prints hex's stale-ignore warnings after a pass; the provenance and security-policy pins
  are held wider (a 404 on a tag, a fake `gh`, a reflow, a fifth severity row, an older row
  marked supported); a beam holding a different module than its name has its own test.

### Changed: the security policy names severity in the package's own terms, the CVE path, and what it does not claim

- **`SECURITY.md`** gains a severity rubric (four levels defined by what a defect lets a client
  do to the embedding host (reach dispatch past the advertised schema; be served under an
  undeclared revision; exceed a bound with a stated workaround; a wrong code or message), each
  with the fix window intended at assessment) and the CVE path: advisories publish from this
  repository's GitHub Security Advisories, GitHub is the CNA, and a published advisory reaches
  OSV, the source hex.pm fills its registry advisories from and `mix hex.audit` reads, so a
  consumer's own audit shows it. The policy says it
  claims no regulatory status. The intake (private advisory form), the 7-day and 30-day
  commitments and the supported-versions table are unchanged and now held to the tree by a
  test: the intake is derived from `mix.exs`'s source URL and the table's row is the shipped
  minor. **The policy ships**: `SECURITY.md` is in the Hex tarball and among the docs pages,
  and names the maintainer's address for a report that cannot go through the advisory form.

### Added: the release tarball is attested, and the attestation binds to the checksum hex.pm shows

- **Build provenance on every release tag** (`.github/workflows/provenance.yml`): CI builds the
  Hex tarball, attests its SHA-256 with GitHub's build-provenance attestation (SLSA provenance,
  Sigstore-signed, pinned action), verifies the attestation against the tarball it built, and
  then against the bytes hex.pm serves for that version, downloaded fresh, so the assertion is
  about the published tarball, and on a tag a tarball hex.pm does not serve is a failure. The
  owner tags and publishes; the workflow attests and never publishes. `docs/provenance.md` says
  how to verify (`gh attestation verify`, gh ≥ 2.49) and how to reproduce the bytes.
- **The release tarball is built one way on every machine** (`tools/release_tarball.sh`): a
  working-tree `mix hex.build` carries that machine's file modes and a directory's readdir
  order (one commit gave three checksums on one day, measured), so the script `git archive`s
  the ref with `tar.umask=022` (every file `644`, tracked files only) and `mix.exs` names its
  `files:` as globs (sorted order). The same commit built on ext4 and on tmpfs gives one
  tarball; a test pins the structure. The outer tarball's SHA-256 is the "Package checksum"
  hex.pm records, so the attested subject is what the package page shows. A release verifies
  when it was published with the script (`--publish`); `0.5.0` and earlier were built from
  working trees and carry no attestation.

### Added: the dependency audit is a gate step, and an answer hex gives without the registry is not a pass

- **`audit`, the gate's fourteenth step:** no retired package and no package with a security
  advisory in `mix.lock`. It runs `mix hex.audit` (built into Hex, no dependency of this
  package), whose advisory feed is OSV's (each advisory carries `api.osv.dev/v1/vulns/<id>`,
  with CVE and GHSA aliases; the EEF CNA's ids), so the one call is the retirement audit and the
  OSV audit. Findings a project ignores by Hex's `ignore_advisories` / `ignore_retirements` come
  back from hex as "Ignored" sections and are printed after the pass line, so a pass over an
  ignore is never silent. Red first, in a throwaway consumer carrying a retired, advisoried
  release; a tracked probe keeps that plant outside the tree.
- **Hex answers from its cache when it cannot reach the registry, and exits 0.** With the
  registry unreachable it prints "using cache instead" per package and then "No retired or
  security advisory packages found"; in its own offline mode it prints nothing at all. The step
  forces online mode and reads those lines, and refuses either as a measurement: locally the
  line reads NOT MEASURED and the gate does not fail (a contributor offline is not wrong); in CI
  every leg requires the measurement and a cached answer fails the gate.

### Added: the CI gate runs on three OTP/Elixir pairs, so the floor is a measurement

- **The CI gate is a matrix:** the floor pair (OTP 27 / Elixir 1.17, the oldest pair the
  compatibility table lists for OTP 27), the pinned pair (28 / 1.18, `.tool-versions`' line)
  and the head pair (29 / 1.20, the newest listed). The floor leg is what turns "beam_mcp
  supports OTP 27" (the compile-time floor above) from a sentence into a measurement; until it
  ran, the floor was a claim about a release nobody had run the suite on. `mix format` is
  measured on the pinned leg only: the formatter changes between Elixir minors, so on the other
  legs the gate's format step reads NOT MEASURED rather than passing on a program that never ran
  or failing a tree that is not wrong. The bench step's thresholds are enforced only where the
  machine is known (the maintainers'), and on a CI runner the figures are recorded beside them
  (a draw over its ceiling reads OVER, never red): on a shared runner the same code measured
  129–261 ms against a 245 ms ceiling, so there the step measures contention, not the code. A
  bench script that crashes still fails the step everywhere.
- **What the legs found, fixed at the source:** on Elixir 1.20 the test-only h2c client's frame
  parser used a variable bound outside a match inside `binary-size` without the pin (now
  `^len`); on OTP 29 the stdlib gained a `graph` module, so the atom `:graph` (a key in this
  package's maps) names a module there, which the package-reach census now knows; and OTP
  29.1's xref crashes on a beam stripped of debug information instead of refusing it, so the
  declared builder now classifies such a beam itself, by its own `Dbgi` chunk, before xref sees
  the file: one `:beam_lib.chunks/2` read, the same answer on every release. The censuses that
  pinned one compiler's spelling (a struct's own `__struct__/1`, `String.to_atom/1`'s inlining,
  what `quote` compiles to, and Elixir 1.20 reaching `:re` directly for `Regex`, required
  there, refused on the compilers that do not inline it) now say what they mean on all three.
- **The sidecar's float placement is measured on the floor.** `docs/connectome-canonical.md`
  said the sidecar raises on an OTP older than 25; no such release can compile this package
  (the floor is 27), so the sentence now says what is true: every release the package runs on
  has `:short`, and the thirteen placement examples run on OTP 27, 28 and 29.

### Changed: the OTP floor is enforced at compile time, with its reason; the Elixir bound made coherent with it

- **Erlang/OTP 27 is the floor, and a below-floor build now fails to compile** with a message
  that names the floor, the version found and why. Mix has an `elixir:` requirement but none for
  OTP, so `mix.exs` reads `:erlang.system_info(:otp_release)` at `project/0` and raises below
  27, rather than compiling and failing later in a way that looks like a defect here. The
  reason travels with the number, in the message and in the README's "The OTP floor" section,
  pinned equal by a test: OTP **26.2** added the keyed `:erlang.process_info(pid, {:dictionary,
  key})` read the connectome tracer depends on (one claim key, 2 µs, against copying the whole
  dictionary, up to a millisecond on a loaded tracer, measured), so 26.2 is the hard
  requirement; 27 is the oldest release this project supports. At the time of this entry the
  suite ran on OTP 28 only; the CI matrix (the entry above) has since measured it on 27 and 29.
- **`elixir: "~> 1.17"`, from `"~> 1.15"`.** Elixir 1.15 and 1.16 support OTP 24–26 only, and
  1.17 is the oldest Elixir that supports OTP 27, so the two stated minimums are now one
  coherent pair: Elixir 1.17 on OTP 27. No consumer is admitted or refused that the OTP floor
  did not already decide: Elixir 1.15/1.16 are not supported on OTP 27, and Mix only warns on
  a dependency's `elixir:` mismatch whereas the OTP guard is a hard stop, so this is a
  statement made true, not a requirement raised.

### Added: the HTTP/2 control-frame residue is bounded in duration by a connection deadline

- **`connection_timeout:` on `BeamMCP.Transport.HTTP`**: a positive integer of milliseconds,
  default twice `:read_timeout`. Over HTTP/2 a stream held open by control frames alone (a
  WINDOW_UPDATE, or a HEADERS without END_STREAM) cannot be ended from outside the adapter
  (the residue the slow-client threat-model row records), but its **connection** can. When a
  body read has been blocked for the connection deadline and nothing else on the connection is
  still within its own body deadline, the whole connection is closed with a `GOAWAY` the client
  can read: an OTP `GenServer.stop` on the socket handler (found by the `handle_shutdown/2`
  callback it exports, not by an adapter name), which runs the handler's own orderly
  termination: `GOAWAY(NO_ERROR)`, then the socket closed, not a reset. Measured: a stream
  pinned by control frames for three seconds under `connection_timeout: 600` is closed at
  ~605 ms, where without the bound it lived as long as the frames came (~3.34 s). So the
  residue is bounded in duration by this option and in count by `http_2_options`'s
  `max_concurrent_streams`; `http_2_options: [enabled: false]` still removes HTTP/2 whole.
- **The cost is per connection, and stated:** the client's other streams still open on the
  connection end with the `GOAWAY`. A legitimate stream that already answered is unharmed; one
  still in flight when the close fires dies with it, so a host multiplexing streams that outlive
  one body read raises `connection_timeout`. The default is twice `read_timeout`: one for the
  body to arrive, a second before a still-blocked read is taken for a hold rather than a slow
  arrival (the read loop answers slow arrivals per DATA frame within `read_timeout`).
- **How to tell whether you are affected:** a host that never faced this residue (no HTTP/2, or
  clients that always complete or abandon a body) sees no change. A host that ran HTTP/2 and
  had connections pinned by control-frame floods now sees them closed with a `GOAWAY` at the
  connection deadline rather than held until the client stops. The two per-stream residue tests
  stay, carrying a high `connection_timeout` so the connection bound does not close them first;
  they are the offer that fails the day `Bandit` bounds the stream itself.


### Changed (BREAKING, the exported bytes): the canonical envelope names its algorithm; `schema_version` 3; SHA-384 and SHA-512 by option

- **The algorithm is in the bytes.** A canonical envelope carries a fourth top-level member,
  `"algorithm"`, right after `"schema_version"`: `"sha256"`, `"sha384"` or `"sha512"`, and its
  hash is that digest over exactly those bytes, so a verifier reads the algorithm from what it
  holds (`docs/connectome-canonical.md`, rules 1 and 9, with the worked example under all three;
  `docs/connectome.md` defines the three names). The diff record gains the same member (its
  keys sort, so it comes first; `docs/connectome-diff.md`). **`schema_version` is `3`** on the
  graph, on the diff record and on the sidecar (which follows the graph's version and names no
  algorithm, since it is never hashed), and `BeamMCP.Connectome.Graph.new/1` refuses `2` as it refused
  `1`; bytes are produced and hashed here, never re-imported. **Breaking for a consumer that
  parses the envelope with a fixed member list**; nothing else about the layout moved.
- **SHA-256 stays the default, indefinitely; the other two are an option, never a constant.**
  `algorithm:` on `BeamMCP.Connectome.Canonical.encode/2`, `hash/2`, `hash_hex/2`,
  `hash_value/2`, on `BeamMCP.Connectome.Diff.encode/2`, `hash/2`, `hash_hex/2`, and in
  `BeamMCP.Connectome.Surface`'s host options; anything outside the three is refused by
  `ArgumentError` naming it, before a byte is written. The digest is computed at one site under
  `lib/`, with the algorithm a variable; the key-holding census now pins one site, not two.
  The wire's `tools/call` result keys the hex by the algorithm's name: `sha256` as before under
  the default, `sha384` or `sha512` when the host chose one.
- **A verifier holding 0.4.0 or 0.5.0 bytes** (`schema_version` 1 or 2) hashes them, unchanged,
  with SHA-256 and compares; those bytes name no algorithm, and at those versions the digest is
  SHA-256 by the page's rule; published hashes stay verifiable forever. The canonical page's
  *Versions* section says so in full, and 0.5.0's goldens are kept in the tree and verified that
  way by a test.
- **Two pages:** `docs/crypto-posture.md` (one primitive at one site; three digests named in the
  bytes; no key, no signature; the seam for a signing package) and `docs/fips.md` (what a
  FIPS-mode host needs: a `crypto` built against a validated OpenSSL FIPS provider,
  `application:start(crypto)`, `enable_fips_mode/1` or `fips_mode: true`; and that this
  package enables none of it and cannot, by census).
- **Fixed on the way: the `.app` now requires `crypto`.** It did not; an HTTP host had it only
  through `plug` and `bandit`, both optional, and a stdio-only release built from the `.app`
  would have had no `:crypto.hash/2` at all. Found by writing the FIPS page's sentence about it
  and reading the built `.app`; pinned by a test that reads the `.app`.
- **How to tell whether you are affected:** a consumer that verifies by hashing the bytes it
  holds is not: the member is under the hash like every other. A consumer that parses by
  position or by a fixed member list meets the member in three artefacts, each differently:
  the **graph envelope** carries `"algorithm"` at the second position (the order is fixed);
  the **diff record** carries it at the first (its keys sort); the **sidecar** carries no
  member at all and moves its `schema_version` from `2` to `3` with the graph's; a consumer
  gating the sidecar on `2` refuses it. `schema_version` is `3` in all three. A host that
  passes nothing gets `sha256` everywhere it did. Latency stays out of the signed envelope,
  by decision: it is a measurement of one machine on one day, not a property of the graph,
  and lives in the unsigned sidecar as before.

### Added: the HTTP body read deadline is the Plug's option, and its default is a chosen number

- **`read_timeout:` on `BeamMCP.Transport.HTTP`**: one whole-body deadline, this package's
  own. The body is read in pieces against one monotonic clock, each read given what remains, so
  a client that has sent its headers and then drips the body is answered `408` when it lapses,
  however many bytes arrived and however the adapter splits the reads. Measured through a real
  `Bandit` listener: `408` at 300, 301, 327 ms for a 300 ms deadline and 1,500, 1,500, 1,501 ms
  for 1,500 ms. The default is 15,000 ms (the number the transport has been running under),
  but chosen now, with its reasoning beside the constant: for two releases this package passed
  no `:read_timeout` and the value in force was `Bandit`'s default for such a call, which the
  README called "inherited from the server"; a review lane read `Bandit` and `ThousandIsland`
  and found no server option for the body read, so nobody had chosen it and no host could
  change it. And the adapter's `:read_timeout` is a per-read clock, not a whole-body one.
  Three ways, each measured by a lane and each closed: a cap-sized body is two reads and got
  two deadlines (1,909 ms for 1,000); a chunked body is read chunk by chunk, each on its own
  clock, and a client sending one byte per chunk was served after 43 s under the 15 s default,
  so **`transfer-encoding: chunked` is refused with `411` before the body is read** (an MCP
  request is one complete JSON message under a 1 MiB cap; no MCP client this package has been
  run against sends one); and over HTTP/2, which `Bandit` serves on the same listener, the
  reader gathers DATA frames on a per-frame clock and a one-byte-per-frame drip of a valid call
  was served after 20 s under a 300 ms deadline; now the reader is asked for less than one
  frame, so every DATA frame, an empty one included, returns to the deadline's clock (a stream
  kept open by control frames alone is held by the adapter's own wait past the deadline; the
  threat model states it, with the cost). Over HTTP/2 every refusal issued before
  the body is read had carried `connection: close`, a malformed response there (RFC 9113), and
  an HTTP/2 client saw a stream reset in place of the `403`, `405`, `413`; the header is
  HTTP/1.1's now and the refusal arrives. A value that is not a positive integer is refused at
  `init/1` by name. The threat model's slow-client row moves from delegated to bounded, with
  the tests, and a row for the undeclared length joins it. **How to tell whether you are
  affected:** a host that passes nothing sees the same 15 s it always had, now enforced as one
  deadline. Two things change on the wire and in the log: the `408` was `Bandit`'s bare status
  line with no body and is now this package's JSON-RPC refusal (`-32600`, the deadline named)
  with `connection: close` over HTTP/1.1; and the adapter's error-level log line at its read
  timeout (`Bandit.HTTPError Read timeout`) no longer fires, because the deadline is no longer
  the adapter's; a host alerting on that line loses the signal, and nothing is written for a
  `408` or a `411`. A client whose author sent a chunked body gets `411` until it sends a
  `Content-Length`.

### Added: the threat model, package-wide, with the wire bounded vector by vector

- **`docs/threat-model.md`**: who is trusted for what (the host for everything, the client on
  the wire for nothing, the node for everything by physics, this package for holding no tool,
  key, signature, session, authority or client) and the wire vector by vector, each
  **refused**, **bounded** or **delegated** to the HTTP server or the host by decision, with the
  test that enforces it by path and by name and the OWASP entry it answers to (the *OWASP Top 10
  for Agentic Applications for 2026*, published 2025-12-09; the 2025 LLM Top 10, by edition,
  read from the source). It extends the tracer's threat model shipped in 0.4.0 rather than
  replacing it: an adversary executing code inside the same node stays out of scope, now for
  every module, with the reason; prompt injection through tool results is the host's
  (LLM01:2025): this package carries bytes and never reads them. A federation section states
  the trust domains a merge would cross (attribution, identity, signs, integrity in transit,
  the peer as a client), so the seam is designed against them. Where the Plug goes in a host's
  pipeline: ahead of `Plug.Parsers`, or its path excluded; behind the parsers every request is
  `-32700 Parse error: empty body` (measured). A census holds every citation on the page to a
  test in the tree, the discipline the will-not-implement page is held by. Two things the page
  corrects in the README on the way: the body read's 15,000 ms is `Bandit`'s default for a
  `read_body/2` call that passes no timeout (which is what this package passes) and not a
  server option a host can set; and the 12,000-in-flight measurement is dated to its record
  (2026-09-07).
- **JSON nesting is bounded before the decoder runs, on both transports.** The 1 MiB body cap
  bounds how deep a body can nest but not what decoding it costs: a 1 MiB body nested 524,288
  levels deep was decoded in full (79–96 ms and a 38 MiB heap for one request, about 36× the
  body) and refused only afterwards by its shape. `BeamMCP.JSON.decode/1`, now the one place
  the wire's JSON is read, walks the bytes once (brackets outside strings, escapes honoured)
  and refuses a body nesting past **64 levels** with `-32600` "Request body nests deeper than 64
  levels" (`400` over HTTP with the connection kept, since the body was read; the same object on
  stdio), building nothing: the worst body under the cap is refused in microseconds. Sixty-four:
  a request is three levels deep before the host's data begins, and nothing in the conformance
  suite or this package's tests comes near it; the number is a constant, for the reason the body
  cap is, and it is pinned by bytes (64 admitted, 65 refused, as literals) after a review lane
  moved the constant to 8 and the suite stayed green.
- **A repeated key in the body is refused, on both transports.** Jason keeps the first of two
  equal keys; most other parsers keep the last, so a hop in front of this server that routed
  on the last `"name"` while this server executed the first was two sources of truth inside
  one body: the disagreement the header–body match exists to close, reopened (found by a
  review lane driving the wire). Now a body that repeats a key in any object, at any depth, is
  `-32600` "Request body repeats a key: duplicate key \"name\"" (`400` over HTTP). The repeat
  is found in the decoded objects, not the bytes, so `"a"` and `"\u0061"` are one key as every
  decoder reads them. What the bounded decode costs against the decoder alone, by shape: a
  request-sized body 2 µs → 4 µs; a 1 MiB body that is one string 2.0 → 4.0 ms; key-dense
  bodies of 600–900 KB 17–21 → 42–45 ms, the ordered-object decode and a second walk,
  the price of comparing keys after unescaping. **How to tell whether you are affected:** a client
  that nests a body past 64 levels or repeats a key in an object now gets `-32600` naming the
  cause; no field, method or capability moves.

### Fixed: the stdio loop under a hostile line or a host fault

- Four things the threat model's rows claimed transport-wide and a review lane measured false on
  stdio, each red first. **A host fault ended the loop:** a dispatch function, catalog or hook
  that raised, threw or exited took `BeamMCP.Transport.Stdio.run/1` down with nothing written,
  and every request queued behind it was never answered; now it is answered `-32603 Internal
  error` with the request's id, the log line carries arities and never arguments, and the loop
  goes on, as the HTTP transport has always answered `500`. **A line that was JSON but not an
  object got silence** (a string, a number, `null`, `true` were served as notifications); now
  `-32600 Expected a JSON object, got a string` and the like, as over HTTP. **A parse error
  carried `data: inspect(reason)`**: the decoder's struct, with the client's own bytes in it,
  up to `inspect`'s printable limit; now every refusal names its cause in the message and
  carries no data (`-32700 Parse error: body is not valid JSON`; a size refusal `-32600 Request
  line exceeds 1048576 bytes`, the code the HTTP transport's `413` carries, so one vector has
  one code on every transport; it was `-32700` on stdio). **The tail of an over-long line was
  read as the next frames**: refused once at the bound, then the remainder decoded as a fresh
  message and refused again, and a test recorded that as observed; now the rest of the line is
  drained to its newline, byte by byte and never buffered, so the refusal is one line and the
  tail is nobody's frame. **A legacy `Content-Length` frame declaring more than the cap** was
  refused and its body left on the pipe, so a request inside that body was read as the next
  frame and dispatched (a consumer-parse-back lane put a `tools/call` there and watched it
  answer); now the declared body is drained in chunks, never buffered, and the refusal names the
  frame: `-32600 Request frame exceeds 1048576 bytes`. **A header line of that block was read
  with no bound**: a lane sent 64 MiB on one and it was read whole; now every header line is
  read under the line bound, and past it the block and its declared body are drained. **And the
  line itself was held as a list of one-byte binaries**: 46–67 MiB of heap for a 1 MiB line
  (measured); now the line is one off-heap binary and the loop retains none of it; and the
  sampler that pinned it found a second forty: the legacy `Content-Length` check downcased the
  whole line to read a fifteen-byte prefix, 40 MiB of heap per 1 MiB line; now the prefix alone
  (0 MiB sampled). **And the line cap admits exactly 1 MiB:** a line of 1,048,576 bytes was
  refused as exceeding a bound it met, one byte early against the HTTP body and the legacy
  frame; now the byte past the cap is the refusal on all three. A client that sent well-formed
  lines under the cap sees no change.

## [0.5.0] - 2026-09-16

Everything since `0.4.0`, grouped by the change that made it. **What moved on the wire in this
release**, each in its own entry below: three resources methods, two prompts methods and one
pagination cursor added, with the `resources` and `prompts` capabilities they advertise in
`initialize` and `server/discover`; `server/discover`'s result filled to the `2026-07-28`
`DiscoverResult` and a transport's advertised revisions narrowed to what it serves; `Mcp-Name`
required on `resources/read` and `prompts/get` over HTTP; a tuple error reason encoded as an
array and `-32022`'s `data.requested` sent as a string; and one break on the wire: the
request `_meta` read at `params._meta` and refused at the top level. The sign-vocabulary break
is in the exported bytes, not a break on the wire; no 0.4.0 method carried a sign; the
surface that now carries the bytes is new. The two catalog breaks are in the host contract.
**The connectome surface moved nothing:** the five advertising methods were recorded on the
core and through the HTTP transport before `BeamMCP.Connectome.Surface` existed
(`test/fixtures/wire/pre-017.json`), and `test/beam_mcp/wire_recording_test.exs` holds the
same catalog to that recording and the catalog with the surface's entries to the recording
plus exactly those entries, `server/discover` identical. No capability is claimed that the
specification does not define; the census under `test/beam_mcp/boundary/` holds that.

### Added: the connectome on the wire, as the host chooses; multi-round-trip requests named out

- **`BeamMCP.Connectome.Surface`**: three read-only resources (`connectome://declared`,
  `connectome://observed`, `connectome://diff`) for a host to put in its own catalog, and
  `call/2` for the one `:observe` tool a host that exposes tools only writes itself (the package
  holds no tool, by the will-not-implement page's entry 11; the spec to copy is in the
  moduledoc). Each answers the canonical bytes of the graph, **byte-identical to the file
  export** (`BeamMCP.Connectome.Canonical.encode/1`; the diff record
  `BeamMCP.Connectome.Diff.encode/1`), and nothing else; the tool carries the bytes verbatim
  under `bytes` in its structured content with their SHA-256 beside them, so a client verifies
  without re-encoding (its text content is the server's rendering of that map, as for every
  tool). The host's `read_resource/1` and dispatch delegate to `read/2` and `call/2` with
  `declared:` (the builder's options), `observed:` (the collector's name) and `window:` (the
  consumer's map); a missing one is refused by name, a collector not started is `:not_started`,
  a build refusal is the builder's verbatim. Read-only by construction and by test: the
  collector's rows and the package's persistent terms are compared before and after and held
  equal (the tool's own call is a dispatch, which a running collector records like any other).
  **Nothing else on the wire moves:** a recording of `server/discover`, `tools/list`,
  `resources/list`, `resources/templates/list` and `prompts/list`, on the core and through the
  HTTP transport, taken before this change and kept in the tree, is what the same catalog still
  answers, and the catalog with the entries added answers that plus exactly the entries:
  `server/discover` identical as decoded JSON, no capability claimed (`connectome://` is a URI
  scheme, served by the resources primitive). Pagination of a large graph's bytes and
  subscriptions on `connectome://observed` are not here.
- **No Cypher exporter, on purpose.** The canonical bytes load into Neo4j with APOC's JSON
  loader (two statements over `nodes` and `edges`, shown in the Livebook and named on the
  canonical page), and a fourth rendering would be one more surface no hash covers.
- **Multi-round-trip requests are out, by name** (`docs/will-not-implement.md`, entry 12; the
  `BeamMCP.Server` moduledoc): every request is answered completely or refused; the one
  `resultType` written is `"complete"`; `inputResponses` and `requestState` are read nowhere,
  and a request carrying them is served as if it carried neither. A census holds the names
  unread; a nine-case wire test holds the answer unchanged.

### Fixed: a tuple error reason from a host's dispatch is a tool error, not a crash

- A dispatch answering `{:error, {:missing, :window}}` (a tuple reason, the shape this
  package's own refusals take) passed the tuple through to the JSON encoder, whose protocol
  has no implementation for one, and the request crashed. A tuple is now a JSON array on the
  wire (`["missing", "window"]`): in a tool error's `structuredContent.error` and its text,
  and in the `reason` a `resources/read` or `prompts/get` refusal carries as data. Found while
  pinning the connectome tool; any host that returned a tuple reason before got a crash, so
  no working client sees a change.

### Fixed: `Mcp-Name` on `resources/read` and `prompts/get` over HTTP

- The routing table requires `Mcp-Name` on three methods, `tools/call` (`params.name`),
  `resources/read` (`params.uri`), `prompts/get` (`params.name`), and the transport checked
  it on the first alone, from the day that was the only one served; the other two answered
  `200` without the header. Now all three require it and hold it to the body (`400`,
  `-32020` on a mismatch, as for `tools/call`). Found by a review lane; a client that already
  sends the header sees no change.

### Added: the prompts primitive, on the tools' own validation path

- **`prompts/list` and `prompts/get`**, the two request methods the `2026-07-28` schema
  defines for prompts (`completion/complete` is the separate `completions` capability's and
  is not served; `notifications/prompts/list_changed` is not sent: `listChanged: false`). A
  catalog names prompts as `BeamMCP.PromptSpec` structs, each with `BeamMCP.PromptArgument`s,
  in its existing `prompts` list (no new key) and renders them through a new optional
  callback, `get_prompt/2`, required the moment a prompt is listed. **One validation path:**
  a prompt's argument list is derived into a JSON Schema (`BeamMCP.PromptSpec.argument_schema/1`:
  one `string` property per argument, `required` from the flags, nothing undeclared
  admitted) and validated by the tools validator; the arguments reach `get_prompt/2` keyed by
  the declared names, as a tool's reach its dispatch. A caller's argument name becomes an
  atom on neither path, measured over 10,000 distinct keys through both, the tools path's
  stated bound now a test. An unknown prompt, a missing required argument, an undeclared one
  and a reader's `{:error, reason}` are each `-32602` with data; a malformed reader answer is
  `-32603` by name. Messages are `user` or `assistant` with text content only, as for tools.
  `prompts/list` is paginated by `BeamMCP.Cursor` with `prompts_ttl_ms:` /
  `prompts_cache_scope:` (defaults `0` / `"private"`); `prompts/get` is not cacheable. Both
  eras serve both methods. The official conformance suite's `prompts-list`,
  `prompts-get-simple`, `prompts-get-with-args` and `caching` scenarios pass against the
  harness catalog's two text-only diagnostic prompts and leave the baseline; the
  `2026-07-28` suite row is 16 / 37 (12 / 37 after the resources entry below).
- **How to tell whether you are affected:** if your catalog's `prompts` list carried anything
  other than `%BeamMCP.PromptSpec{}` structs (a map with a `"name"`, which the declared
  connectome read as a node name), `BeamMCP.Server.new/1` now refuses the catalog at startup,
  naming the key; rewrite each as a `%BeamMCP.PromptSpec{name:}` and export `get_prompt/2`. An
  empty `prompts` list is unaffected. The declared connectome names a `%BeamMCP.PromptSpec{}`
  node as it named the map.

### Added: the pages ship in the package

- **`docs/` is in the Hex tarball.** The six pages the README links were absent from the
  package: the connectome vocabulary, the canonical bytes, the observed graph and the diff,
  which 0.4.0 rendered on hexdocs and did not ship; and reach and the will-not-implement
  contract, new in this release. Where that showed: hex.pm's package page renders the README
  with each relative link resolved to the package preview
  (`repo.hex.pm/preview/beam_mcp/<version>/<path>`), which serves the tarball's own files (a
  probe of `mix.exs` there answers 200), so every `docs/` link on 0.4.0's page was a 404
  (measured); a consumer with the package on disk (`deps/beam_mcp/` after `mix deps.get`) had
  the same dead paths. On hexdocs the links were already rewritten to the rendered pages and are
  unchanged. Now the pages are in the tarball at `docs/*.md`, so both the hex.pm render and the
  on-disk package resolve them, and a test holds it against the **built** tarball rather than
  the `files:` stanza: every file reachable by a relative link (inline, reference-style or an
  HTML `href`) from the README or CHANGELOG, every tracked page under `docs/`, and every ExDoc
  extra must be in what `mix hex.build` produces. The tarball grows by the six pages over
  0.4.0's 21 entries (the modules other entries of this release add (the reach module, the
  resources primitive's two, the cursor codec, the prompts primitive's two and the connectome
  surface, seven) ship beside them, and the count of them was taken from the built tarball at
  the release, not from this file's history; no byte count is stated: this file ships in the
  tarball). No other entry is added or removed by this change.

### Added: the resources primitive, and one pagination codec

- **`resources/list`, `resources/templates/list` and `resources/read`**, the three request
  methods the `2026-07-28` schema defines for resources (its `resources/subscribe` of earlier
  revisions is gone (`subscriptions/listen` replaced it) and is not served; the capability
  is advertised with `subscribe: false` and `listChanged: false`). A catalog names resources
  and templates as `BeamMCP.ResourceSpec` and `BeamMCP.ResourceTemplateSpec` structs in its
  existing `resources` list (one list, two structs, no key twice, so `capabilities/0` gains
  no key) and reads them through a new callback, `read_resource/1`, required the moment
  either is listed. **One reader advertises and decides
  readability:** a `resources/read` uri is served only when the same list names it or a listed
  template matches it (RFC 6570 `{var}` one non-empty segment, `{+var}` across; no other
  expression is claimed, and a template carrying one, or a bare brace, is refused at
  startup), else `Resource not found` with the uri as data before the reader runs: `-32602`
  under `2026-07-28`, which requires it, and `-32002` under `2025-11-25`, which named that
  code (the modern revision says clients SHOULD still accept it). A `params` that is not an
  object, on either list, is `-32602` by name. A reader's `{:error, reason}` is the same
  not-found code with the reason; a malformed reader answer is `-32603` naming the defect,
  never a crash. Blob contents are raw bytes at the reader and
  base64 on the wire; optional fields the specification leaves out are left out, not sent as
  `null`. Both eras serve the three; `2026-07-28` results carry `ttlMs`, `cacheScope` and
  `resultType` as `tools/list` does, from the new `resources_ttl_ms:` and
  `resources_cache_scope:` options with the same non-permissive defaults. The official
  conformance suite's five resource scenarios (`resources-list`, `resources-read-text`,
  `resources-read-binary`, `resources-templates-read`, `sep-2164-resource-not-found`) pass
  against the harness catalog's three diagnostic resources and leave the baseline; the
  `2026-07-28` suite row is 12 / 37 (7 / 37 when the conformance entry below was written).
- **`BeamMCP.Cursor`, the pagination codec every paginated list shares.** Opaque (a client
  passes it back unchanged), stable (one position, one byte string), URL-safe, typed by its list
  (a cursor from another list is refused by name as invalid params), and **keyed on the item's
  canonical key rather than an offset**, so a list that changes between two pages never skips an
  item that was there before and is there still; `nextCursor` is present exactly when more
  remains. The page size is `BeamMCP.Server.new/1`'s `page_size:` (default 50). Both resource
  lists use it; `tools/list` does not yet.
- **How to tell whether you are affected:** if your catalog's `resources` list carried
  anything other than the two structs (a map with a `"uri"`, say, which the declared
  connectome read as a node name), `BeamMCP.Server.new/1` now refuses the catalog at startup,
  naming the key; rewrite each entry as a `%BeamMCP.ResourceSpec{uri:, name:}` and export
  `read_resource/1`. A catalog with an empty `resources` list is unaffected. The declared
  connectome names a `%BeamMCP.ResourceSpec{}` node as it named the map; a template has no
  `uri` and is enumerated as an unreadable entry, not a node.

### Added: reachability, additive

- **Reachability queries over a connectome graph.** `BeamMCP.Connectome.Reach` answers four
  questions about a `BeamMCP.Connectome.Graph`, the declared one being the point: is there a
  path from an entry to an effect (`reachable?/4`); is there one that crosses none of a set of
  gate nodes (`reachable_without/5`), and when there is, a **witness**: a
  `BeamMCP.Connectome.Reach.Path` whose edges are the input graph's own, in order, so a reader
  checks it against the graph rather than trusting the package; does a gate dominate an
  effect from the entry set (`dominates?/4`, the removal definition itself); and which nodes
  every path to an effect must cross (`mandatory_pass/3`, Lengauer–Tarjan; OTP's
  `:digraph_utils` has no dominator function, so it is written here and held to `dominates?/4`
  by a property over every node of generated graphs). On OTP's `:digraph`, one private table
  per query deleted on every exit; **no new dependency**. Edge kinds and a hop limit are
  constraints; signs are not read. `max_edges:` is the one cap, refused by name; `all_paths/4`
  is refused by name, always: enumerating paths is exponential and no cap makes it a
  question this package answers. `docs/connectome-reach.md` is the contract, with the
  measured cost on the gate's 10 000-edge fixture (a search ~14–21 ms, dominators ~22–24 ms),
  recorded by every gate run (`bench/reach.exs`) and judged by no number.
- **`BeamMCP.Connectome.Edge.kinds/0`**: the edge vocabulary from one site.
- **Nothing on the wire changes.** No method, field or capability is added.

### Added: the conformance harness, and a number a stranger can reproduce

- **`tools/conformance.sh` runs the official MCP conformance suite** (`@modelcontextprotocol/
  conformance` 0.2.0-alpha.11, pinned by exact version) against the HTTP transport with the
  harness catalog in `conformance/server.exs`, for each revision's frozen requirement set, and
  prints **two rows per revision** from the suite's own `checks.json`: suite totals (scored
  scenarios passed / scored, the failures not hidden) and claimed-surface totals (over the
  scenarios whose methods and tool names this package claims). Expected failures are baselined
  per revision with a reason word each; the suite exits 1 on a regression and on a stale
  entry. Measured 2026-09-15: `2026-07-28` 7 / 37 and 5 / 6; `2025-11-25` over HTTP 0 / 30 by
  design (HTTP serves `2026-07-28` only; `2025-11-25` lives on stdio, which the suite cannot
  drive). The README carries the rows with their provenance. Needs Node ≥ 22 and python3.

### Changed (BREAKING): the request `_meta` is read where the schema puts it, `params._meta`

- **A request's `_meta` lives in `params._meta`, and nowhere else.** `JSONRPCRequest` has no
  `_meta` property; `RequestParams` requires one in `2026-07-28`, with
  `io.modelcontextprotocol/protocolVersion` and `io.modelcontextprotocol/clientCapabilities`
  inside it. From `0.3.0` to `0.4.0` this package read the message's **top level** (and its
  own tests sent it there), so a spec-following `2026-07-28` client over stdio had its version
  go unread and was answered legacy-shaped while the server advertised modern; over HTTP the
  transport stamped a top-level `_meta` from the header before dispatch, which masked the
  position for every HTTP consumer (measured: the spec's shape, the old shape and no `_meta`
  at all each got a modern result). Now: the core reads `params._meta`; a top-level `_meta` is
  refused with `-32602`, present with or without `params._meta`; the old position is not a
  compatibility mode, because two accepted shapes would be permanent; a `params._meta` without
  `clientCapabilities` on a modern request is `-32602`; over HTTP the header is matched to
  `params._meta`, nothing is stamped, and a request whose `params._meta` is missing or lacks a
  required field is `-32602` with HTTP 400 (SEP-2575). A notification's `_meta` stays optional,
  and a notification is never answered: one carrying a misplaced or version-less `_meta` is
  served as if bare over stdio, and refused with 400 over HTTP where every POST is checked.
  **How to tell whether you are affected:** if your client puts `"_meta"` beside `"method"` in
  the request object, it now gets `-32602 Invalid params: _meta belongs in params._meta`; move
  it inside `"params"` (`{"method": "tools/call", "params": {"name": ..., "arguments": ...,
  "_meta": {...}}}`) and, for `2026-07-28`, include `clientCapabilities` in it. Over HTTP, a
  client that sent no `_meta` and relied on the header now gets `-32602` with 400; send
  `params._meta` naming the same version as the header. Found by the official conformance
  suite's `server-stateless` scenario and by reading the schema it cites.

### Changed (BREAKING): the sign vocabulary: `:unknown` is `:unset`, `:ungoverned` is added, and `schema_version` is `2`

- **The one sign the package writes is `:unset`, not `:unknown`.** It means exactly this: no
  sign has been supplied to this package. It does not mean no policy exists, spoke or was
  computed: a host whose authority plane denied an edge, where that verdict never reached
  this package, gets `:unset` on that edge, and a graph glossing that as "no policy has
  spoken" (the 0.4.0 wording) would be wrong about the world. The graph is what a consumer
  signs, so the word had to be the narrow true one. `BeamMCP.Connectome.Edge.check/1` refuses
  `:unknown` by name.
- **`:ungoverned` is a fifth value, a consumer's:** a consumer looked and no gate applies to
  this edge. The package never treats it as suppression; the diff records the edge exactly as
  any other (a sign appears in the diff record only in a changed-sign entry; every sign is in
  the graph's bytes), and a census holds that no code line filters, hides or downgrades an edge
  by its sign. The bytes carry no field saying which consumer wrote a sign or when. The sign is
  orthogonal to drift: an observed edge nobody declared is `observed_but_undeclared` whatever
  its sign.
- **Changed-sign is two authorities disagreeing.** A label in both graphs is `changed_sign`
  when both signs are supplied (neither `:unset`) and they differ; held over all
  twenty-five pairs. `:ungoverned` against `:deny` is a finding; `:unset` against
  `:ungoverned` is not; `:unset` on both sides never is.
- **Two coverage counts added, `declared_sign_only` and `observed_sign_only`**: labels in
  both graphs with a sign supplied on one side and `:unset` on the other, one count per
  direction because the two directions are different facts (a sign on the observed side
  only means an authority spoke during the run about an edge nobody signed at configuration
  time; the reverse is the odder, and a consumer sees it alone rather than summed). The
  one-sided cases stay out of the classes; they are counts.
- **`schema_version` is `2`** on the graph's bytes (the vocabulary the sign field is read
  against) and, on its own axis, `2` on the diff record (its semantics: changed-sign by name,
  two counts added). Published 0.4.0 bytes at `1` stay exactly as they were and their hashes
  stay verifiable; the version tells a verifier which vocabulary applies
  (`docs/connectome-canonical.md`, *Versions*). `BeamMCP.Connectome.Graph.new/1` refuses any
  version but `2`.
- **How to tell whether you are affected:** if any code of yours pattern-matches, compares
  against, or *writes* `:unknown` into an edge's `sign` (a comparison never holds again
  rather than failing; a write is refused by `BeamMCP.Connectome.Graph.new/1`), reads
  `"sign":"unknown"` out of the bytes, enumerates the sign strings as a closed set (it now
  meets `"unset"` and `"ungoverned"`), builds a `%BeamMCP.Connectome.Graph{}` with
  `schema_version: 1`, or checks a diff record for `"schema_version":1`, it breaks; replace
  `:unknown` with `:unset` and each version with `2`. Bytes you have already hashed and
  stored are unaffected. A diff record re-derived over the same two graphs hashes differently
  from a stored 0.4.0 one: its `coverage` gained the two counts and its version moved. On the
  graph's bytes no other value, field or order moved.

### Changed: on the wire, in `server/discover` and in what a transport advertises

- **`server/discover` returns the `2026-07-28` `DiscoverResult` in full.** The schema requires
  `cacheScope`, `capabilities`, `resultType`, `supportedVersions` and `ttlMs`; the result was
  undecorated (a probe shortcut carried since `0.3.0`, called a known gap in the README), and
  a client reading it had grounds to classify the server as legacy. Now: `supportedVersions`
  (the field was named `protocolVersions`), `resultType: "complete"`, `ttlMs: 0` and
  `cacheScope: "private"` (nothing is cached; the non-permissive default), and the server's
  identity in `_meta["io.modelcontextprotocol/serverInfo"]` rather than a `serverInfo` body
  field, which spec PR #3002 removed. Found by the official conformance suite's
  `server-stateless` scenario, run against the package for the first time.
- **A transport advertises only the revisions it serves.** `BeamMCP.Server.new/1` takes
  `supported_versions:`; the HTTP transport, which refuses every revision but `2026-07-28` on
  every POST, passes exactly that, so its `server/discover` says `["2026-07-28"]` and its
  `-32022` error lists the same; it had listed `2025-11-25` while refusing it. A revision not
  advertised is not served either. Dual-era is a stdio fact; stdio advertises both, as before.
- **`-32022`'s `data.requested` is a string over HTTP**, the version the client asked for
  (the first value refused when several were sent), as the schema says; it was a list.

### Added: the boundary, written down and held to the tests

- **`docs/will-not-implement.md`**: eleven things this package will never do (a twelfth, the
  multi-round-trip request, joined them in the connectome entry above): populate a sign, hold a
  key, make a signature, decide authority, put a payload byte in the observed graph, claim a
  capability the specification does not define, issue or honour a session identifier, carry
  OAuth, be a client, enumerate all paths or match motifs, hold a tool, a domain or a catalog;
  each with its reason in a line and the test that enforces it, by path and by name. The tests
  are the proof; the page is the contract. The README's *Deliberately out* paragraph points at
  it.
- **Eleven censuses under `test/beam_mcp/boundary/`** (the twelfth is the connectome entry's) put a test behind the six entries that had
  rested on reading (no key material and no `:crypto` call but `hash/2`; no signing or MAC
  primitive and no `sign` function; the advertised capability keys a subset of each revision's
  `ServerCapabilities`; no `Mcp-Session-Id` emitted, honoured or read; no OAuth, no client
  module, no outbound connection, `initialize` only ever received), one behind the thesis (no
  module under `lib/` implements `BeamMCP.Catalog`, none builds a tool), one behind the acts of
  authority in the spellings code uses (`risk_tier`, `approved`, `masked`), one behind the reach
  refusals (`all_paths` defined once, as the refusal; no motif matcher), one behind the reader
  itself (nothing compiles into the application from outside `lib/`, in the source and in the
  built artefact), one behind every other census (no code evaluated and no module, function or
  atom built at runtime, by name), and **one over the artefact itself**: `:xref` over the
  compiled beams pins exactly the modules the package calls, the functions it calls on the
  modules that could reach code, secrets, the OS or another node, and the one atom it makes from
  a binary; a call under any spelling resolves to the same edge, so a new library, evaluator,
  socket, shell, remote spawn, key store or environment read fails until it is named. One reader
  over `lib/**/*.ex` for the text censuses; the tool-construction census reads the compiled
  forms, where the struct's atom may occur only in a map pattern. Each was shown red by a
  planted violation. `Plug.Crypto`, in the lock file through `plug`, is barred by name.
- **A README pin repaired, test-only**: "the observed graph carries edge identity only, never
  a payload byte" sent its marker to a tool with no schema, where argument normalisation
  dropped it before dispatch; the assertion held nothing. It now uses the catalog whose tool
  declares the key and requires the dispatch to have seen the marker first.
- **The page and the tests are one population**: `test/beam_mcp/will_not_implement_test.exs`
  fails when the page cites a test that does not exist by path or by name, when a test marked
  `# boundary:` is not cited, and when a file under `test/beam_mcp/boundary/` carries no mark.
- **Nothing on the wire changes.** No method, field or capability is added; the capability
  census pins that none is.

### Fixed: test suite only

- The Livebook exports fixture ran its collector without a lock; two async test modules
  exporting at once saw each other's `fx` calls and exported doubled weights, a one-in-many
  flake first seen in a mutation pass and then reproduced deterministically with two tasks.
  The collector run is serialised across the node (`:global.trans/4`, the requester being
  the caller). Nothing shipped changes.

## [0.4.0] - 2026-09-14

### Added: the connectome, additive

- **The connectome vocabulary and data model.** `docs/connectome.md` defines the words: a
  connectome is the wiring diagram of a composed MCP system, built once from what is declared
  and once from what ran. `BeamMCP.Connectome.Node`, `BeamMCP.Connectome.Edge` and `BeamMCP.Connectome.Graph` carry it: a node has
  a structural id derived by one function from the identity the host supplies; an edge carries
  from, to, kind, provenance, an optional weight, and a sign slot. **The package writes
  `:unknown` into that slot and nothing else**: it populates no sign, signs no finding, holds
  no key, decides no authority; that is the host's, and a census test over `lib/` holds it.
  `BeamMCP.Connectome.Graph.new/1` validates every struct it is handed, by field, and corrects nothing.
- **The declared connectome.** `BeamMCP.Connectome.Declared.build/1` reads three sources and
  nothing that ran: the catalog's `capabilities/0`, the call edges of the modules in scope from
  their beams (OTP's `:xref`, so a module whose only use is at a macro's expansion site produces
  no edge, and the calls a macro body makes at expansion time are filed as expansion calls, not
  edges), and a grouping of modules at the `:boundary` level. Beside the graph it returns the completeness
  bound: every dynamic-dispatch site, callee outside the scope, unreadable catalog entry, tool
  without a module, and module without a beam or debug information, enumerated and never
  summarised to a count. What the compiled code cannot show is stated in the moduledoc: a
  module handed as data to a dispatcher outside the scope, and calls to the runtime's
  built-ins. A catalog the package's own contract check refuses is refused by the builder for
  the same reason, and never read. OTP's `tools` application, which carries `:xref`, is
  declared optional in the `.app` file (in the one spelling Mix honours, `tools: :optional`
  inside `extra_applications`, with a test that reads the `.app` the build writes), so a release
  without it still boots and the builder refuses by name.
- **Canonical bytes, a hash, and exports.** `BeamMCP.Connectome.Canonical.encode/1` writes the
  declared form of a graph as canonical JSON (schema version first, nodes by id, edges by key,
  every other object's keys in RFC 8785 order, strings NFC-normalised, every atom a string under
  the name of its field, no weight), and `hash/1` is SHA-256 over those bytes. The byte layout is
  specified in full in `docs/connectome-canonical.md`, with a worked example whose hash reproduces
  with `sha256sum` alone, so a verifier can be written without importing this package. Weights
  travel in a separate sidecar that is never hashed. `to_dot/1`, `to_graphml/1` and `to_json/1`
  render the same canonical order. What has no canonical bytes is refused by name rather than
  guessed at: a float, two ids or two label keys that coincide after normalisation, and a string
  that is not valid UTF-8; and, by `to_graphml/1` alone, a character XML 1.0 cannot carry.
- **The observed connectome: a span on the dispatch path, a collector, a guarded tracer.**
  `BeamMCP.Server` emits `[:beam_mcp, :dispatch, :start | :stop | :exception]` in
  `:telemetry.span/3`'s shape around the host's dispatch function (metadata `server_name` and `tool`,
  plus `outcome` on stop; no argument, result or header bytes), and `:telemetry` is a new
  required dependency (Apache-2.0, no dependencies of its own). `BeamMCP.Connectome.Observed`
  is a process the host adds to its own tree: it turns every attempt into one row keyed by
  edge identity, bounded by distinct edges and never by calls, written from the caller's
  process into a public table; `snapshot/1` is a graph with `provenance: :observed` and every
  sign `:unknown` on the declared side's ids, and is a named refusal, `{:error, :not_started}`,
  when nothing is watching. `BeamMCP.Connectome.Tracer` is off by default, one at a time,
  stops itself at its limits, and writes module-to-module and name-to-name edges with the
  `:arity` flag and without reading a message. `docs/connectome-observed.md` is the contract.
- **The diff engine.** `BeamMCP.Connectome.Diff.run/3` takes the declared and the observed graph
  and a window the consumer supplies, and puts every edge of either in exactly one of four classes
  (declared-and-observed; declared-never-observed, dead authority; observed-but-undeclared, a
  drift finding; changed-sign, both signs supplied and different), with a coverage bound as
  eight counts the consumer divides, among them completeness with the connectomics roles kept
  (observed edges between declared parts, over what ran) and its dual, endpoint coverage. The diff is a set difference over edge labels (from, to, kind),
  never an isomorphism, and says why. Its record has canonical bytes through
  `BeamMCP.Connectome.Canonical.encode_value/1` (the label grammar of a node's labels object,
  applied to a record on its own, so a consumer's verifier reads it unchanged), and
  `docs/connectome-diff.md` is the contract, with a worked example that reproduces with
  `sha256sum`.
- **`BeamMCP.Stacktrace.arities/1`**: the one rewrite that turns a stacktrace's argument lists
  into arities and its locations into what the compiler writes, used by the `:exception` event
  and by the HTTP transport's fault log, which had logged a dispatch's stacktrace untouched:
  a caller's arguments in the host's log.
- **`BeamMCP.Server.new/1` refuses every wrong or unknown option by name at construction**
  (`server_name`, `dispatch`, `dispatch_opts`, `tools_ttl_ms`, `tools_cache_scope`, a typo),
  the way it already refused a malformed catalog; before, a non-string `server_name` was held
  and raised inside the connectome's id derivation at snapshot time.
- **The gate reads the branch's own commit messages** for attribution trailers, session links,
  board identifiers and consumer names: offline, over `origin/main..HEAD`; a pull request's body
  is read by a person before merge.
- **No MCP capability is claimed.** Neither protocol revision this package targets defines a
  topology or declared-reachability primitive, and none is invented. Nothing on the wire changes.

### Added: the Livebook, and the instruments the release is measured with

- **A Livebook renders the connectome from its JSON export alone.**
  `livebooks/connectome.livemd` draws the declared graph, the observed graph with its sidecar
  weights, and the diff coloured by class, and divides the coverage counts the way the diff
  page says a consumer does. It installs Kino and a JSON decoder and no `beam_mcp`, so a reader
  with only the export sees what a reader with the package sees. The four exports beside it are
  held by a test, byte for byte, to what the package produces from its fixtures today;
  `tools/livebook_eval.exs` evaluates the cells outside Livebook.
- **Three gate steps, and a population that cannot be forgotten.** `bench` measures the
  collector's per-call overhead against a ceiling of 1.5 µs per `tools/call` (the owner's
  number, with its reasoning in `bench/overhead.exs`; a ceiling on an optional, off-by-default
  feature, not a performance promise), and records the diff engine's cost on a 10 000-edge
  fixture, for which no threshold is set. `properties` runs the property tests alone at a
  thousand generations each (`PROPERTY_RUNS`, read by the test helper). `instruments` parses
  every tracked shell and Python file. And the format step's population is the tracked set,
  not a glob: the scripts under `tools/` sat outside the old one, and a broken tracked
  instrument passed the whole gate green (measured before the change; named after it).
- **The documentation is held to the code by a census.** Every `BeamMCP` module and function
  the README, the pages, the notebook and the compiled `@doc`s name must exist at that arity,
  a bare name resolved against its own module as ExDoc resolves it. Nine names that read as
  one module's functions but were another's, or a hook's, are qualified. ExDoc groups the
  modules by namespace.

### Changed: BREAKING, and it breaks a host contract rather than the wire

- **`BeamMCP.ToolCatalog` is replaced by `BeamMCP.Catalog`, and `all/0` by `capabilities/0`.**
  Every host implementing a catalog must change. While this package is `0.x` a break lands at
  the **minor** position, so this is `0.4.0` and `~> 0.3.0` (the requirement the README
  recommends) already excludes it. No consumer is carried across by a routine
  `mix deps.update`; that is what the tight pin is for.

  `capabilities/0` returns `%{tools: [ToolSpec.t()], resources: [], prompts: []}`. `resources`
  and `prompts` are **required and may be empty**. Nothing reads them yet. They exist so that
  serving resources and prompts later adds a reader rather than changing this contract a second
  time; the break is taken once, now, before those slices exist.

  **The callback is renamed, not just re-typed.** Keeping `all/0` while changing its return from
  a list to a map would compile against every existing host and fail at the first request with a
  `BadMapError`. Renaming makes the break arrive at compile time as an unimplemented callback.

  The option is `:catalog`, not `:tool_catalog`: a catalog carrying resources and prompts is
  not a tool catalog, and renaming it in the same break costs less than a second one later.

  **Migration:**

  ```elixir
  # before
  @behaviour BeamMCP.ToolCatalog
  def all, do: [%BeamMCP.ToolSpec{...}]

  # after
  @behaviour BeamMCP.Catalog
  def capabilities, do: %{tools: [%BeamMCP.ToolSpec{...}], resources: [], prompts: []}
  ```

- **A malformed catalog is refused by `BeamMCP.Server.new/1`**, at startup, with a message naming
  what is wrong: an absent key, a non-list `:tools`, an entry that is not a `%ToolSpec{}`, a
  `capabilities/0` that does not return a map, or a module that does not export it.
  The HTTP transport's `init` callback checks only that the hook is exported, deliberately: under Plug's
  default initialisation it runs at the host's **compile** time, where calling a catalog that
  reads config would fail for a correct host.

### Added

- **`:authorize_body`, an optional post-read authorization hook.** `authorize/1` runs before the
  request body is read (which is what lets it refuse an unauthenticated caller without
  buffering megabytes on their behalf), and the cost of that position is that it cannot see the
  body. Body-signature authentication was therefore not merely awkward through it but
  structurally impossible: there was no argument through which the bytes arrived.

  `:authorize_body` is `(Plug.Conn.t(), binary() -> :ok | {:error, term()})`, called after the
  body is read and before it is decoded. **The second argument is the request body exactly as
  received**, not a re-encoding: a signature covers bytes, so a hook handed
  `Jason.encode!(Jason.decode!(body))` would reject every correct signature while presenting as
  a fault in the host's cryptography.

  **Additive and optional.** Absent, it is skipped and nothing changes; `authorize/1`'s arity,
  position and semantics are untouched, so no existing host is affected. Present, it must be a
  2-arity function or `init/1` raises; a wrong arity is a startup failure, not a per-request
  one. A refusal answers `403` and a raising hook `500`, both opaque: the reason goes to the
  log, never to the caller, so a client cannot distinguish "no signature" from "bad signature".
  A post-read refusal does **not** carry `connection: close`, because by then the body is read
  and the connection is clean.

  **This package performs no cryptography.** The option is named `:authorize_body` rather than
  `:verify_signature` because verifying is the host's work; making it possible is this module's.

## [0.3.1] - 2026-09-08

Five defects in the HTTP transport. Four were found by slice 002's review lanes and filed rather
than fixed at the time; the fifth was found by this slice's own review and fixed here rather than
tagged around, because it is unauthenticated and attacker-reachable. No wire break: `~> 0.3.0` admits this release and still excludes the
next one, measured with Elixir's own `Version` module rather than recalled. The whole row, not
an extract of it; an abridged quotation is not a quotation:

    requirement   0.1.0    0.2.0    0.3.0    0.3.1    0.4.0    1.0.0
    ~> 0.3.0      false    false    true     true     false    false

Written by the run that produced it, in
`slices/003-release-0-3-1/logs/measure-version-requirement.txt` **in the repository; slice
records are not shipped in the package**, and the same is true of every `slices/…` path below.

### Fixed

- **An `x-mcp-header` annotation on a non-primitive parameter is the host's fault.** The
  revision allows the annotation only on `integer`, `string` and `boolean`, and
  `value_matches?/2` assumed that MUST rather than checking it, so an annotated `number`,
  `object` or `array` could never match any header. Omitting the header was refused as
  *"required: the body carries a value to mirror"* and supplying one as *"does not match"*: the
  tool was advertised through `tools/list`, was permanently uncallable, and the `400` blamed the
  caller for the host's schema. It is now `500` with `-32603`, the diagnosis goes to the log
  naming the tool and the annotation, and nothing about it reaches the caller. A property with
  no declared type is left alone.

- **Colliding `x-mcp-header` names are refused rather than silently collapsed.** The revision
  requires the values to be case-insensitively unique. The annotation set was accumulated into a
  map keyed by the case-folded name, so `Dup` and `DUP` collapsed to one entry: `Map.put` lost
  the sibling and a nested annotation could overwrite an outer one. One annotated property was
  then never checked at all, and which one survived depended on map iteration order. The set is
  now a list keyed by nothing, and a collision is refused as a host fault like the above.

- **A host catalog returning a malformed spec now answers with the request's id.** A host
  catalog that *raised* was answered inside the envelope with the id; the same host catalog
  returning a spec-shaped map that is not a `%ToolSpec{}` raised `KeyError` on the
  `spec.input_schema` read one line later, escaped to the outer rescue and answered `id: null`.
  One host bug got two envelopes depending on which line it landed on. The spec read, the schema
  walk and the annotation check now all sit inside the same guarded call.

- **A header value that is not valid UTF-8 is refused, not reflected.** `MCP-Protocol-Version`
  carrying invalid UTF-8 was echoed back in the refusal's `data.requested`, so `Jason.encode!`
  raised inside `send_json/3` (outside every inner rescue) and the caller's own `400` became a
  `500` with an error-level stacktrace in the host's log. Unauthenticated and attacker-reachable:
  no credential is needed to send a header. The refusal now happens at the read, in
  `header_values/2`, which every header read in the transport routes through, so it covers
  `Origin`, `Mcp-Method`, `Mcp-Name` and every `Mcp-Param-{Name}` as well, and a header read
  added later inherits it. The offending bytes are named as a header, never reproduced in the
  response.

- **A refusal issued before the request body is read carries `connection: close`.** Only the
  `413` did. The other six pre-read refusal sites (the `Origin` `403`, the `405`,
  `authorize/1`'s `500`, its `403` and its contract-violation `403`, and the body read's own
  `400`) answered on a connection whose body was still on the wire and said nothing about it,
  so the adapter read that body anyway on behalf of a caller already refused (`Bandit` drains
  up to 8 MB, waiting up to its read timeout), and past that limit dropped the connection with
  nothing said to the client. All seven now answer through one path, so a step added in front
  of the body read inherits the behaviour. A refusal issued *after* the body is read keeps the
  connection.

### Known gaps

Recorded rather than fixed, with the measurement, in `slices/003-release-0-3-1/FINDINGS.md`:

- **`fault_response/4`'s re-raise branch is still unpinned.** Unchanged by this release.
- **`read_body_bounded/1`'s `{:error, reason}` `400` has no test**, and now carries the new
  close behaviour untested with it.

## [0.3.0] - 2026-09-07

### Added: stateless Streamable HTTP transport

`BeamMCP.Transport.HTTP` is a `Plug` serving `2026-07-28` at one endpoint. Every request stands
alone: **no sessions, no `Mcp-Session-Id`, no SSE resumability**, all three removed from the
transport in that revision. `handle_message/2` gains no clause; HTTP is a second caller of the
existing core.

`plug` and `bandit` are **optional** dependencies, so a host using only stdio does not pull an
HTTP server into its tree.

**Two options have no defaults, and a host that omits either cannot start.**

    Bandit.child_spec(
      plug: {BeamMCP.Transport.HTTP,
             tool_catalog: MyApp.Catalog,
             dispatch: &MyApp.Dispatch.call/3,
             authorize: &MyApp.Auth.check/1,                  # required, no default
             allowed_origins: ["https://app.example.com"]},   # required, no default
      port: 4000, ip: {127, 0, 0, 1})

This package cannot decide who may call your tools: it has no view of your identity model, and
deciding for you would be claiming something it cannot keep. But a Plug that serves `tools/call`
to anyone who can reach the port is a confused-deputy surface, and "the host should have
authenticated" is documentation rather than a control. **A required argument with no default is
a contract**, because you cannot start without answering it. To accept every caller, say so
explicitly: `authorize: fn _conn -> :ok end`.

`allowed_origins` exists because the specification makes validating `Origin` a MUST, to prevent
DNS rebinding. `:any` is available and must be chosen deliberately.

**What the transport enforces**, each a MUST of the transport specification:

| requirement | behaviour |
|---|---|
| `MCP-Protocol-Version` on every POST | missing -> `400`, `-32020` |
| header must match the body's `_meta` | mismatch -> `400`, `-32020` |
| `Mcp-Method` on every request (**not** on notifications, which the revision leaves undefined) | missing or mismatched -> `400`, `-32020` |
| `Mcp-Name` on `tools/call` | missing or mismatched -> `400`, `-32020` |
| `Mcp-Param-{Name}` for every parameter the tool's schema marks `x-mcp-header` | mismatched, or omitted while the body carries the value -> `400`, `-32020` |
| an encoded header value is decoded before comparison | `=?base64?…?=`, on `Mcp-Name` and `Mcp-Param-{Name}` **only**: the two headers the specification scopes it to |
| `initialize`, `notifications/initialized`, `ping` | `404`, `-32601`, deleted by this revision |
| unsupported version | `400`, `-32022` |
| invalid `Origin` | `403` |
| unknown **method** | `404`, `-32601` |
| unknown **tool** | `200` with `-32601` in the body: a live endpoint, a bad argument |
| non-POST (a SHOULD, not a MUST) | `405` with `Allow: POST` |

The mirrored-parameter population is derived from **the tool's `inputSchema`**, not from the
headers the caller sent. The specification's fourth server-behaviour row is *"client omits header
but value is in body → server MUST reject"*, which is unenforceable if the caller's own headers
define what gets checked; and `x-mcp-header` carries a header **name portion** pointing at a
property path that may be nested, so the mapping cannot be recovered by lowercasing a header
suffix into a top-level argument key.

**Every header is validated in all of its values, not the first.** A duplicated header (a
satisfying value followed by a hostile one) is the same smuggling the MUST above exists to
stop, and the first version of this transport read only the first value of four of them. There
is now one read path, `header_values/2`, and one mutant per header proving each is pinned
(`slices/002-streamable-http/logs/mutation.md`, in the repository; slice records are not shipped in the package).

`Mcp-Method` and `Mcp-Name` are validated against the body because the specification says why:
*"a load balancer routing on the header value while the MCP server executes based on the body
value."* An earlier draft of this table omitted both while calling itself a list of MUSTs, and a
reviewer demonstrated the consequence: `Mcp-Method: tools/list` with a `tools/call` body
returned `200` and reached dispatch.

**What this closes.** On stdio a `tools/call` with no handshake and no `_meta` is served,
defensible there, because whoever can write to that transport already has the host's privileges.
Over HTTP that argument does not hold, and the specification removes the case: the version header
is mandatory, so a request with no era established is *malformed* and refused as a protocol
matter rather than a policy choice.

### Added: `ttlMs` and `cacheScope` on `tools/list`

`2026-07-28` requires both via `CacheableResult`. No release before this one emitted them.

Neither is the package's to invent: `ttlMs` is a freshness hint about a catalog the host owns,
and `cacheScope` is a disclosure decision: `"public"` lets shared intermediaries cache a tool
list, and a tool list can be sensitive. Both are host-supplied through `tools_ttl_ms:` and
`tools_cache_scope:`, and **the default is the non-permissive one** (`0` and `"private"`). A
package that picked the permissive default on a host's behalf would be making a disclosure
decision it cannot keep.

### Known limitation: `authorize/1` cannot see the request body

It runs **before** the body is read and returns `:ok | {:error, reason}`, with no way to hand back
the `conn` it read from, so **body-signature authentication (an HMAC over the payload) is not
possible in it**. This does not fail as an error: a small request appears to work because the body
is already in the adapter's buffer, and a larger one hangs until the server's read timeout and
returns `408` with the connection dead (measured: 119 bytes `200`; 16 KiB and 200 KiB both `408`
at 15.0 s). A host that meets this by experiment would reasonably read it as a bug, so it is
written down.

Today: authenticate in a plug in front of this one that reads the body and re-supplies it, or
decide in `dispatch/3`, which is handed the decoded arguments. **This is an open design question,
not a final shape.** The likely answer is two hooks (`authorize/1` staying as the cheap pre-read
gate on headers, origin and peer, plus an optional post-read hook for body signatures), and that
belongs in its own release rather than in one that is otherwise finished. Designing an
authentication contract under release pressure is how the wrong one ships permanently.

### Changed: the recommended dependency requirement

`README.md` now recommends `{:beam_mcp, "~> 0.3.0"}`. `~> 0.3` admits `0.4.0`, and this package
documents wire breaks at the **minor** position while it is `0.x`.

### Changed: a host's exception no longer chooses the HTTP status

**Read this if a host tool, `authorize/1` or `tool_catalog` raises an exception carrying a
`:plug_status`**: `Plug.BadRequestError`, or Ecto's `NoResultsError` at 404, for instance. In
`0.2.0` there was no HTTP transport, so this is new behaviour rather than changed behaviour, but
it changed twice during this release and the second shape is what ships:

    a host tool raising Plug.BadRequestError
      -> HTTP 400, empty body, no JSON-RPC error object
    now
      -> HTTP 500, {"jsonrpc":"2.0","id":<the request id>,"error":{"code":-32603,...}}

An exception carrying a status means the **server** is signalling: Bandit raises
`Bandit.HTTPError` for a malformed transfer coding and its pipeline turns that into the response.
An exception out of **host** code carries no such authority however it is annotated, and letting
it through dropped the envelope on a path the protocol requires one, with no `id` to correlate
and no body to parse.

The rule is applied at every point host code runs in the request path (`authorize/1`,
`BeamMCP.ToolCatalog.fetch/2` and `BeamMCP.Server.handle_message/2`), and that population is
derived by grep rather than listed, because listing it is how the first cut of this fix covered
one of the three and shipped a comment claiming all of them.

**The `id` is echoed on some of these limbs and not others, and the diagram above shows only
the common case.** Measured:

    host tool raises (dispatch/3)                    500  -32603  id echoed
    host tool_catalog RAISES (header validation)     500  -32603  id echoed
    host tool_catalog returns a malformed spec       500  -32603  id null
    host authorize/1 raises                          500  -32603  id null

`authorize/1` runs before the body is read, so there is genuinely no id to echo. The malformed-
spec case is different and is an inconsistency rather than a necessity: the spec is read at
`annotations(spec.input_schema)`, which sits outside `host_call/1`, so a host DATA fault escapes
to `call/2`'s rescue where the id is not known, while a host RAISE two lines earlier is caught
and answered with it. Recorded rather than fixed here, because moving that read inside
`host_call/1` changes which rescue answers and wants its own red.

### Added: `BeamMCP.ToolCatalog.fetch/2` is public API

One lookup answers "which tool does this name mean" for both the core and the HTTP transport's
header validation. Two lookups would be two answers, which is the disagreement the mirrored-header
mechanism exists to prevent. Its `@spec` says `{:ok, t} | :error` and three host-authored catalog
shapes raise instead; that is filed, not fixed here.

### Fixed: two failure modes found by measuring rather than by reasoning

- **A failure in the host's dispatch answered with an empty `500`.** It now answers
  `-32603 Internal error` **carrying no detail**; the reason still reaches the logger, where the
  host can see it. Leaking it to an HTTP caller would hand a possibly-unauthenticated party the
  host's internals.

  The first fix used `rescue`, which catches raises only. A reviewer showed `throw` and `exit`
  still producing the bare empty `500` this entry claimed had been eliminated, and `exit` is
  the shape that matters most, because **a `GenServer.call` timeout exits**, which is what a
  host calling a backend hits first. Now `catch`, covering all three.

- **`BeamMCP.Transport.Stdio` was documented.** It carried `@moduledoc false`, inherited from
  the tree it was extracted from, where it was internal, while `README.md` documents `run/1` as
  the entry point. Left alone, `0.3.0` would have published hexdocs in which the stdio transport
  is absent and the new HTTP transport beside it renders, which reads as deliberate.

  **This is the second instance of one defect: `BeamMCP.Server` shipped hidden in `0.1.0`.** The
  entry recording that one also recorded why nothing caught it: "a hidden module is not a
  compile warning and the gate does not run `mix docs`"; and the gate still did not, for two
  more releases. So `tools/gate.sh` now has a `docs` step, and it reads `mix docs`'s **output**
  rather than its exit code, because `mix docs` exits `0` on a warning:

      docs    FAIL (exit 0, 6 warnings)

  That line is from the probe in `slices/002-streamable-http/logs/probe-docs-gate.txt`, which
  reverts the moduledoc, shows the gate red, and restores it. Fixing an instance twice and the
  mechanism never is what the step is for.

- **The `403` for a refused caller carried the host's refusal reason.** `authorize/1` returns
  `{:error, term}`, and that term was `inspect`ed into the response body, on the one branch
  that is by definition unauthenticated. A reviewer recovered a planted bearer token and a
  database URL from it. The reason now goes to the log; the caller is told only `Forbidden`.

- **A non-map `_meta` crashed outside the rescue**, giving the same bare empty `500`. `_meta` is
  any JSON value once the body is an object, and reaching into a string raised in `Access.get/3`
  before the handler was entered. Now a `400`.

- **Five error paths poisoned the next request on a keep-alive connection**, and the first
  diagnosis of this was wrong in a way worth recording. It was reported here as a `413`
  problem. A reviewer could not reproduce it on `413`, and was right, because `413` already
  carried the updated connection out. The real defect was one level up: `with/else` clauses
  cannot see bindings made inside the `with`, so **every refusal after the body was read
  answered on the pre-read connection**. Bandit then framed the next request's bytes as this
  one's unread body, and the following request hung.

  Affected: missing protocol header, header mismatch, unsupported version, invalid JSON and
  non-object JSON. It is **size-dependent**: a few dozen bytes arrive in a single adapter read
  and look correct, which is why every test and every row of the first resilience table passed
  while five paths were broken. Found with a 16 KB body and two requests on one socket.

  Now every step returns the connection it was handed and every refusal answers on that one.
  Verified over a raw socket at 16 KB: all five paths answer, and the following request on the
  same connection returns `200`.

Request bodies are capped at 1 MiB. Without a cap, a body is an unbounded allocation an
unauthenticated caller controls.

## [0.2.0] - 2026-09-07

### Changed: two fields are REMOVED from results for legacy-declared requests

**Read this before upgrading if any client sends `_meta` naming `2025-11-25`.** A result
answering such a request no longer carries `resultType` or `_meta`
`io.modelcontextprotocol/serverInfo`. In `0.1.0` it carried both. This is not limited to
`ping`; it applies to every method reaching that path, `tools/list`, `tools/call` and
`shutdown` included:

    0.1.0:  tools/list + _meta 2025-11-25
      -> {"result":{"_meta":{"io.modelcontextprotocol/serverInfo":{...}},"resultType":"complete","tools":[...]}}
    0.2.0:  tools/list + _meta 2025-11-25
      -> {"result":{"tools":[...]}}

A client that reads `result.resultType` on that path gets `nil`. **That is why this is `0.2.0`
and not a patch.**

The argument for a patch was available and is rejected: `0.y.z` sits outside semver's
compatibility contract, and the removed fields were never correct: they announced a revision
the client did not ask for. Neither of those makes the wire change smaller. For a published
package the JSON *is* the API. For a client declaring `2025-11-25`: **a method that was
refused now answers** (`ping`), and **results on that path have lost two fields**. A `0.1.0`
consumer could have depended on either.

The field removal is the breaking-shaped half and is the whole case for the bump; the `ping`
change is additive and is not an argument for it.

**This paragraph had the direction backwards and it is worth saying where that came from.** It
read "a method that answered now refuses", which is true of no method in this release. That
sentence was one of the two grounds given for choosing `0.2.0`, and it travelled from the
decision through to this file without anyone checking it; the second ground, the field removal,
is correct and carries the decision on its own. A reviewer caught it by enumerating every method
for a client declaring `2025-11-25` on both this tree and `0.1.0`'s, rather than by reading any
of the places it was written down:

    ping         0.1.0: REFUSED -32601      0.2.0: answered
    every other method: unchanged status on both

Recorded rather than quietly reworded, because a false statement about wire behaviour in a
published package's changelog is the paragraph a consumer reads to decide whether to upgrade,
and because the correction strengthens the case for `0.2.0` rather than weakening it. The minor bump is the honest signal, and the
`### Changed` heading above stays exactly as it was written when the number still disagreed
with it.

Owner decision, 2026-09-07.

Requests declaring `2026-07-28`, and requests with no `_meta` at all, are unaffected.

### Fixed

- **A request declaring `2025-11-25` through per-request `_meta` is now served as
  `2025-11-25`.** The `_meta` clause branched on the method and never on the declared
  revision, so `ping` was refused with `-32601` at every revision reaching it, and every
  result was decorated with `resultType` and `_meta` `serverInfo`, two fields `2026-07-28`
  introduced and `2025-11-25` does not define. Both halves came from one version-blind `cond`.

  Measured against `0.1.1`, each message the first and only one on a fresh state. (`0.1.1`
  here and `0.1.0` above name the **same** before-state: `0.1.1` changed documentation only,
  so the version-blind clause is byte-identical at the `v0.1.0` tag and on `main`. Two numbers
  for one behaviour, flagged by review as a readability trap.)

      ping + _meta 2025-11-25   ->  {"error":{"code":-32601,"message":"Method not found: ping"},...}
      tools/list + _meta 2025-11-25
        ->  {"result":{"_meta":{"io.modelcontextprotocol/serverInfo":{...}},"resultType":"complete",...}}

  and after:

      ping + _meta 2025-11-25   ->  {"id":1,"jsonrpc":"2.0","result":{}}
      tools/list + _meta 2025-11-25  ->  {"result":{"tools":[...]}}          # no resultType, no _meta

  Live in published `0.1.0`. The refusal is reachable only through `_meta`: a bare `ping`, and
  a `_meta` carrying no `io.modelcontextprotocol/protocolVersion`, were always answered.

  Why a `_meta` may name the legacy revision at all: this server advertises `2025-11-25` in
  `server/discover` and lists it in the `-32022` `supported` payload, and the specification
  tells a client receiving `-32022` to select from `supported` and **retry the request**,
  which produces exactly this message. `_meta` fixes statelessness; the revision it names
  fixes the semantics.

### Note on `0.1.1`: why the published versions jump `0.1.0` -> `0.2.0`

**`0.1.1` does not exist as a release and never will.** It reached `main`, was never published
to Hex, and `mix.exs` now reads `0.2.0`. Its one change (a moduledoc for `BeamMCP.Server`,
which shipped hidden in `0.1.0`) **ships inside this release**, and its entry is kept below
under its original heading rather than being folded up or deleted.

So a reader comparing Hex to this file sees `0.1.0` then `0.2.0`, with a `0.1.1` section in
between that names no release. That is the whole explanation, stated here rather than left as a
gap to be reconstructed: the number was taken on `main`, the release it was taken for never
happened, and the work it covered is in `0.2.0`.

The `0.1.1` section below is left exactly as written. This note is appended rather than a
rewrite, per the corrections-are-appended rule.

## [0.1.1] - unreleased

> **This version does not exist and never will, and from `0.3.0` this file is published on
> hexdocs, so that sentence now needs to be visible here rather than only in the note above.**
> `0.1.1` was numbered on `main`, never released, and its one change shipped inside `0.2.0`,
> verifiable without leaving the registry: `BeamMCP.Server` renders at
> `hexdocs.pm/beam_mcp/0.2.0` and 404s at `0.1.0`. The heading is left as written, per the
> corrections-are-appended rule; this note is the correction.


### Fixed

- **`BeamMCP.Server` is documented.** It carried `@moduledoc false`, so hexdocs rendered the
  package's principal module as hidden and the two warnings below were emitted on every build.

### Was known, now fixed

**Two hexdocs warnings**, reproduced by running `mix docs` rather than taken from the publish
output:

    warning: documentation references module "BeamMCP.Server" but it is hidden
    warning: documentation references module "BeamMCP.Server" but it is hidden

`BeamMCP.Server` carries `@moduledoc false`, inherited verbatim from the tree it was extracted
from, where it was an internal module and the annotation was correct. It is now the package's
principal public module, and `BeamMCP.ToolCatalog`'s docs link to it, so the published docs
reference a module hexdocs will not render. The annotation stopped being true the moment the
code left the umbrella, and nothing caught it because a hidden module is not a compile warning
and the gate does not run `mix docs`.

## [0.1.0] - 2026-09-06

First release. Tag `v0.1.0`, an annotated tag whose object is `69c8159` and whose commit is
`2add129e65d04759ce67c77520208b854c05dcee`.

**Package digest, read from the Hex API rather than from a terminal:**

    $ curl -s https://hex.pm/api/packages/beam_mcp/releases/0.1.0 | jq '{checksum, inserted_at, has_docs}'
      checksum:     b8c351933260d90844eae1614ae4759cf979d4a524ee139fbbef1c2dfaab5e7f
      inserted_at:  2026-09-06T20:57:51.749883Z
      has_docs:     true
      requirements: ["jason"]

The registry's own value is the one recorded, because a checksum printed by the machine that
built the tarball attests to that machine and not to what a consumer will fetch.

### Why 0.1.0 was not published at `c5da02f`

The extraction was complete and the gate was green, and the package was still not fit to
publish. A revision check found the reason:

> **a `2026-07-28` request answered with a `2024-11-05`-shaped result that looks like success.**

A client speaking the current revision sent `tools/list` carrying its version and capabilities
in `_meta`, exactly as that revision requires, and got back a well-formed result, with no
`resultType`, no `_meta` `serverInfo`, and none of the fields the revision mandates. Not an
error a client could act on. A wrong answer wearing the shape of a right one.

The specification names this case itself: a modern client against a legacy server may be
rejected, met with silence, *"or even process an era-ambiguous method under legacy semantics."*
Publishing that under a name as general as `beam_mcp` would have put a library on Hex that
fails quietly against the revision most evaluators would try first.

### Added

- The MCP protocol core as a standalone package: `BeamMCP.Server`,
  `BeamMCP.Transport.Stdio`, `BeamMCP.Schema`, `BeamMCP.ToolSpec` (`083838e`).
- `BeamMCP.ToolCatalog`, a behaviour, and a published dispatch callback type. Injection
  without a specification is a claim with nothing behind it (`083838e`).
- `:input_schema` on `ToolSpec`. The catalog supplies a tool's schema, `tools/list` advertises
  it and `tools/call` enforces the same one (`c5da02f`).
- **Dual-era protocol support: `2026-07-28` and `2025-11-25`.** `server/discover`, per-request
  `_meta` version handling, `resultType` and `_meta` `serverInfo` on modern results, and
  `UnsupportedProtocolVersionError` (`-32022`) listing the supported set.
- A quality gate (`tools/gate.sh`) and CI, with no ratchet baseline (`ee63228`).
- Transport tests, with coverage demonstrated by mutation (`13a6238`).
- `README.md`, `CONVENTIONS.md`.

### Changed

- The tool-name check routes through the injected catalog. Previously `tools/list` honoured
  the injected catalog while `tools/call` consulted a hardcoded one, so a tool could be
  advertised and then refused (`083838e`).
- `:dispatch` and `:tool_catalog` are injected; `:tool_catalog` is required (`083838e`).
- The advertised server name is a `:server_name` option defaulting to `beam_mcp` (`083838e`),
  and the advertised version is read from the project config rather than restated in the
  source (`1ac057e`).
- Argument keys are derived from the tool's schema; values pass through unchanged, since
  coercing a string to a domain term belongs to the host (`c5da02f`).

### Fixed

- **Error payloads no longer carry `inspect/1` output.** A failed call returned Elixir term
  syntax (a map literal and a bare atom) to a client with no way to parse it and no reason
  to know the server's language. `structuredContent` now carries the error as a JSON object
  and `content` carries a sentence.

### Removed

- Per-tool `input_schema/1` clauses, `input_schema_for/1`, the hardcoded argument-key
  allowlist and the domain value coercion: one consumer's domain data in a generic module
  (`c5da02f`).
- **`2024-11-05` is no longer supported.** A client requesting it receives `-32022`.
- JSON-RPC batching is refused. It was added in `2025-03-26` and removed in `2025-06-18`, so
  it is required by exactly one revision of five and by neither of the two supported here.
- `ping` at the modern era. It was removed in `2026-07-28`; the legacy era still answers it.

### Not adopted, deliberately

Three optional items from `2025-11-25`, recorded so their absence is not read as an oversight:

- **JSON Schema 2020-12 dialect declaration.** `BeamMCP.Schema` is a deliberately small
  subset: `type`, `properties`, `required`, `additionalProperties`, bounds. Declaring a
  dialect it does not fully implement would claim more than it does.
- **`title` on tools.** Optional human-readable display name. Nothing in the package needs it,
  and a catalog that wants one can carry it when the field is supported end to end.
- **`icons` on tools.** Optional metadata, no consumer.

Each is additive and can be adopted without a breaking change.

### Known gaps

- CI has not run against this history at the time of writing; a committed workflow is not a
  working one until a run exists.
- Streamable HTTP and the rest of the non-stdio surface (see below).
- Streamable HTTP, `subscriptions/listen`, MRTR, tasks, authorization, elicitation, sampling
  and roots are not implemented. This is a stdio, tools-only server.
