# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.JSON do
  @moduledoc """
  The one place the wire's JSON is read, on every transport, with the nesting bound and the
  number bound in front of the decoder; and the one place it is written, with every map's keys
  in sorted order.

  The size cap a transport puts on a body (1 MiB on both) bounds how deep a body can nest --
  half its bytes, one level per bracket -- but not what decoding it costs: a 1 MiB body nested
  524 288 levels deep was measured decoding in full, 79-96 ms and a 38 MiB heap for one request,
  about 36x the body, and refused only afterwards by its shape.

  So `decode/1` walks the bytes once before the decoder runs -- a state machine over the
  binary counting `[` and `{` outside strings, with `\\` escapes honoured so a bracket inside a
  string is text -- and refuses a body whose nesting passes `max_depth/0` with
  `{:error, {:nesting, depth, max}}`, building nothing. The walk is O(bytes) and allocates
  nothing but its counters. A body it admits is handed to the decoder unchanged, so every
  other answer -- a parse error, a non-object -- is the decoder's, and its shape is not
  promised (see `decode/1`).

  ## The values

  The nesting bound removes one shape. It does not make a body cost its own size to decode:
  that is what the terms cost under any decoder, a list cell and a value for a few bytes of
  body. A flat 1 MiB body of the shortest values, 262,143 one-byte strings, needs a heap of
  up to 49 MiB while it is read and leaves a value of about 10 MiB (measured on OTP 28 and
  29; the shapes are on `docs/threat-model.md`).

  So the same walk counts the values a body carries: each string, number, `true`, `false`,
  `null`, object and array is one, and each key is one more. The count is exact, the same
  on every OTP release, and taking it builds nothing. Both transports hold a request to a
  count before the decoder runs: 16,384 values, and for a `tools/call` that many plus
  what the named tool's `inputSchema` admits in its arguments. A body of 16,384 values
  or fewer is decoded as it comes. One over that is first read by OTP's `:json` keeping only
  its `id`, its `method` and its `params.name` (a heap of 1 MiB at the cap, for every shape
  measured), and refused before it is built if it carries more than its request may.
  Measured on OTP 28 and 29, 16,384 values need a heap of 2 to 4 MiB to decode, 65,536 need
  5 to 9, and 131,072 need 14 to 18. A tool whose schema bounds nothing admits what the body
  cap does, so a tool that takes a vector or a table is still served.

  Until 1.0.2 the reader added to that. It asked Jason for ordered objects and walked them
  into maps, so every container was built twice, and every escape in a string cost a list
  cell and a slice: 93 MiB for a body of empty objects, 70 MiB for one string of escapes.
  From 1.0.2 the reader is OTP's `:json`, which holds a body once (22 MiB and under 2 MiB for
  those two bodies). Jason is still the writer.

  ## The number

  `#{64}` levels. A JSON-RPC request is three levels deep before the host's data begins
  (message > params > arguments), and the deepest body the conformance suite or this
  package's own tests send is far under the bound; a host whose tool arguments nest deeper
  than sixty-one levels below that has a real case to bring, with the measurement, and the
  answer is a Question to the owner rather than a raise -- the same standing the body cap has.
  The number is a constant, not an option, for the reason the body cap is one: a limit a host
  can raise by keyword is a limit that gets raised until it means nothing.
  """

  @max_depth 64

  # The longest number a body may carry, in characters: its digits, and the sign in front of
  # them. OTP's `:json` reads a number of any length. So did Jason, the reader until 1.0.2,
  # before its 1.4.1; and turning a million digits into an integer and back into text is
  # quadratic (about 7 s for one 1 MB request, measured on Jason 1.4.0). This bound is the
  # package's own, read in the same walk as the nesting, so it holds whatever the decoder is.
  @max_number 1_024

  # The values a body may carry before it is asked what it is: a request of this many values
  # or fewer is decoded as it comes, whatever its method. Measured on OTP 28 and 29, 16,384
  # values need a heap of 2 to 4 MiB to decode, by shape; 262,143 need up to 49. A
  # `tools/call` may carry this many plus what its tool's `inputSchema` admits
  # (`BeamMCP.Catalog.max_values/2`).
  @max_values 16_384

  @doc "The deepest nesting a body may carry: `#{@max_depth}` levels."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc """
  Decodes a JSON body after bounding its nesting and refusing a repeated key.
  `{:error, {:nesting, depth, max}}` names the first depth past the bound, before a byte is
  decoded; `{:error, {:duplicate_key, key}}` names the first key an object repeats, at any
  depth. Those two reasons are promised; every other reason (a parse error) is unspecified:
  it is the decoder's, and the decoder has changed once (Jason until 1.0.1, OTP's `:json`
  from 1.0.2), so match `{:error, _}` for it.

  A number longer than #{@max_number} characters (a run of digits, with the sign in front of
  it) is refused in the same walk, before the decoder runs, with
  `{:error, {:number_too_long, #{@max_number}}}`. A run in a fraction or an exponent counts as
  one in an integer does. That reason is among the unspecified ones in this release.

  Repeated keys are refused rather than resolved because two parsers resolve them two ways:
  some keep the first, most the last. A hop in front of this server that routes on the last
  `"name"` while this server executes the first is two sources of truth inside one body: the
  disagreement the header–body match exists to close. The repeat is found in the decoded
  keys and not in the bytes on purpose: a key is compared after unescaping, as every decoder
  compares it (`"a"` and `"\u0061"` are one key), and a byte walk that compared raw keys
  would miss exactly the pair a hop in front would merge.

  As each object closes, its pairs are counted against its keys. A body in which every count
  agrees, which is every honest body, is done: the rule costs it one length per object. A
  body in which one differs is read a second time by a reader that names the key: the first
  repeat in the order of the body's bytes, a pair's own key before anything inside its
  value. A body that is not JSON is answered as not JSON, whatever it repeats. After the one
  value only JSON whitespace is admitted. What the read costs, per shape, is measured on
  `docs/threat-model.md`.
  """
  @spec decode(binary()) ::
          {:ok, term()}
          | {:error,
             {:nesting, pos_integer(), pos_integer()} | {:duplicate_key, String.t()} | term()}
  def decode(body) when is_binary(body), do: decode(body, :infinity)

  @doc false
  # `decode/1` with a bound on the values the body carries, read in the same walk as the
  # nesting and the number, before anything is built. A value is a string, a number, `true`,
  # `false`, `null`, an object or an array, each one; a key is one more. `max` is a count, or
  # `:infinity`, or a function the transports pass: it is handed the body's survey (below)
  # and answers the count that body may carry. A body of 16,384 values or fewer is
  # never surveyed and never refused by its count. One over its count is refused with
  # `{:error, {:value_count, count, max, id}}`, `id` being the request's id when its one
  # `"id"` is a string or an integer, else `nil`. A function that answers anything but a
  # count or `:infinity` is answered `{:error, {:budget, answer, id}}`: a transport's guard
  # around the host's catalog returns its fault that way.
  @spec decode(binary(), budget()) ::
          {:ok, term()}
          | {:error,
             {:nesting, pos_integer(), pos_integer()}
             | {:duplicate_key, String.t()}
             | {:value_count, pos_integer(), non_neg_integer(), String.t() | integer() | nil}
             | {:budget, term(), String.t() | integer() | nil}
             | term()}
  def decode(body, max) when is_binary(body) do
    with {:ok, values} <- bound(nesting(body, 0, @max_depth, 0)),
         :ok <- within(values, body, max) do
      read(body)
    end
  end

  @typedoc false
  @type budget() :: non_neg_integer() | :infinity | (survey() -> term())

  @typedoc false
  @type survey() :: %{
          id: String.t() | integer() | nil,
          method: String.t() | nil,
          name: String.t() | nil
        }

  @doc false
  # The values a request carries past what its tool admits, and the count under which a body
  # is not surveyed at all.
  @spec max_values() :: pos_integer()
  def max_values, do: @max_values

  defp within(_values, _body, :infinity), do: :ok
  defp within(values, _body, max) when is_integer(max) and values <= max, do: :ok

  defp within(values, _body, max) when is_integer(max),
    do: {:error, {:value_count, values, max, nil}}

  defp within(values, _body, max) when is_function(max, 1) and values <= @max_values, do: :ok

  defp within(values, body, max) when is_function(max, 1) do
    with {:ok, survey} <- survey(body) do
      case max.(survey) do
        :infinity ->
          :ok

        count when is_integer(count) and count >= 0 and values <= count ->
          :ok

        count when is_integer(count) and count >= 0 ->
          {:error, {:value_count, values, count, survey.id}}

        other ->
          {:error, {:budget, other, survey.id}}
      end
    end
  end

  # What a body over the count asks, read by the same reader that will decode it, so the two
  # cannot read it two ways: the request's `id`, `method` and `params.name`, each only if the
  # body names it once and it is the type the request needs (a string, or for the id a string
  # or an integer). Nothing else is kept: an array is `:x` however long, an object below
  # `params` is `:x`, and a string is dropped by the value that holds it. Measured at the
  # 1 MiB cap, for 24 shapes of body, on OTP 28 and 29: a heap of 1 MiB, where the decode of
  # the same body needs up to 48.
  defp survey(body) do
    {value, :top, _rest} = :json.decode(body, :top, surveying())

    case value do
      %{} = top ->
        params = Map.get(top, "params")

        {:ok,
         %{
           id: one(top, "id", &(is_binary(&1) or is_integer(&1))),
           method: one(top, "method", &is_binary/1),
           name: if(is_map(params), do: one(params, "name", &is_binary/1))
         }}

      _other ->
        {:ok, %{id: nil, method: nil, name: nil}}
    end
  catch
    :error, reason -> {:error, {:invalid_json, reason}}
  end

  defp one(map, key, type?) do
    case Map.get(map, key) do
      {:repeated} -> nil
      value -> if type?.(value), do: value
    end
  end

  @kept %{1 => ["id", "method", "params"], 2 => ["name"]}

  defp surveying do
    %{
      object_start: &survey_object_start/1,
      object_push: &survey_object_push/3,
      object_finish: &survey_object_finish/2,
      array_start: &survey_array_start/1,
      array_push: &survey_array_push/2,
      array_finish: &survey_array_finish/2,
      null: nil
    }
  end

  defp survey_object_start(outer), do: {:object, depth(outer) + 1, %{}}

  defp survey_object_push(key, value, {:object, depth, kept} = object) do
    cond do
      key not in Map.get(@kept, depth, []) -> object
      is_map_key(kept, key) -> {:object, depth, Map.put(kept, key, {:repeated})}
      true -> {:object, depth, Map.put(kept, key, value)}
    end
  end

  defp survey_object_finish({:object, depth, kept}, outer) when depth <= 2, do: {kept, outer}
  defp survey_object_finish(_object, outer), do: {:x, outer}

  defp survey_array_start(outer), do: {:array, depth(outer) + 1}
  defp survey_array_push(_value, array), do: array
  defp survey_array_finish(_array, outer), do: {:x, outer}

  defp depth(:top), do: 0
  defp depth({_kind, depth, _kept}), do: depth
  defp depth({:array, depth}), do: depth

  # Two reads, and nearly every body takes only the first. The first is `:json` as it comes,
  # but for one question asked as each object closes: did it hold fewer keys than pairs? If no
  # object did, the value is the answer. If one did, the body repeats a key, and it is read
  # again by the slower reader below, whose only work is to say which key and to make sure the
  # rest of the body is JSON. So a body with no repeated key, which is every honest one, costs
  # what the decoder costs, and the repeated-key rule costs a length per object.
  #
  # Bytes after the one value are admitted only if they are JSON whitespace.
  defp read(body) do
    case :json.decode(body, :ok, %{object_finish: &object_finish/2, null: nil}) do
      {value, :ok, rest} -> if blank?(rest), do: {:ok, value}, else: trailing()
    end
  catch
    :throw, :repeated_key -> name_repeated(body)
    :error, reason -> {:error, {:invalid_json, reason}}
  end

  # `pairs` is the object's pairs, newest first, as `:json` gathers them. An empty object is
  # the one empty map, a constant, and costs no heap however many a body holds.
  defp object_finish([], outer), do: {%{}, outer}

  defp object_finish(pairs, outer) do
    map = :maps.from_list(pairs)
    if map_size(map) == length(pairs), do: {map, outer}, else: throw(:repeated_key)
  end

  defp trailing, do: {:error, {:invalid_json, :trailing_bytes}}

  # The second read, for a body the first found a repeated key in. The repeat does not stop
  # it: the key is carried up to the value that holds it and answered only once the whole body
  # has been read as JSON, so a body that is not JSON is "not JSON" whatever it repeats. The
  # key carried is the first in the order of the body's bytes: a pair's own key before
  # anything inside its value, an earlier pair or item before a later one.
  defp name_repeated(body) do
    case :json.decode(body, nil, naming()) do
      {value, repeated, rest} ->
        cond do
          not blank?(rest) -> trailing()
          repeated == nil -> {:ok, value}
          true -> {:error, {:duplicate_key, elem(repeated, 1)}}
        end
    end
  catch
    :error, reason -> {:error, {:invalid_json, reason}}
  end

  defp naming do
    %{
      array_start: &array_start/1,
      array_push: &array_push/2,
      array_finish: &array_finish/2,
      object_start: &object_start/1,
      object_push: &object_push/3,
      object_finish: &object_named/2,
      null: nil
    }
  end

  # An array being read: its items, newest first, and the first repeated key met inside it.
  defp array_start(_outer), do: {:array, [], nil}
  defp array_push(value, {:array, items, repeated}), do: {:array, [value | items], repeated}

  defp array_finish({:array, items, repeated}, outer),
    do: {:lists.reverse(items), note(outer, repeated)}

  # An object being read: its map; the first repeated key met in the pairs already read; and
  # the first met inside the value of the pair being read, which that pair's own key, if it
  # repeats one, comes before.
  defp object_start(_outer), do: {:object, %{}, nil, nil}

  defp object_push(key, value, {:object, map, before, inside}) do
    repeated = before || (is_map_key(map, key) && {:repeated, key}) || inside
    {:object, Map.put(map, key, value), repeated, nil}
  end

  defp object_named({:object, map, repeated, _inside}, outer), do: {map, note(outer, repeated)}

  # What a finished value tells the value that holds it: the first repeated key inside it,
  # unless that value has met one already.
  defp note(outer, nil), do: outer
  defp note(nil, repeated), do: repeated
  defp note({:array, items, nil}, repeated), do: {:array, items, repeated}
  defp note({:object, map, before, nil}, repeated), do: {:object, map, before, repeated}
  defp note(outer, _later), do: outer

  defp blank?(<<>>), do: true
  defp blank?(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: blank?(rest)
  defp blank?(_other), do: false

  # The one writer for bytes this package puts on the wire, on every transport: every map, at
  # every depth, written with its keys in sorted order (by the text JSON carries for the key;
  # Erlang term order breaks a tie between an atom key and a string key that read the same).
  # A map of more than 32 keys iterates in hash order and that order is not promised across
  # OTP releases: one `tools/list` with a 40-property schema was measured hashing differently
  # on OTP 28.5.0.8 and 29.1 (test/beam_mcp/wire_bytes_test.exs pins one hash). A struct is
  # its own `Jason.Encoder`'s, left as it is.
  @doc false
  @spec encode!(term(), keyword()) :: String.t()
  def encode!(term, opts \\ []) do
    case Jason.encode(sorted(term), opts) do
      {:ok, json} ->
        json

      # The encoder's message quotes what it refused (`invalid byte 0xFF in <<255, 83, ...>>`),
      # and what it refused is the host's data or a client's. The fault keeps its type and
      # loses the quote, so no log line this package writes about it carries the bytes.
      {:error, %{message: message} = refused} when is_binary(message) ->
        raise %{
          refused
          | message: "a value could not be written as JSON; its bytes are not shown"
        }

      # A value with no encoder: the exception holds the value in a field, not in a string,
      # and a fault's line writes the shape of a field.
      {:error, refused} ->
        raise refused
    end
  end

  defp sorted(%{__struct__: _} = struct), do: struct

  defp sorted(%{} = map) do
    pairs =
      map
      |> Enum.map(fn {key, value} -> {key, sorted(value)} end)
      |> Enum.sort_by(fn {key, _} -> {key_text(key), key} end)

    %Jason.OrderedObject{values: pairs}
  end

  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(other), do: other

  # The text Jason writes for a key: an atom by its name (`nil` is "nil", where to_string/1
  # gives ""), anything else by String.Chars, as Jason does.
  defp key_text(key) when is_atom(key), do: Atom.to_string(key)
  defp key_text(key), do: to_string(key)

  @doc "The type of a decoded value that is not an object, for a refusal that names it."
  @spec type_of(term()) :: String.t()
  def type_of(v) when is_list(v), do: "an array"
  def type_of(v) when is_binary(v), do: "a string"
  def type_of(v) when is_number(v), do: "a number"
  def type_of(nil), do: "null"
  def type_of(_), do: "a scalar"

  defp bound({:ok, values}), do: {:ok, values}
  defp bound({:too_deep, depth}), do: {:error, {:nesting, depth, @max_depth}}
  defp bound(:number_too_long), do: {:error, {:number_too_long, @max_number}}

  # Depth outside strings, and the values: one for each value that starts (an object, an
  # array, a string, a number, true, false, null) and one for each key, which is a string that
  # starts. An opening bracket that would pass the bound ends the walk: the refusal names the
  # depth it reached, and nothing past it is read.
  defp nesting(<<>>, _depth, _max, n), do: {:ok, n}

  defp nesting(<<?[, _::binary>>, depth, max, _n) when depth >= max, do: {:too_deep, depth + 1}
  defp nesting(<<?{, _::binary>>, depth, max, _n) when depth >= max, do: {:too_deep, depth + 1}
  defp nesting(<<?[, rest::binary>>, depth, max, n), do: nesting(rest, depth + 1, max, n + 1)
  defp nesting(<<?{, rest::binary>>, depth, max, n), do: nesting(rest, depth + 1, max, n + 1)
  defp nesting(<<?], rest::binary>>, depth, max, n), do: nesting(rest, depth - 1, max, n)
  defp nesting(<<?}, rest::binary>>, depth, max, n), do: nesting(rest, depth - 1, max, n)
  defp nesting(<<?", rest::binary>>, depth, max, n), do: in_string(rest, depth, max, n + 1)

  defp nesting(<<c, rest::binary>>, depth, max, n) when c in ?0..?9 or c == ?-,
    do: number(rest, depth, max, 1, n + 1)

  defp nesting(<<c, rest::binary>>, depth, max, n) when c in [?t, ?f, ?n],
    do: nesting(rest, depth, max, n + 1)

  defp nesting(<<_, rest::binary>>, depth, max, n), do: nesting(rest, depth, max, n)

  # A run of digits outside a string, counted from its sign or its first digit. The digit that
  # would pass the bound ends the walk, so nothing past it is read and the decoder never sees
  # the number. A fraction or an exponent is the same number, so its point, `e` and sign start
  # a new run and not a new value; a minus sign counts in its run, as at the number's start.
  # Any other byte ends the number and is read again as what it is.
  defp number(<<c, _::binary>>, _depth, _max, run, _n) when c in ?0..?9 and run >= @max_number,
    do: :number_too_long

  defp number(<<c, rest::binary>>, depth, max, run, n) when c in ?0..?9,
    do: number(rest, depth, max, run + 1, n)

  defp number(<<?-, rest::binary>>, depth, max, _run, n), do: number(rest, depth, max, 1, n)

  defp number(<<c, rest::binary>>, depth, max, _run, n) when c in [?., ?e, ?E, ?+],
    do: number(rest, depth, max, 0, n)

  defp number(rest, depth, max, _run, n), do: nesting(rest, depth, max, n)

  # Inside a string a bracket is text; a backslash skips the byte it escapes, so an escaped
  # quote does not end the string. An unterminated string reaches the end of the body, which
  # is the decoder's parse error to give, not a nesting refusal.
  defp in_string(<<>>, _depth, _max, n), do: {:ok, n}
  defp in_string(<<?\\, _, rest::binary>>, depth, max, n), do: in_string(rest, depth, max, n)
  defp in_string(<<?", rest::binary>>, depth, max, n), do: nesting(rest, depth, max, n)
  defp in_string(<<_, rest::binary>>, depth, max, n), do: in_string(rest, depth, max, n)
end
