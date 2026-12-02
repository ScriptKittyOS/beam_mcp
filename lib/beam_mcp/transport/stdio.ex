# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.Stdio do
  @moduledoc """
  The stdio transport: newline-delimited JSON-RPC on standard input and output.

  This is the transport an MCP client launches as a child process, and `run/1` is the whole of
  its public surface. It reads one JSON message per line, hands it to the server module (the
  `:server` option, `BeamMCP.Server` by default), and writes the response as one line. A message that cannot be decoded is answered `-32700` and the
  loop continues; end of input ends it.

  Responses are always newline-delimited. A request may arrive under the older `Content-Length`
  framing and is read, because a client that speaks it is not wrong to try, but nothing is
  written back in that form.

  ## Two ways of framing, and what ends the reading

  The reader is in one of two modes. In line mode every line is one message, which is the
  framing MCP specifies. A line that begins `Content-Length:` (in any case) puts it in length
  mode for one frame: header lines to an empty line, then the stated number of bytes. In length
  mode the reader places every byte or it stops. A frame it can place and will not serve (a
  length over the bound, a header line over the bound) is answered, skipped to its last byte,
  and the loop goes on. A block it cannot place ends the loop: it is answered once, one line is
  written to standard error, `run/1` returns `:ok`, and no more of standard input is read.
  These are a length that is not plain decimal digits (a sign, a leading zero, any other
  character, more than 18 digits), a second `Content-Length`, a header line that is not a
  name, a colon and a value, and a block not ended by a line that is empty. On OTP 27 a frame
  holding a character from U+0080 to U+00FF ends the loop too: that release hands the reader
  characters, and for those it cannot tell one byte from two. Until 1.0.2 the reader went on
  after such a block, by lines, and a request inside the frame was served.

  A filter that stands in front of this transport has to frame the way it does, in both modes.
  One that reads lines only does not see a request that arrives in a `Content-Length` frame.

  Whoever can write to this transport already has the host's privileges, which is why the
  package does not authenticate here and `BeamMCP.Transport.HTTP` requires an `:authorize`
  option with no default.

      BeamMCP.Transport.Stdio.run(
        catalog: MyApp.Catalog,
        dispatch: &MyApp.Dispatch.call/3,
        server_name: "my-app"
      )

  Options are `BeamMCP.Server.new/1`'s, and one of this transport's own; `:catalog` is required.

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
  -- by default `BeamMCP.Server.new/1` -- all but `:server`, which names that module.
  """
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    {server, server_opts} = Keyword.pop(opts, :server, Server)
    validate_server!(server)
    byte_exact!()
    loop(server, server.new(server_opts))
  end

  # The wire is bytes, and the device is made to move them unchanged before the first read.
  # Elixir starts standard I/O in unicode mode under `-noshell` (`elixir`, `mix run`, a
  # release), and on such a device `IO.binread/2` returns one latin1 byte per character,
  # refuses a character above U+00FF with `{:error, {:no_translation, :unicode, :latin1}}` and
  # drops the buffered rest, and `IO.binwrite/2` encodes every non-ASCII byte twice: "é" left
  # as c3 83 c2 a9. Tests had driven a latin1 StringIO, so they never saw it; a real pipe did
  # (a review lane, measured). Two modes, by OTP release, both driven over a real pipe in CI:
  #
  #   * OTP 28 and later: the device in latin1 mode, where binread/binwrite move bytes
  #     unchanged, a byte that is not UTF-8 included (measured on 28.5);
  #   * OTP 27: the device decodes UTF-8 into characters whatever its mode says, so latin1 mode
  #     does not help there (CI's floor leg, measured). It is put in unicode mode and read as
  #     characters, whose UTF-8 is exactly the bytes sent. The one difference: a byte that is
  #     not UTF-8 reaches the decoder as its latin1 reading instead of being refused.
  #
  # A device that refuses the mode is refused before the first read, not served wrongly.
  @mode_key {__MODULE__, :mode}

  defp byte_exact! do
    {mode, encoding} =
      if otp_release() >= 28, do: {:bytes, :latin1}, else: {:chars, :unicode}

    case :io.setopts(:standard_io, encoding: encoding) do
      :ok ->
        _ = :io.setopts(:standard_error, encoding: encoding)
        Process.put(@mode_key, mode)
        :ok

      {:error, reason} ->
        raise ArgumentError,
              "BeamMCP.Transport.Stdio could not put standard I/O in #{encoding} mode, " <>
                "which it needs to move the wire's bytes unchanged: #{inspect(reason)}"
    end
  end

  defp otp_release, do: :erlang.system_info(:otp_release) |> List.to_integer()

  defp mode, do: Process.get(@mode_key, :bytes)

  # One unit: a byte, or (on OTP 27) a character of one to four bytes. The line reader counts
  # bytes, so its bound means the same in both modes.
  defp read_unit do
    case mode() do
      :bytes -> IO.binread(:stdio, 1)
      :chars -> IO.read(:stdio, 1)
    end
  end

  # Up to `n` bytes, fewer only at the end of input; `:eof` when there are none.
  defp read_upto(n) do
    case mode() do
      :bytes -> IO.binread(:stdio, n)
      :chars -> read_chars_upto(n, [])
    end
  end

  # A character is one to four bytes, so asking for a quarter of the bytes still wanted, and
  # never fewer than one character, never reads past `n`: what is read belongs to this frame
  # and not to the next.
  #
  # Two things make the count of bytes uncertain, and each is `{:error, :uncounted}`, which
  # ends the reading (until 1.0.2 the first was an error the loop went on from, mid-frame, and
  # the second was not looked for). A character that straddles `n`: the stated length ends
  # inside it. And a character from U+0080 to U+00FF: when the input holds a byte that is not
  # UTF-8, this release hands over each byte as the Latin-1 character of the same number
  # (measured on 27.3.4.20: ff c3 a9 arrive as three characters), so such a character was one
  # byte on the pipe or two, and nothing here can tell which. In UTF-8 those characters are
  # the ones that begin with the byte c2 or c3.
  defp read_chars_upto(0, acc), do: IO.iodata_to_binary(acc)

  defp read_chars_upto(n, acc) do
    case IO.read(:stdio, max(div(n, 4), 1)) do
      :eof when acc == [] ->
        :eof

      :eof ->
        IO.iodata_to_binary(acc)

      {:error, _} = error ->
        error

      data when byte_size(data) > n ->
        {:error, :uncounted}

      data ->
        if counted?(data),
          do: read_chars_upto(n - byte_size(data), [acc, data]),
          else: {:error, :uncounted}
    end
  end

  defp counted?(data), do: not String.contains?(data, [<<0xC2>>, <<0xC3>>])

  defp write(device, iodata) do
    case mode() do
      :bytes -> IO.binwrite(device, iodata)
      :chars -> IO.write(device, iodata)
    end
  end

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
  defp loop(server, state) do
    case read_message() do
      :eof ->
        :ok

      # An id is a string or an integer (the rule and its reasons are on the core's first
      # clause for a message). Refused here as well, so that no path of this loop, the
      # fault path below included, answers with a value that is not an id.
      {:ok, %{"id" => id}} when not (is_binary(id) or is_integer(id)) ->
        write_message(error(nil, -32_600, "Invalid Request: id must be a string or an integer"))
        loop(server, state)

      {:ok, %{} = message} ->
        {next_state, response} = answer(server, state, message)

        cond do
          response ->
            write_message(response)

          # A REQUEST IS ANSWERED. A message with an id and a method is one. The core
          # answers every request; a module passed as `:server` that returns none for one
          # has a fault, and its client is told so rather than left waiting on a line that
          # is not coming. A notification, and a client's own response, get no line.
          is_map_key(message, "id") and is_map_key(message, "method") ->
            report(
              "#{inspect(server)}.handle_message/2 returned no response to a request; " <>
                "it is answered -32603"
            )

            write_message(error(message["id"], -32_603, "Internal error"))

          true ->
            :ok
        end

        if server.shutdown?(next_state) do
          :ok
        else
          loop(server, next_state)
        end

      {:ok, other} ->
        write_message(
          error(nil, -32_600, "Expected a JSON object, got #{BeamMCP.JSON.type_of(other)}")
        )

        loop(server, state)

      {:error, reason} ->
        write_message(refusal(reason))
        loop(server, state)

      # A frame whose end this reader cannot place. It is answered, and nothing after it is
      # read: any next read would frame the rest by a guess.
      {:halt, reason} ->
        write_message(refusal(reason))

        report(
          "a Content-Length frame could not be placed (#{reason}); no more of standard input is read"
        )

        :ok
    end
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

  # A size refusal is -32600, as the HTTP transport's is: one vector, one code on every
  # transport. Only bytes that are not JSON are a parse error.
  defp refusal(:frame_too_large),
    do: error(nil, -32_600, "Request line exceeds #{@max_line_bytes} bytes")

  defp refusal(:declared_frame_too_large),
    do: error(nil, -32_600, "Request frame exceeds #{@max_body_bytes} bytes")

  defp refusal(:repeated_content_length),
    do: error(nil, -32_600, "Request frame states Content-Length twice; reading stops here")

  defp refusal(:uncounted_frame),
    do:
      error(
        nil,
        -32_600,
        "Request frame could not be counted in bytes on this runtime; reading stops here"
      )

  defp refusal(reason) when reason in [:invalid_content_length, :invalid_frame_header],
    do: error(nil, -32_700, "Parse error: #{reason}; reading stops here")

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
  defp read_message do
    case read_line_bounded() do
      :eof ->
        :eof

      {:error, reason} ->
        {:error, reason}

      # An over-long line is refused and the loop goes on, unless it began a length frame:
      # then its length went unread with the rest of it.
      {:too_long, head} ->
        if content_length_header?(head),
          do: {:halt, :invalid_content_length},
          else: {:error, :frame_too_large}

      {:ok_line, line} ->
        trimmed = String.trim_trailing(line, "\r")

        cond do
          trimmed == "" -> read_message()
          content_length_header?(trimmed) -> read_legacy_framed(trimmed)
          true -> decode(trimmed)
        end
    end
  end

  # Reads one newline-terminated line, refusing to allocate past @max_line_bytes. The cap has
  # to bound the read, not merely inspect its result. The line is built as one binary -- the
  # runtime's append optimisation keeps that near a byte per byte -- where a list of one-byte
  # binaries cost the loop ~40 bytes of heap per byte of line (a review lane measured 46-67
  # MiB for a 1 MiB line).
  @line_head_bytes 64

  defp read_line_bounded(acc \\ <<>>)

  # A line of exactly the bound is admitted; the byte past it is the refusal, so "exceeds"
  # is true of every line refused (until this change the boundary byte itself was refused).
  # The caller is handed the line's first bytes, enough to tell what kind of line it refused.
  defp read_line_bounded(acc) when byte_size(acc) > @max_line_bytes do
    drain_line()
    {:too_long, binary_part(acc, 0, @line_head_bytes)}
  end

  defp read_line_bounded(acc) do
    case read_unit() do
      :eof when acc == <<>> -> :eof
      :eof -> {:ok_line, acc}
      {:error, reason} -> {:error, reason}
      "\n" -> {:ok_line, acc}
      byte -> read_line_bounded(acc <> byte)
    end
  end

  # The rest of an over-long line, read byte by byte to its newline (or EOF) and dropped:
  # nothing of it is buffered, and nothing of it is read as the next frame.
  defp drain_line do
    case read_unit() do
      :eof -> :ok
      {:error, _} -> :ok
      "\n" -> :ok
      _ -> drain_line()
    end
  end

  defp decode(body), do: BeamMCP.JSON.decode(body)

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
  # The block is always read to its empty line first. Then:
  #
  #   * its length unread, a second length, or a header line that is no header: halt;
  #   * a header line over the line bound, or a length over the cap: the stated bytes are read
  #     and dropped in chunks, never buffered, the frame is refused by name, the loop goes on;
  #   * otherwise the stated bytes are the body.
  defp read_legacy_framed(first_line) do
    <<_name::binary-size(@content_length_bytes), value::binary>> = first_line
    length = declared_length(value)

    case {rest_of_block(:exact), length} do
      {:eof, _} ->
        :eof

      {:lost, _} ->
        {:halt, :invalid_frame_header}

      {:repeated, _} ->
        {:halt, :repeated_content_length}

      {_, :unreadable} ->
        {:halt, :invalid_content_length}

      {_, {:ok, length}} when length > @max_body_bytes ->
        drain_frame(length, :declared_frame_too_large)

      {:long_header, {:ok, length}} ->
        drain_frame(length, :frame_too_large)

      {:exact, {:ok, length}} ->
        read_legacy_body(length)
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

  # The block's remaining lines, read to the empty line that ends it whatever they hold, each
  # under the same bound as any line (a lane sent 64 MiB on one of them and it was read
  # whole). The answer is the worst thing seen:
  #
  #   * `:exact`: header lines only;
  #   * `:long_header`: one of them was over the bound, and began as a header that is not a
  #     length. It is dropped, and the frame still ends where its length says;
  #   * `:repeated`: a second `Content-Length`, read or over the bound;
  #   * `:lost`: a line that is not a header (no name, white space in the name, no colon; a
  #     line of spaces is such a line and not the end of the block), or a read that failed.
  defp rest_of_block(seen) do
    case read_line_bounded() do
      :eof ->
        :eof

      {:error, _reason} ->
        :lost

      {:too_long, head} ->
        rest_of_block(worse(seen, header_kind(head, :long_header)))

      {:ok_line, line} ->
        case line do
          empty when empty in ["", "\r"] -> seen
          _ -> rest_of_block(worse(seen, header_kind(line, :exact)))
        end
    end
  end

  defp header_kind(line, plain) do
    cond do
      content_length_header?(line) -> :repeated
      header_name?(line, 0) -> plain
      true -> :lost
    end
  end

  # A header name is one or more visible ASCII characters other than the colon that ends it.
  defp header_name?(<<?:, _::binary>>, seen), do: seen > 0

  defp header_name?(<<c, rest::binary>>, seen) when c in 0x21..0x7E,
    do: header_name?(rest, seen + 1)

  defp header_name?(_other, _seen), do: false

  @block_order [:exact, :long_header, :repeated, :lost]

  defp worse(a, b),
    do: Enum.max_by([a, b], fn kind -> Enum.find_index(@block_order, &(&1 == kind)) end)

  defp read_legacy_body(length) do
    case read_upto(length) do
      :eof -> :eof
      {:error, _reason} -> {:halt, :uncounted_frame}
      body -> decode(body)
    end
  end

  # The header block is behind the reader when this runs: every byte counted here is body.
  defp drain_frame(length, reason) do
    case drain_bytes(length) do
      :ok -> {:error, reason}
      :uncounted -> {:halt, :uncounted_frame}
    end
  end

  @drain_chunk 65_536

  defp drain_bytes(0), do: :ok

  defp drain_bytes(remaining) do
    case read_upto(min(remaining, @drain_chunk)) do
      :eof -> :ok
      {:error, _reason} -> :uncounted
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
