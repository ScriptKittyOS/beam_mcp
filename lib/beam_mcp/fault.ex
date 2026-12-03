# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Fault do
  @moduledoc false
  # What this package writes about a fault in the host's code: one line, bounded in bytes,
  # that says what the fault is and not the data it happened on. Every such write in the
  # package goes through here (a census holds that no other site formats one).
  #
  # WHY NOT `Exception.format/3`. It was the formatter until 1.0.2, on a stacktrace already
  # reduced to arities. The reason was written as it came, and three things came with it:
  #
  #   * the message of an exception, as raised. A tool that raises with its argument in the
  #     message handed a client the host's log: line breaks, a forged line after them, a
  #     terminal escape. On stdio the same text went to standard error, which an MCP client
  #     application often shows to its own model.
  #   * the term an exception failed on. The standard exceptions print it: a `MatchError` on
  #     a `Plug.Conn` wrote the conn, request headers included.
  #   * the arguments of a call an exit names. `GenServer.call(pid, {:check, conn})` on a
  #     dead process exits with `{:noproc, {GenServer, :call, [pid, {:check, conn}, 5000]}}`,
  #     and the line carried the `Authorization` header.
  #
  # WHAT IS WRITTEN INSTEAD.
  #
  #   * An exception is its type. If it holds a message as a string, which is text some code
  #     wrote to be read, that follows in quotes, cut at `@message_bytes`, with every
  #     character that could end the line or redraw it written as an escape. If its message
  #     is made from its fields, the shape of the fields follows in its place.
  #   * An Erlang error is named as Elixir names it (`:badarg` is `ArgumentError`), by the
  #     same rule.
  #   * An exit or a throw is the shape of its term.
  #   * The frames follow, as `BeamMCP.Stacktrace.arities/1` leaves them.
  #
  # THE SHAPE OF A TERM is what it is with no value in it: an atom is itself, a string is
  # `binary(n)`, a map `map(n)`, a list `list(n)`, a struct its name, a tuple the shapes of
  # its elements, and a module, a function and an argument list is `Mod.fun/arity`, as a
  # stacktrace frame is. Atoms are kept because they are what a reason is made of (`:noproc`,
  # `:timeout`, `:shutdown`) and are written in code, not by a client.
  #
  # The host loses nothing it cannot get: the `[:beam_mcp, :dispatch, :exception]` telemetry
  # event carries the reason as raised, to a handler the host wrote.
  #
  # TOTAL, because it runs inside catch clauses, where a raise of its own would replace the
  # host's fault: any term in any position yields a line.

  @message_bytes 256
  @line_bytes 4_096
  @brief_bytes 1_024
  @frames 8
  @depth 3
  @elements 8
  @count_limit 10_000

  @doc false
  @spec line(term(), term(), term()) :: String.t()
  def line(kind, reason, stacktrace) do
    frames = frames(stacktrace)

    ("** " <> what(kind, reason, frames) <> where(frames))
    |> finish(@line_bytes)
  rescue
    _ -> "** (a fault that could not be described)"
  catch
    _, _ -> "** (a fault that could not be described)"
  end

  @doc false
  @spec shape(term()) :: String.t()
  def shape(term) do
    term |> shape(@depth) |> finish(@line_bytes)
  rescue
    _ -> "term"
  end

  # A term the host returned on purpose (the reason it refused a caller with): its values
  # are the host's to log, so it is written as `inspect/1` writes it, on one line and
  # bounded.
  @doc false
  @spec brief(term()) :: String.t()
  def brief(term) do
    term
    |> inspect(limit: 16, printable_limit: @message_bytes, width: :infinity)
    |> finish(@brief_bytes)
  rescue
    _ -> shape(term)
  end

  # ---- what -----------------------------------------------------------------------------

  # `{:badarg, term}` is an Erlang error Elixir names by writing the term into a message
  # (`ArgumentError`, "argument error: " and `inspect(term)`), and a message is written. It
  # is named here and its term is a shape, as every other Erlang error's is.
  defp what(:error, {:badarg, term}, _frames),
    do: "(ArgumentError) " <> shape(term, @depth)

  defp what(:error, reason, frames) do
    case if(is_exception(reason), do: reason, else: normalize(reason, frames)) do
      nil -> "(error) " <> shape(reason, @depth)
      exception -> "(" <> type(exception) <> ")" <> said(exception)
    end
  end

  defp what(kind, reason, _frames) when kind in [:exit, :throw],
    do: "(" <> Atom.to_string(kind) <> ") " <> shape(reason, @depth)

  defp what(kind, reason, _frames),
    do: "(" <> shape(kind, 1) <> ") " <> shape(reason, @depth)

  defp normalize(reason, frames) do
    case Exception.normalize(:error, reason, frames) do
      exception when is_exception(exception) -> exception
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp type(%{__struct__: type}), do: inspect(type)

  # TWO MESSAGES ARE ELIXIR'S, MADE FROM A TERM, and they arrive made when the fault was
  # caught with `rescue`, which hands over the exception and not the reason (the HTTP
  # transport's sites do; the clause above never saw them, and the first fix was that
  # clause alone): `{:badarg, term}` as "argument error: " and the term inspected, and
  # arithmetic that failed as "bad argument in arithmetic expression: " and its operands,
  # when the stacktrace held them. The term cannot be had back from the text, so the text
  # is cut where the term begins. A host's own message that begins the same way loses what
  # follows the colon.
  #
  # EVERY OTHER MESSAGE IS ITS AUTHOR'S WORDS and is written, cut and escaped. Some quote
  # what the code was given (`Date.from_iso8601!/1`: "cannot parse \"...\" as date"), so a
  # callback that hands a client's text to such a function puts up to @message_bytes of it
  # in the line; the threat model says so. There is no telling such a message from one a
  # host wrote to be read, and those two above are different in kind: a term printed whole.
  defp said(%{message: "argument error: " <> _term}),
    do: " " <> quoted("argument error") <> " (its term is not written)"

  defp said(%{message: "bad argument in arithmetic expression: " <> _operands}),
    do: " " <> quoted("bad argument in arithmetic expression") <> " (its term is not written)"

  defp said(%{message: message}) when is_binary(message), do: " " <> quoted(message)

  defp said(exception) do
    fields =
      exception
      |> Map.drop([:__struct__, :__exception__])
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Enum.sort_by(fn {key, _value} -> shape(key, 0) end)
      |> Enum.take(@elements)
      |> Enum.map_join(", ", fn {key, value} -> field(key) <> " " <> shape(value, @depth) end)

    if fields == "", do: "", else: " " <> fields
  end

  defp field(key) when is_atom(key), do: Atom.to_string(key) <> ":"
  defp field(key), do: shape(key, 0) <> " =>"

  # The first `@message_bytes` bytes, ended on a whole character where the text is UTF-8.
  defp quoted(message) when byte_size(message) <= @message_bytes, do: in_quotes(message)

  defp quoted(message) do
    head = message |> binary_part(0, @message_bytes) |> whole_characters(3)
    in_quotes(head) <> " (cut from #{byte_size(message)} bytes)"
  end

  # Text in quotes, with the quote and the backslash escaped; `finish/2` escapes the rest.
  # Bytes that are not UTF-8 are written as `inspect/1` writes a binary, which is bounded.
  defp in_quotes(text) do
    if String.valid?(text),
      do: "\"" <> Regex.replace(~r/["\\]/, text, fn c -> "\\" <> c end) <> "\"",
      else: inspect(text)
  end

  defp whole_characters(head, 0), do: head

  defp whole_characters(head, tries) do
    if String.valid?(head) or head == "" do
      head
    else
      shorter = binary_part(head, 0, byte_size(head) - 1)
      if String.valid?(shorter), do: shorter, else: whole_characters(shorter, tries - 1)
    end
  end

  # ---- where ----------------------------------------------------------------------------

  defp frames(stacktrace) when is_list(stacktrace) do
    stacktrace |> BeamMCP.Stacktrace.arities() |> Enum.take(@frames)
  rescue
    _ -> []
  end

  defp frames(_), do: []

  defp where([]), do: ""

  defp where(frames),
    do: " at " <> Enum.map_join(frames, " < ", &Exception.format_stacktrace_entry/1)

  # ---- the shape of a term ----------------------------------------------------------------

  defp shape(term, _depth) when is_atom(term), do: inspect(term)
  defp shape(term, _depth) when is_binary(term), do: "binary(#{byte_size(term)})"
  defp shape(term, _depth) when is_bitstring(term), do: "bitstring"
  defp shape(term, _depth) when is_integer(term), do: "integer"
  defp shape(term, _depth) when is_float(term), do: "float"
  defp shape(term, _depth) when is_pid(term), do: "pid"
  defp shape(term, _depth) when is_port(term), do: "port"
  defp shape(term, _depth) when is_reference(term), do: "reference"
  defp shape(term, _depth) when is_function(term), do: "function"
  defp shape(%{__struct__: type}, _depth) when is_atom(type), do: "%" <> inspect(type) <> "{}"
  defp shape(term, _depth) when is_map(term), do: "map(#{map_size(term)})"
  defp shape(term, _depth) when is_list(term), do: "list(#{count(term, 0)})"

  # A module, a function and an argument list: the frame of a call, as an exit names it.
  defp shape({module, function, args}, _depth)
       when is_atom(module) and is_atom(function) and is_list(args),
       do: inspect(module) <> "." <> Atom.to_string(function) <> "/#{count(args, 0)}"

  defp shape(term, depth) when is_tuple(term) and depth <= 0, do: "tuple(#{tuple_size(term)})"

  defp shape(term, depth) when is_tuple(term) do
    elements = Tuple.to_list(term)
    shown = elements |> Enum.take(@elements) |> Enum.map_join(", ", &shape(&1, depth - 1))
    more = if length(elements) > @elements, do: ", ...", else: ""
    "{" <> shown <> more <> "}"
  end

  # An improper list is counted, not measured with length/1, which raises on it; and a long
  # one is not walked to its end.
  defp count(_list, @count_limit), do: "#{@count_limit}+"
  defp count([_ | rest], n), do: count(rest, n + 1)
  defp count(_end, n), do: "#{n}"

  # ---- one line, bounded ------------------------------------------------------------------

  # Whatever the pieces held, the line holds no character that ends a line, drives a
  # terminal or reorders the text a reader sees: the C0 controls and DEL, the C1 controls
  # (NEL among them), the line and paragraph separators, and the bidirectional controls.
  @breaks ~r/[\x00-\x1F\x7F]|\xC2[\x80-\x9F]|\xD8\x9C|\xE2\x80[\x8E\x8F\xA8-\xAE]|\xE2\x81[\xA6-\xA9]/

  defp finish(text, max) do
    text = if String.valid?(text), do: text, else: inspect(text, binaries: :as_binaries)

    text
    |> then(&Regex.replace(@breaks, &1, fn bytes -> escaped(bytes) end))
    |> cut(max)
  end

  defp escaped("\n"), do: "\\n"
  defp escaped("\r"), do: "\\r"
  defp escaped("\t"), do: "\\t"
  defp escaped(<<byte>>), do: "\\x" <> Base.encode16(<<byte>>)
  defp escaped(<<point::utf8>>), do: "\\u{" <> Integer.to_string(point, 16) <> "}"
  defp escaped(bytes), do: "\\x{" <> Base.encode16(bytes) <> "}"

  defp cut(text, max) when byte_size(text) <= max, do: text

  defp cut(text, max) do
    mark = " (cut)"
    (text |> binary_part(0, max - byte_size(mark)) |> whole_characters(3)) <> mark
  end
end
