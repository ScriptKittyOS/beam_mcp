<!--
SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
SPDX-License-Identifier: Apache-2.0
-->

# Telemetry: what a request was refused for

From `1.1.0`, every request this package refuses before it reaches the host's dispatch
function emits one `:telemetry` event. A host can count refusals by class, alert on a class
it never expects, or build its own tripwire on them. The dispatch and connectome events are in
[`connectome-observed.md`](connectome-observed.md).

| event | measurements | metadata |
| -- | -- | -- |
| `[:beam_mcp, :request, :refused]` | `system_time`, `monotonic_time`; over HTTP `duration` (native units, from the request's arrival to its refusal); `bytes` when the body had been read in full (its size) | `class`, `server_name`; from a transport, `transport` (`:http` or `:stdio`) and `code` (the JSON-RPC error code answered), and over HTTP `status`; from the server, `tool` |

**One event, the class in it.** The classes are an open set: a minor release may add one, and
a handler should treat a class it does not know as a refusal it does not know, not as an
error. A handler attached to this one event sees every class, the ones to come among them.

**Nothing the client sent is in it.** The class is an atom this package writes; the other
metadata is the server's name, the tool's name (the catalog's atom), the transport, and the
codes the client was answered. A refusal message may name what the client sent (a repeated
key); the event never does. `server_name` is the `:server_name` given to the transport's
options, as `BeamMCP.Server.new/1` takes it.

**A fault is not a refusal.** A fault in the host's code (its `authorize/1`, its catalog, its
dispatch function) is answered `-32603`, over HTTP with a `500`, and logged as a fault; it
emits no refusal event. A served request emits none.

## The classes

Each is a refusal row of [`threat-model.md`](threat-model.md).

| `class` | refused for | transports | answered |
| -- | -- | -- | -- |
| `:body_size` | a body or line past 1 MiB, or a body or frame declaring more (a body declaring more is refused before it is read: no `bytes`) | both | `413` / `-32600` |
| `:read_timeout` | a body not received within `:read_timeout` | HTTP | `408` / `-32600` |
| `:read_failed` | the adapter's or the device's read failed | both | `400` / `-32700`; stdio `-32603` |
| `:framing` | a body that does not declare its length (`transfer-encoding`); over stdio a line or frame the reader cannot place (a bare carriage return, a truncated line or frame, a bad or repeated `Content-Length`) | both | `411` / `-32600`; stdio `-32600` or `-32700` |
| `:content_type` | a media type other than JSON | HTTP | `415` / `-32600` |
| `:content_coding` | a content coding other than identity | HTTP | `415` / `-32600` |
| `:origin` | an `Origin` not allowed, or not valid UTF-8 | HTTP | `403` / `-32600`, or `400` / `-32020` |
| `:method` | an HTTP method other than `POST` | HTTP | `405` / `-32600` |
| `:header` | a header sent twice, not valid UTF-8, or disagreeing with the body; a protocol version or `_meta` the request may not carry | HTTP | `400` / `-32020`, `-32600` or `-32602` |
| `:authorize` | the host's `authorize/1` or `authorize_body/2` answering anything but `:ok` | HTTP | `403` / `-32600` |
| `:not_json` | bytes that are not JSON, an empty body, JSON that is not an object | both | `400` / `-32700` or `-32600` |
| `:depth` | nesting past the bound | both | `400` / `-32600` |
| `:number_length` | a number past its length | both | `400` / `-32600` |
| `:duplicate_key` | a key repeated in an object | both | `400` / `-32600` |
| `:value_count` | more values than the request admits | both | `400` / `-32600` |
| `:id` | an `id` that is not a string or an integer | both | `400` / `-32600` |
| `:arguments` | `tools/call` arguments the tool's schema does not admit | both, from the server | a tool result with `isError: true` |
| `:pattern_cost` | a `pattern` check past the work or the memory the string allows | both, from the server | a tool result with `isError: true` |

One refusal row has no class: "A resource uri read two ways". A `resources/read` uri that no
template matches is answered as a resource not found, whether the matcher refused what its
variable holds or the uri names nothing, and the package does not tell the two apart. It is
not counted as a refusal.

The last two are emitted by `BeamMCP.Server`, which serves both transports and does not know
which one carried the request: their metadata is `class`, `server_name` and `tool`, with no
`transport`, `code` or `status`.

Over stdio a refusal of the reader's (`:framing`, `:body_size`, `:read_failed`, and a decoder
class: `:depth`, `:number_length`, `:duplicate_key`, `:not_json` for bytes that are not
JSON) ends the input: what follows could only be framed by a guess. The event is emitted once,
before it ends. `:value_count`, `:id` and a non-object are answered and the next line is read.

## What a handler must not do

A handler runs in the process that refused the request, before the answer is written. One that
raises is detached by `:telemetry` and logged; one that blocks holds the answer. Keep it to a
counter or a message to another process.
