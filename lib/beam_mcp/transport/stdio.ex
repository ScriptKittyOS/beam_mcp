# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.Stdio do
  @moduledoc """
  The stdio transport: newline-delimited JSON-RPC on standard input and output.

  This is the transport an MCP client launches as a child process, and `run/1` is the whole of
  its public surface. It reads one JSON message per line, hands it to the server module (the
  `:server` option, `BeamMCP.Server` by default), and writes the response as one line. End of
  input ends the loop.

  Responses are always newline-delimited. A request may arrive under the older `Content-Length`
  framing and is read, because a client that speaks it is not wrong to try, but nothing is
  written back in that form.

  ## Two ways of framing, and what ends the reading

  The reader is in one of two modes. In line mode every line is one message, which is the
  framing MCP specifies. A line that begins `Content-Length:` (in any case) at its first byte
  puts it in length mode for one frame: header lines to an empty line, then the stated number
  of bytes.

  One rule holds in both, from 1.0.2: **the reader places every byte, or it stops.** What it
  cannot place is answered once, one line is written to standard error, the rest of standard
  input is read and dropped to its end, and `run/1` returns `:ok`. Nothing after that point
  is served by this run, and when it returns nothing is left for another. The stop lasts as
  long as the run does: it is this process, reading to the end of input, that keeps what
  follows from a reader, and nothing is kept anywhere else. A host that ends a stopped run
  before the input has ended and starts another on the same input has that one read on,
  from wherever the first had got to. A server ends an HTTP
  connection after a request it could not frame for the same reason: what one reader could
  not read, a reader in front of it (a filter, an audit proxy) may have read as something,
  and whatever follows would be framed by a guess.

  In line mode, with the default `legacy_framing: true`, these end the reading (with `false`,
  only the last three; see the option below):

    * a line that is not JSON, whatever it holds (a length named in another spelling, with
      anything in front of the name, is one such line and needs no rule of its own);
    * a line the decoder refuses part-way: nested too deep, a repeated key, a number too long;
    * a line over #{1_048_576} bytes, since what it held past the bound went unread;
    * a carriage return anywhere in a line but directly before its line feed, since that is
      where another reader ends the line;
    * a line the input ends inside. A reader that waits for the line feed never held it.

  A line ends at a line feed and nowhere else. U+0085, U+2028 and U+2029 unescaped inside a
  string are text, as JSON has them (it forbids a string the characters under U+0020, the
  carriage return among them, and no others), and a line holding one is one message here, as
  it is to a reader that splits at the line feed: the SDKs' readers, Node's `readline`,
  Java's `BufferedReader.readLine`, Python's iteration over a text stream. Java's
  `Scanner.nextLine` and Python's `str.splitlines` end a line at each of the three (all
  measured, 2026-12-03) and read such a message as pieces that are no message. A filter in
  front must split at the line feed alone; this reader does not refuse a string for a
  character JSON allows it.

  A line that is JSON and is not an object (a number, an array, a string) is one whole message:
  it is answered `-32600`, and the next line is read. An object goes to the
  server, which answers a request and writes nothing for a notification or for a client's own
  response. An empty line is skipped.

  In length mode a header line ends at a carriage return and a line feed, and so does the
  empty line that ends the block, as the base protocol writes it. These end the reading: a
  length that is not plain decimal digits with at most spaces or tabs around them (a sign, a
  leading zero, any other character, more than 18 digits), a second `Content-Length`, a header line that is not a name, a colon and a
  value, a line in the block that ends at a line feed alone or holds another carriage return,
  and a block or a body the input ends inside. A frame the reader can place and will not serve (a length
  over the bound, a header line over the bound, a body that is not JSON) is answered, skipped
  to its last byte, and the loop goes on.

  Until 1.0.2 the reader went on, by lines, after a line or a block it could not place, and
  a request behind it was served; a line feed alone ended a header line; and a last line with
  no line feed was served.

  A filter that stands in front of this transport has to frame the way it does, in both modes.
  One that reads lines only does not see a request that arrives in a `Content-Length` frame,
  and one that reads frames only takes a line for a header. With `legacy_framing: false`
  (below) there is one mode, the line, and a filter that reads lines sees every request served.

  ## The `:legacy_framing` option: lines only

    * `:legacy_framing`, `true` or `false`, default `true` (from 1.1.0). `false` turns the length
      mode off. A line that begins `Content-Length:` is then a line that is not JSON: it is
      answered `-32700` and the next line is read. What followed it is read as lines: an empty
      line is skipped, and a body that is a whole line of JSON is served, as a reader of lines
      would pass it on. With one framing every reader of lines places a line where this one does, so
      a line the decoder refuses (not JSON, nested too deep, a repeated key, a number too long)
      is answered and the next line read too; the requests served are the ones a reader of lines
      sees. A carriage return inside a line, a line over the bound and a line the input ends
      inside still end the reading: there a reader of lines may place a line where this one did
      not.

  No MCP revision frames a message by `Content-Length`; the mode exists because the tree this
  package came from spoke LSP framing by mistake. **The default turns to `false` at 2.0.** A
  host whose clients speak MCP's framing can set `legacy_framing: false` now; one with a client
  that sends `Content-Length` frames keeps the default through 1.x.

  A line that is not UTF-8 is refused. Through 1.0.2, on OTP 27 in line mode, it was not:
  that release's device hands over each byte that is not UTF-8 as the Latin-1 character of
  the same number, and reads the rest of the input as Latin-1 from there. From 1.1.0 the
  floor is OTP 28, whose device hands over bytes.

  Whoever can write to this transport already has the host's privileges, which is why the
  package does not authenticate here and `BeamMCP.Transport.HTTP` requires an `:authorize`
  option with no default.

      BeamMCP.Transport.Stdio.run(
        catalog: MyApp.Catalog,
        dispatch: &MyApp.Dispatch.call/3,
        server_name: "my-app"
      )

  Options are `BeamMCP.Server.new/1`'s, and two of this transport's own (`:server` and
  `:legacy_framing`, below); `:catalog` is required.

  ## The `:server` option: a module above the core

    * `:server`, a module, default `BeamMCP.Server`. The loop calls `c:BeamMCP.Server.new/1`
      once with the other options, `c:BeamMCP.Server.handle_message/2` per message and
      `c:BeamMCP.Server.shutdown?/1` after each, through the module and through no literal. A host that puts a wrapper above the core (one that
      answers a method itself, or holds the state of a multi-round-trip request the core will
      never hold) passes it here; `BeamMCP.Transport.HTTP` takes the same module. The
      callbacks are declared on `BeamMCP.Server`, so a wrapper writes `@behaviour BeamMCP.Server`.

  The check is structural, at the start of `run/1`, before a byte is read: the module compiles
  and exports the three functions, or `run/1` raises naming them. Not the behaviour: a host may
  wrap without declaring it. This transport reaches one function more than the HTTP transport
  because its loop must know when it ends, and a wrapper's state is the wrapper's: only it can
  say. The seam carries no state and decides no authority.
  """

  alias BeamMCP.Server

  # One line, and one legacy Content-Length frame, are each bounded at 1 MiB, as the HTTP body is.
  @max_line_bytes 1_048_576
  @max_body_bytes 1_048_576

  # The functions this transport reaches through `:server`, and only these. Three where the
  # HTTP transport reaches two: the loop asks the server whether it has ended, and a wrapper's
  # state is opaque here, so the wrapper answers. Structural, before the first read, for the
  # reasons the HTTP transport's `:catalog` check gives (`Code.ensure_compiled/1`; the export,
  # not the behaviour); the fault names every function so a host reads what a server must be
  # from the error.
  @server_functions [new: 1, handle_message: 2, shutdown?: 1]

  @doc """
  Runs the read/answer loop on standard input and output until end of input.

  Blocks the calling process. Options are passed to the server module's `c:BeamMCP.Server.new/1`
  -- by default `BeamMCP.Server.new/1` -- all but `:server`, which names that module, and
  `:legacy_framing`, which says whether a `Content-Length` frame is read (the module's
  documentation).
  """
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    {server, opts} = Keyword.pop(opts, :server, Server)
    {legacy, server_opts} = Keyword.pop(opts, :legacy_framing, true)
    validate_server!(server)
    validate_legacy_framing!(legacy)

    byte_exact!()
    name = BeamMCP.Refusal.server_name(server_opts)
    reading = %{max: values(Keyword.get(server_opts, :catalog)), legacy: legacy}
    loop(server, server.new(server_opts), reading, name)
  end

  defp validate_legacy_framing!(legacy) when is_boolean(legacy), do: :ok

  defp validate_legacy_framing!(other) do
    raise ArgumentError,
          "BeamMCP.Transport.Stdio's :legacy_framing must be true or false, got: " <>
            BeamMCP.Fault.shape(other)
  end

  # The wire is bytes, and the device is made to move them unchanged before the first read.
  # Elixir starts standard I/O in unicode mode under `-noshell` (`elixir`, `mix run`, a
  # release), and on such a device `IO.binread/2` returns one latin1 byte per character,
  # refuses a character above U+00FF with `{:error, {:no_translation, :unicode, :latin1}}` and
  # drops the buffered rest, and `IO.binwrite/2` encodes every non-ASCII byte twice: "é" left
  # as c3 83 c2 a9. Tests had driven a latin1 StringIO, so they never saw it; a real pipe did
  # (a review lane, measured). So the device is put in latin1 mode, where binread/binwrite
  # move bytes unchanged, a byte that is not UTF-8 included (measured on 28.5, and driven over
  # a real pipe in CI). Through 1.0.2 OTP 27 had a second mode: that release's device decodes
  # UTF-8 into characters whatever its mode says, so it was read as characters, and a byte that
  # was not UTF-8 reached the decoder as its latin1 reading (G-201). From 1.1.0 the floor is
  # OTP 28 and there is one mode.
  #
  # A device that refuses the mode is refused before the first read, not served wrongly.
  defp byte_exact! do
    case :io.setopts(:standard_io, encoding: :latin1) do
      :ok ->
        _ = :io.setopts(:standard_error, encoding: :latin1)
        :ok

      {:error, reason} ->
        raise ArgumentError,
              "BeamMCP.Transport.Stdio could not put standard I/O in latin1 mode, " <>
                "which it needs to move the wire's bytes unchanged: #{inspect(reason)}"
    end
  end

  # One byte. The line reader counts bytes.
  defp read_unit, do: IO.binread(:stdio, 1)

  # Up to `n` bytes, fewer only at the end of input; `:eof` when there are none.
  defp read_upto(n), do: IO.binread(:stdio, n)

  defp write(device, iodata), do: IO.binwrite(device, iodata)

  defp validate_server!(server) do
    compiled? =
      is_atom(server) and server != nil and match?({:module, _}, Code.ensure_compiled(server))

    unless compiled? and
             Enum.all?(@server_functions, fn {f, a} -> function_exported?(server, f, a) end) do
      raise ArgumentError, """
      BeamMCP.Transport.Stdio's :server option must be a module exporting new/1,
      handle_message/2 and shutdown?/1 -- BeamMCP.Server, the default, or a module above it
      implementing the BeamMCP.Server behaviour.

      Got: #{inspect(server)}
      """
    end

    server
  end

  # Through `server` and no literal: a call naming BeamMCP.Server in this loop would serve the
  # default whatever the host passed, and a census over the transports refuses one.
  defp loop(server, state, reading, name) do
    case read_message(reading) do
      :eof ->
        :ok

      {:ok, message} ->
        case serve(server, state, message, name) do
          {:cont, next_state} -> loop(server, next_state, reading, name)
          :stop -> :ok
        end

      # A frame this reader placed to its last byte and will not serve.
      {:error, reason} ->
        answer = refusal(reason)
        refused(BeamMCP.Refusal.class(reason), answer, name)
        write_message(answer)
        loop(server, state, reading, name)

      # Something this reader cannot place. It is answered, and nothing after it is served:
      # any next read would frame the rest by a guess. The stop is the input's, not the
      # call's. `run/1` returns `:ok` here as it does at the end of input, and a host may run
      # it again (a supervisor restarting its child), from any process, under any group
      # leader in front of the same input; so the rest is read to its end and dropped, and
      # a later run finds nothing. (The 1.0.2 candidate kept a mark per group leader instead:
      # a run under another one did not find it, and it stayed for the node's life.)
      {:halt, reason} ->
        answer = refusal(reason)
        refused(BeamMCP.Refusal.class(reason), answer, name)
        write_message(stopped(answer))

        report(
          "standard input could not be framed (#{cause(reason)}); " <>
            "the rest of standard input is read and dropped"
        )

        drop_rest()
    end
  end

  # The one event for a refusal (BeamMCP.Refusal); a host fault is logged as one, and is not.
  defp refused(:host_fault, _answer, _name), do: :ok

  defp refused(class, %{"error" => %{"code" => code}}, name),
    do: BeamMCP.Refusal.emit(class, %{transport: :stdio, server_name: name, code: code})

  defp stopped(%{"error" => %{"message" => message} = error} = answer),
    do: %{answer | "error" => %{error | "message" => message <> "; reading stops here"}}

  # A name for standard error, never a value: a decoder's reason can hold the client's bytes.
  defp cause(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp cause({name, _}) when is_atom(name), do: Atom.to_string(name)
  defp cause({name, _, _}) when is_atom(name), do: Atom.to_string(name)

  @drop_chunk 65_536

  # A read that fails ends it as the end of input does: the device has no more to give.
  defp drop_rest do
    read = IO.binread(:stdio, @drop_chunk)

    if is_binary(read), do: drop_rest(), else: :ok
  end

  # One decoded message: what is written for it, and `{:cont, state}` to read the next or
  # `:stop`.
  #
  # An id is a string or an integer (the rule and its reasons are on the core's first clause
  # for a message). Refused here as well, so that no path of this loop, the fault path below
  # included, answers with a value that is not an id.
  defp serve(_server, state, %{"id" => id}, name) when not (is_binary(id) or is_integer(id)) do
    answer = error(nil, -32_600, "Invalid Request: id must be a string or an integer")
    refused(:id, answer, name)
    write_message(answer)
    {:cont, state}
  end

  defp serve(server, state, %{} = message, _name) do
    {next_state, response} = answer(server, state, message)

    cond do
      response ->
        write_message(response)

      # A REQUEST IS ANSWERED. A message with an id and a method is one. The core answers
      # every request; a module passed as `:server` that returns none for one has a fault,
      # and its client is told so rather than left waiting on a line that is not coming. A
      # notification, and a client's own response, get no line.
      is_map_key(message, "id") and is_map_key(message, "method") ->
        report(
          "#{inspect(server)}.handle_message/2 returned no response to a request; " <>
            "it is answered -32603"
        )

        write_message(error(message["id"], -32_603, "Internal error"))

      true ->
        :ok
    end

    if server.shutdown?(next_state), do: :stop, else: {:cont, next_state}
  end

  defp serve(_server, state, other, name) do
    answer = error(nil, -32_600, "Expected a JSON object, got #{BeamMCP.JSON.type_of(other)}")
    refused(:not_json, answer, name)
    write_message(answer)
    {:cont, state}
  end

  # A host fault -- the catalog, the dispatch function or a hook raising, throwing or exiting
  # -- is answered -32603 with the request's id and the loop goes on, as the HTTP transport
  # answers it 500: a fault in one request is not the end of the pipe. The log line carries
  # arities, never arguments (the same frames the :telemetry exception event carries).
  defp answer(server, state, message) do
    server.handle_message(state, message)
  catch
    kind, reason ->
      report(BeamMCP.Fault.line(kind, reason, __STACKTRACE__))
      {state, error(Map.get(message, "id"), -32_603, "Internal error")}
  end

  # Every refusal names its cause in the message and carries no data: an inspected term
  # would carry the client's own bytes back to it (a parse error's token) or an internal
  # atom, and neither is the client's business. One exception, on purpose: a repeated key is
  # named, because the client cannot find it otherwise, and `inspect/1` cuts it (a test holds
  # the refusal under 64 KB in bytes for a key of any length).
  defp refusal({:nesting, _depth, max}),
    do: error(nil, -32_600, "Request body nests deeper than #{max} levels")

  defp refusal({:duplicate_key, key}),
    do: error(nil, -32_600, "Request body repeats a key: duplicate key #{inspect(key)}")

  defp refusal({:number_too_long, max}),
    do: error(nil, -32_600, "Request body carries a number longer than #{max} characters")

  # Answered with the request's id when the body names one, once, as a string or an integer:
  # the survey that asked for the count read it, so the client can match the refusal.
  defp refusal({:value_count, values, max, id}),
    do: error(id, -32_600, "Request body carries #{values} values, past the #{max} it may")

  defp refusal({:host_fault, id}), do: error(id, -32_603, "Internal error")

  # A size refusal is -32600, as the HTTP transport's is: one vector, one code on every
  # transport. Only bytes that are not JSON are a parse error.
  defp refusal(:frame_too_large),
    do: error(nil, -32_600, "Request line exceeds #{@max_line_bytes} bytes")

  defp refusal(:declared_frame_too_large),
    do: error(nil, -32_600, "Request frame exceeds #{@max_body_bytes} bytes")

  defp refusal(:repeated_content_length),
    do: error(nil, -32_600, "Request frame states Content-Length twice")

  defp refusal(:truncated_frame),
    do: error(nil, -32_600, "Request frame ended before its stated length")

  defp refusal(:truncated_line),
    do: error(nil, -32_600, "Request line ended before its line feed")

  defp refusal(:carriage_return),
    do: error(nil, -32_600, "Request line holds a carriage return that does not end it")

  defp refusal(:read_failed),
    do: error(nil, -32_603, "Standard input could not be read")

  defp refusal(reason) when reason in [:invalid_content_length, :invalid_frame_header],
    do: error(nil, -32_700, "Parse error: #{reason}")

  defp refusal(_decode_error), do: error(nil, -32_700, "Parse error: body is not valid JSON")

  defp error(id, code, message),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  # MCP stdio framing is newline-delimited JSON-RPC. The spec at 2024-11-05 and every
  # revision since, including both revisions this server speaks:
  #
  #   "Messages are delimited by newlines, and MUST NOT contain embedded newlines."
  #
  # This previously implemented LSP framing (Content-Length headers), so no conformant
  # MCP client could complete a handshake. Content-Length is still accepted on read so
  # existing callers keep working, but responses are always newline-delimited.
  defp read_message(reading) do
    case read_line() do
      :eof -> :eof
      {:error, _reason} -> {:halt, :read_failed}
      {:line, line, :lf} -> message_in(line, reading)
      {:line, _line, :eof} -> {:halt, :truncated_line}
      {:too_long, %{head: head}} -> {:halt, over_long(head, legacy?(reading))}
    end
  end

  # What a line held past the bound went unread: a length, a carriage return and a second
  # line, anything. If it began a frame, its length is what went unread.
  defp over_long(head, legacy),
    do:
      if(legacy and content_length_header?(head),
        do: :invalid_content_length,
        else: :frame_too_large
      )

  # A line ends at its line feed, with one carriage return before it or none. Until 1.0.2
  # any number of them was trimmed, and one inside a line was the JSON white space it is: a
  # reader that ends a line at a carriage return (many do) read two lines, or a second
  # length, from the bytes this one read as one.
  #
  # A line that is not a message ends the reading. Through 1.0.1 it was answered and the next
  # line read, and a line some reader takes for a header (`Content-Length : 47`, the name
  # with a space in front) had the frame's body served line by line. The 1.0.2 candidate
  # listed such spellings; a review found more (U+3000 in front, a megabyte in front), and a
  # list has no last entry. So there is none: JSON, or the end.
  #
  # WITH THE LENGTH MODE OFF (`legacy_framing: false`) there is one framing, the line, and
  # every reader of lines places a line where this one does: a line that begins
  # `Content-Length:` is a line that is not JSON, and a line the decoder refuses was still a
  # whole line. Each is answered and the next line read, so the requests served are the ones
  # a reader of lines sees. A bare carriage return, a line past the bound and a line the
  # input ends inside still end the reading: there a reader of lines may place a line where
  # this one did not.
  defp message_in(line, %{max: max, legacy: legacy} = reading) do
    cond do
      line in ["", "\r"] -> read_message(reading)
      legacy and content_length_header?(line) -> read_legacy_framed(line, max)
      bare_carriage_return?(line) -> {:halt, :carriage_return}
      true -> line |> without_line_end() |> decode(max) |> or_halt(legacy)
    end
  end

  defp legacy?(%{legacy: legacy}), do: legacy

  # A line the reader placed and holds whole, refused only for what it carries, is answered
  # and the next line read: its framing was never in doubt. With the length mode off no
  # line's framing is in doubt.
  defp or_halt({:error, {kind, _, _, _}} = refused, _legacy) when kind == :value_count,
    do: refused

  defp or_halt({:error, {:host_fault, _id}} = refused, _legacy), do: refused
  defp or_halt({:error, _reason} = refused, false), do: refused
  defp or_halt({:error, reason}, true), do: {:halt, reason}
  defp or_halt(decoded, _legacy), do: decoded

  defp without_line_end(line) do
    if String.ends_with?(line, "\r"),
      do: binary_part(line, 0, byte_size(line) - 1),
      else: line
  end

  # A carriage return anywhere but at the end of the line.
  defp bare_carriage_return?(line) do
    case :binary.match(line, "\r") do
      :nomatch -> false
      {at, 1} -> at != byte_size(line) - 1
    end
  end

  # Reads one line, refusing to allocate past @max_line_bytes. The cap has to bound the read,
  # not merely inspect its result. The line is built as one binary -- the runtime's append
  # optimisation keeps that near a byte per byte -- where a list of one-byte binaries cost
  # the loop ~40 bytes of heap per byte of line (a review lane measured 46-67 MiB for a 1 MiB
  # line).
  #
  # The answer says how the line ended, `:lf` or `:eof`, since a line the input ends inside
  # is not a line. For one over the bound it is the line's first bytes, enough to tell what
  # kind of line it was, how it ended, and where its carriage returns stood: `:none`, `:end`
  # (one, directly before the line feed) or `:bare` (any other).
  @line_head_bytes 64

  defp read_line(acc \\ <<>>)

  # A line of exactly the bound is admitted; the byte past it is the refusal, so "exceeds"
  # is true of every line refused (until this change the boundary byte itself was refused).
  defp read_line(acc) when byte_size(acc) > @max_line_bytes do
    {pending?, bare?} =
      case :binary.match(acc, "\r") do
        :nomatch -> {false, false}
        {at, 1} when at == byte_size(acc) - 1 -> {true, false}
        _earlier -> {false, true}
      end

    {ended, carriage_return} = drain_line(pending?, bare?)

    {:too_long,
     %{
       head: binary_part(acc, 0, @line_head_bytes),
       ended: ended,
       carriage_return: carriage_return
     }}
  end

  defp read_line(acc) do
    case read_unit() do
      :eof when acc == <<>> -> :eof
      :eof -> {:line, acc, :eof}
      {:error, reason} -> {:error, reason}
      "\n" -> {:line, acc, :lf}
      unit -> read_line(acc <> unit)
    end
  end

  # The rest of an over-long line, read unit by unit to its line feed (or the end of input)
  # and dropped: nothing of it is buffered. `pending?` is a carriage return just read, which
  # is the line's end if the line feed is next; `bare?` is one with anything after it.
  defp drain_line(pending?, bare?) do
    case read_unit() do
      "\n" -> {:lf, carriage_returns(pending?, bare?)}
      "\r" -> drain_line(true, bare? or pending?)
      unit when is_binary(unit) -> drain_line(false, bare? or pending?)
      _eof_or_error -> {:eof, carriage_returns(pending?, bare?)}
    end
  end

  defp carriage_returns(_pending?, true), do: :bare
  defp carriage_returns(true, false), do: :end
  defp carriage_returns(false, false), do: :none

  # The values a body may carry are the catalog's answer for it, as on the HTTP transport
  # (`BeamMCP.Catalog.max_values/2`). The catalog is host code: a fault in it is logged as
  # every host fault here is, and answered -32603 with the request's id.
  defp decode(body, max) do
    case BeamMCP.JSON.decode(body, max) do
      {:error, {:budget, {:host_fault, kind, reason, stacktrace}, id}} ->
        report(BeamMCP.Fault.line(kind, reason, stacktrace))
        {:error, {:host_fault, id}}

      decoded ->
        decoded
    end
  end

  defp values(catalog) do
    fn survey ->
      try do
        BeamMCP.Catalog.max_values(catalog, survey)
      catch
        kind, reason -> {:host_fault, kind, reason, __STACKTRACE__}
      end
    end
  end

  # Only the prefix is downcased: `String.downcase/1` over the whole line builds a list per
  # character, and on a 1 MiB line that was 40 MiB of heap for a fifteen-byte question (a
  # sampler in the test suite found it; the reader itself keeps the line off-heap).
  @content_length "content-length:"
  @content_length_bytes byte_size(@content_length)

  defp content_length_header?(line) when byte_size(line) < @content_length_bytes, do: false

  defp content_length_header?(line) do
    line
    |> binary_part(0, @content_length_bytes)
    |> String.downcase(:ascii)
    |> Kernel.==(@content_length)
  end

  # Legacy LSP-style framing, retained for callers written against the old behaviour.
  #
  # Length mode skips bytes it does not decode: the header block, and the body of a frame it
  # refuses. So every byte has to be placed, and one rule holds for the whole block: what
  # cannot be placed exactly is the last thing read. Three findings of the 1.0.2 review were
  # this reader going on after it had lost its place, each with a request inside the frame
  # served (a real pipe, 1.0.1): a length that did not parse was answered and the block read
  # as lines; a second `Content-Length` was skipped unread and the first one framed the body;
  # an over-long header after a refused length ended the header skip early, so headers were
  # counted as body and the body's tail was left on the pipe.
  #
  # A header line ends at CR LF and so does the empty line that ends the block, as the base
  # protocol writes them. Until 1.0.2 a line feed alone ended either, and for
  # `Content-Length: N`, LF, LF, N bytes, CR LF CR LF and a message, a reader that holds to
  # CR LF took the N bytes for part of a header value and the message for the frame.
  #
  #   * the length unread, a second length, a header line that is no header, a line ended at
  #     a line feed alone, the input ended inside the block: halt;
  #   * a header line over the line bound, or a length over the cap: the stated bytes are read
  #     and dropped in chunks, never buffered, the frame is refused by name, the loop goes on;
  #   * otherwise the stated bytes are the body.
  defp read_legacy_framed(first_line, max) do
    with true <- String.ends_with?(first_line, "\r"),
         <<_name::binary-size(@content_length_bytes), value::binary>> =
           without_line_end(first_line),
         {:ok, length} <- declared_length(value) do
      case rest_of_block(:exact) do
        :eof -> {:halt, :truncated_frame}
        :lost -> {:halt, :invalid_frame_header}
        :repeated -> {:halt, :repeated_content_length}
        _placed when length > @max_body_bytes -> drain_frame(length, :declared_frame_too_large)
        :long_header -> drain_frame(length, :frame_too_large)
        :exact -> read_legacy_body(length, max)
      end
    else
      false -> {:halt, :invalid_frame_header}
      :unreadable -> {:halt, :invalid_content_length}
    end
  end

  # One spelling of a length: decimal digits with no sign and no leading zero, at most 18 of
  # them, with spaces or tabs around. `Integer.parse/1` after `String.trim/1` read "+5", "05"
  # and a value wrapped in any Unicode white space, each of which another reader may refuse or
  # read as another number. 18 digits is under 2^63, and no pipe carries a frame that long.
  @max_length_digits 18

  defp declared_length(<<c, rest::binary>>) when c in [?\s, ?\t], do: declared_length(rest)
  defp declared_length(<<?0, rest::binary>>), do: length_ends(rest, 0)

  defp declared_length(<<d, _::binary>> = digits) when d in ?1..?9,
    do: length_digits(digits, 0, 0)

  defp declared_length(_other), do: :unreadable

  defp length_digits(<<d, rest::binary>>, sum, count)
       when d in ?0..?9 and count < @max_length_digits,
       do: length_digits(rest, sum * 10 + (d - ?0), count + 1)

  defp length_digits(rest, sum, _count), do: length_ends(rest, sum)

  defp length_ends(<<c, rest::binary>>, sum) when c in [?\s, ?\t], do: length_ends(rest, sum)
  defp length_ends(<<>>, sum), do: {:ok, sum}
  defp length_ends(_other, _sum), do: :unreadable

  # The block's remaining lines, to the empty line that ends it, each under the same bound as
  # any line (a lane sent 64 MiB on one of them and it was read whole). The answer:
  #
  #   * `:exact`: header lines only;
  #   * `:long_header`: one of them was over the bound, and began as a header that is not a
  #     length. It is dropped, and the frame still ends where its length says;
  #   * `:repeated`: a second `Content-Length`, read or over the bound;
  #   * `:lost`: a line that is not a header (no name, white space in the name, no colon; a
  #     line of spaces is such a line and not the end of the block), a line that does not end
  #     at CR LF or holds another carriage return, or a read that failed;
  #   * `:eof`: the input ended inside the block.
  #
  # The last three end the reading, so the block is read no further once one is known.
  defp rest_of_block(seen) do
    case read_line() do
      :eof -> :eof
      {:error, _reason} -> :lost
      {:line, _line, :eof} -> :eof
      {:line, "\r", :lf} -> seen
      {:line, line, :lf} -> next_in_block(seen, header_kind(line))
      {:too_long, %{ended: :eof}} -> :eof
      {:too_long, long} -> next_in_block(seen, long_header_kind(long))
    end
  end

  defp next_in_block(_seen, kind) when kind in [:lost, :repeated], do: kind
  defp next_in_block(:long_header, _kind), do: rest_of_block(:long_header)
  defp next_in_block(:exact, kind), do: rest_of_block(kind)

  # A carriage return inside a header line is where another reader ends the line, and what
  # follows it there may be a second length (`X: a\rContent-Length: 0`): such a line is not
  # one this reader can say it placed. Nor is one with no carriage return before its line
  # feed, the empty line that would end the block included.
  defp header_kind(line) do
    cond do
      content_length_header?(line) -> :repeated
      not String.ends_with?(line, "\r") -> :lost
      bare_carriage_return?(line) -> :lost
      header_name?(line, 0) -> :exact
      true -> :lost
    end
  end

  defp long_header_kind(%{head: head, carriage_return: carriage_return}) do
    cond do
      content_length_header?(head) -> :repeated
      carriage_return != :end -> :lost
      header_name?(head, 0) -> :long_header
      true -> :lost
    end
  end

  # A header name is one or more visible ASCII characters other than the colon that ends it.
  defp header_name?(<<?:, _::binary>>, seen), do: seen > 0

  defp header_name?(<<c, rest::binary>>, seen) when c in 0x21..0x7E,
    do: header_name?(rest, seen + 1)

  defp header_name?(_other, _seen), do: false

  # The stated length is the frame. A body the input ends inside is not one: until 1.0.2 it
  # was decoded and served, though a reader in front that waits for the stated bytes never
  # held a whole frame to look at. A length of nothing asks the device for nothing.
  defp read_legacy_body(0, max), do: decode("", max)

  defp read_legacy_body(length, max) do
    case read_upto(length) do
      :eof -> {:halt, :truncated_frame}
      {:error, _reason} -> {:halt, :read_failed}
      body when byte_size(body) < length -> {:halt, :truncated_frame}
      body -> decode(body, max)
    end
  end

  # The header block is behind the reader when this runs: every byte counted here is body.
  defp drain_frame(length, reason) do
    case drain_bytes(length) do
      :ok -> {:error, reason}
      :read_failed -> {:halt, :read_failed}
    end
  end

  @drain_chunk 65_536

  defp drain_bytes(0), do: :ok

  defp drain_bytes(remaining) do
    case read_upto(min(remaining, @drain_chunk)) do
      :eof -> :ok
      {:error, _reason} -> :read_failed
      chunk -> drain_bytes(remaining - byte_size(chunk))
    end
  end

  # Always newline-delimited, per the MCP stdio binding. Jason never emits a raw
  # newline inside a JSON scalar, so the "MUST NOT contain embedded newlines"
  # requirement holds.
  #
  # A response the encoder refuses (a host's error reason carrying non-UTF-8 bytes or a pid,
  # a resource text that is not UTF-8) is answered -32603 with the request's id, and the loop
  # goes on: before 0.10.1 the encoder's raise ended the loop with nothing written.
  defp write_message(message) do
    line =
      try do
        BeamMCP.JSON.encode!(message)
      rescue
        e ->
          # The exception's name, not its message: the encoder's message quotes the bytes it
          # refused, and those are the host's.
          report("a response could not be encoded as JSON (#{inspect(e.__struct__)})")
          BeamMCP.JSON.encode!(error(Map.get(message, "id"), -32_603, "Internal error"))
      end

    write(:stdio, [line, "\n"])
  end

  # Everything this transport reports goes to standard error, never to standard output: on
  # stdio, standard output is the protocol, and the MCP stdio binding gives a server standard
  # error for its logging. Before 0.10.1 these went through Logger, whose default handler
  # writes to standard output, so a client that made the core fault received the report --
  # a stack, file paths, its own bytes -- as non-JSON lines on the protocol channel.
  defp report(text), do: write(:standard_error, ["beam_mcp: ", text, "\n"])
end
