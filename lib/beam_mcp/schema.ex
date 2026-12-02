# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Schema do
  @moduledoc """
  Validates `tools/call` arguments against the JSON Schema the server advertises.

  Advertising a schema is not enforcing one. A server that returns `"required"` and
  `"additionalProperties" => false` in `tools/list` and then dispatches whatever arrives has
  published a contract it does not keep.

  That gap is exploitable, and the exploit does not need a clever payload. If a host merges
  defaults into the argument map with atom keys while unrecognised **string** keys survive
  validation, the two never collide in the map and both reach whatever serialises the result --
  where the caller's value can win. A client then supplies its own value for a field the host
  believed it controlled, and reads it back as though the host had set it.

  So this module refuses rather than guesses, and the server enforces the same schema it
  advertised rather than a second one compiled in beside it.

  ## What is enforced, at every depth

  `type` (one type or a list; `string`, `integer`, `number`, `boolean`, `object`, `array`,
  `null`), `enum`, `const`; for objects `properties`, `required`, `additionalProperties`
  (`false`, or a schema every other property must meet), `minProperties`, `maxProperties`; for
  arrays `items`, `minItems`, `maxItems`, `uniqueItems`; for strings `minLength`, `maxLength`
  (counted in code points) and `pattern`; for numbers `minimum`, `maximum`,
  `exclusiveMinimum`, `exclusiveMaximum`. Annotations are allowed and change nothing:
  `title`, `description`, `default`, `examples`, `format`, `readOnly`, `writeOnly`,
  `deprecated`, `$schema`, `$id`, `$comment`, and any key beginning `x-` (`x-mcp-header`
  among them).

  Two readings are stricter than JSON Schema's, so that a host never receives what its own
  types would not expect, and are stated here rather than discovered. `integer` means a number
  sent without a fraction or exponent: `1.0` is a `number` and not an `integer` (JSON Schema
  counts it an integer). `pattern` is compiled by the BEAM's PCRE, not by an ECMA-262 engine.
  Three things read as ECMA-262 reads them: `\\d` and `\\w` are ASCII, and `$` matches only at
  the end, never before a trailing newline. Two do not, and both make a pattern admit what a
  client's own validator refuses (measured on OTP 27 and 28). `\\s` is the six ASCII
  white-space characters and no other, so `\\S`, and an allowlist such as `^\\S+$`, also
  matches the no-break space, U+2028, U+2029, U+FEFF and every other space ECMA-262 counts
  as white space. And `.` matches every character but a line feed, where ECMA-262's also
  stops at a carriage return, U+2028 and U+2029. Until 1.0.2 this paragraph called the
  classes ECMA-262's. A host writes an allowlist as the characters it admits
  (`^[A-Za-z0-9_.-]+$`), not as what it leaves out; other constructs the two read differently
  are the host's to avoid. One more difference, by OTP release: on OTP 27, whose `:re` is
  PCRE with Latin-1 character tables and offers no ASCII tables, `\\w`, `\\b` and the POSIX
  letter classes
  (`[[:alpha:]]` and the like) also match the Latin-1 letters U+00AA to U+00FF (`é`, `ß`);
  `\\d`, `\\s` and `$` read as above there too (measured). From OTP 28 (PCRE2) all of them
  are ASCII. A host on OTP 27 that means ASCII letters writes `[A-Za-z0-9_]`.
  `enum`, `const` and `uniqueItems` compare as JSON does: `1` and `1.0` are the same value.
  The value a tool receives is the client's, not the schema's: under `enum: [1, 2]` a client
  that sends `1.0` is admitted and the tool is handed `1.0`, a float. A host that needs an
  integer says so, `type: integer` beside the `enum`, and `1.0` is then refused.

  **Any other keyword is refused, not ignored**: a schema using `oneOf`, `$ref`, `if`, or
  anything else outside the list above is refused when the catalog is validated at startup,
  and a call against such a schema is refused rather than dispatched. A schema the server
  advertises is therefore always one it enforces in full.
  """

  @type result :: :ok | {:error, String.t()}

  # PCRE, brought as near ECMA-262 as its options go: `:unicode` without `:ucp` keeps `\d` and
  # `\w` ASCII (on OTP 27, `\w` also takes the Latin-1 letters), and `:dollar_endonly` keeps
  # `$` from matching before a trailing newline. No option gives ECMA-262's `\s` or `.`:
  # `:ucp` would make `\s` Unicode's White_Space (which has U+0085 and lacks U+FEFF) and take
  # `\d` and `\w` with it, and the newline options stop `.` at too little or too much. The
  # moduledoc states both differences; a test pins them.
  @pattern_options [:unicode, :dollar_endonly]

  @annotations [
    "title",
    "description",
    "default",
    "examples",
    "format",
    "readOnly",
    "writeOnly",
    "deprecated",
    "$schema",
    "$id",
    "$comment"
  ]
  @types ["string", "integer", "number", "boolean", "object", "array", "null"]

  @doc """
  Validates `arguments` against `schema`.

  Returns `:ok`, or `{:error, reason}` naming the offending property (a nested one by its
  path, `opts.mode` or `tags[1]`). A schema that uses a keyword outside the enforced set is an
  error too: nothing is dispatched against a schema this module cannot enforce in full.
  """
  @spec validate(map(), map()) :: result()
  def validate(arguments, schema) when is_map(arguments) and is_map(schema) do
    with :ok <- check_schema(schema) do
      check(arguments, compile_patterns(schema), [])
    end
  end

  def validate(_arguments, _schema), do: {:error, "arguments must be an object"}

  @doc false
  # The schema itself: every keyword enforced or an annotation, every value well-formed. Read
  # by `BeamMCP.Catalog.validate/1` at startup, and by `validate/2` on every call, so a
  # catalog whose answer changes after startup cannot advertise what is not enforced either.
  @spec check_schema(term()) :: result()
  def check_schema(schema), do: check_schema(schema, "the schema")

  # Sorted, as `check_properties/3` is: the first defect named is part of a -32603's text.
  defp check_schema(schema, where) when is_map(schema) and not is_struct(schema) do
    Enum.reduce_while(Enum.sort(schema), :ok, fn {key, value}, :ok ->
      continue_or_halt(check_keyword(key, value, where))
    end)
  end

  defp check_schema(_schema, where), do: {:error, "#{where} must be a JSON object"}

  defp check_keyword(key, _value, _where) when key in @annotations, do: :ok

  defp check_keyword("x-" <> _, _value, _where), do: :ok

  defp check_keyword("type", type, where) do
    types = List.wrap(type)

    if types != [] and proper_list?(types) and Enum.all?(types, &(&1 in @types)),
      do: :ok,
      else: {:error, "#{where}: type must name JSON types (#{Enum.join(@types, ", ")})"}
  end

  # The values a refusal displays and a comparison reads: JSON values only, so neither can
  # raise on a host's term (a tuple in an enum has no JSON text).
  defp check_keyword("enum", values, where) do
    if is_list(values) and json_value?(values),
      do: :ok,
      else: {:error, "#{where}: enum must be a list of JSON values"}
  end

  defp check_keyword("const", value, where) do
    if json_value?(value), do: :ok, else: {:error, "#{where}: const must be a JSON value"}
  end

  # A property's name is the key a client's string meets: anything else could never match,
  # so the property would be advertised and never checked.
  #
  # `__struct__` is refused by name, at every depth. A declared top-level property becomes an
  # atom key of the arguments the host receives, and a map whose `:__struct__` key a caller
  # fills is the shape of a forged struct: the class of hex.pm's CVE-2026-129514, where such
  # maps reached code that trusted their struct-ness. No legitimate schema needs the name.
  defp check_keyword("properties", properties, where)
       when is_map(properties) and not is_struct(properties) do
    Enum.reduce_while(Enum.sort(properties), :ok, fn
      {"__struct__", _sub}, :ok ->
        {:halt,
         {:error,
          "#{where}: property name \"__struct__\" is refused: the arguments would carry the key that marks a struct"}}

      {name, sub}, :ok when is_binary(name) ->
        continue_or_halt(check_schema(sub, "#{where}, property #{name}"))

      {name, _sub}, :ok ->
        {:halt, {:error, "#{where}: a property name is #{kind_of(name)}, not a string"}}
    end)
  end

  defp check_keyword("properties", _, where),
    do: {:error, "#{where}: properties must be an object"}

  defp check_keyword("required", required, where) do
    if proper_list?(required) and Enum.all?(required, &is_binary/1),
      do: :ok,
      else: {:error, "#{where}: required must be a list of property names"}
  end

  defp check_keyword("additionalProperties", value, _where) when is_boolean(value), do: :ok

  defp check_keyword("additionalProperties", value, where),
    do: check_schema(value, "#{where}, additionalProperties")

  defp check_keyword("items", value, where), do: check_schema(value, "#{where}, items")

  defp check_keyword("uniqueItems", value, where) do
    if is_boolean(value), do: :ok, else: {:error, "#{where}: uniqueItems must be a boolean"}
  end

  defp check_keyword("pattern", pattern, where) when is_binary(pattern) do
    case Regex.compile(pattern, @pattern_options) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "#{where}: pattern is not a valid regular expression"}
    end
  end

  defp check_keyword("pattern", _, where), do: {:error, "#{where}: pattern must be a string"}

  defp check_keyword(key, value, where)
       when key in [
              "minProperties",
              "maxProperties",
              "minItems",
              "maxItems",
              "minLength",
              "maxLength"
            ] do
    if is_integer(value) and value >= 0,
      do: :ok,
      else: {:error, "#{where}: #{key} must be a non-negative integer"}
  end

  defp check_keyword(key, value, where)
       when key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"] do
    if is_number(value), do: :ok, else: {:error, "#{where}: #{key} must be a number"}
  end

  defp check_keyword(key, _value, where) when is_binary(key),
    do: {:error, "#{where} uses #{key}, which this server does not enforce"}

  defp check_keyword(key, _value, where),
    do: {:error, "#{where} has a key that is #{kind_of(key)}, not a string: not a JSON keyword"}

  # What a key is, not the key: this text is the host's at startup, and a client's when a
  # schema turns bad after it (answered -32603), where the key written as `inspect/1` writes
  # it was the host's term in Elixir syntax.
  defp kind_of(key) when is_atom(key), do: "an atom"
  defp kind_of(key) when is_number(key), do: "a number"
  defp kind_of(key) when is_tuple(key), do: "a tuple"
  defp kind_of(key) when is_list(key), do: "a list"
  defp kind_of(key) when is_map(key), do: "a map"
  defp kind_of(_key), do: "a term"

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_), do: false

  defp json_value?(value) when is_binary(value) or is_number(value) or is_boolean(value),
    do: true

  defp json_value?(nil), do: true

  defp json_value?(list) when is_list(list),
    do: proper_list?(list) and Enum.all?(list, &json_value?/1)

  defp json_value?(value) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, fn {key, sub} -> is_binary(key) and json_value?(sub) end)

  defp json_value?(_value), do: false

  # Each pattern compiled once per call, not once per value it is matched against: a schema
  # already checked, so every pattern compiles.
  defp compile_patterns(schema) do
    Map.new(schema, fn
      {"pattern", pattern} -> {"pattern", Regex.compile!(pattern, @pattern_options)}
      {"properties", properties} -> {"properties", Map.new(properties, &compile_property/1)}
      {"additionalProperties", %{} = sub} -> {"additionalProperties", compile_patterns(sub)}
      {"items", sub} -> {"items", compile_patterns(sub)}
      other -> other
    end)
  end

  defp compile_property({name, sub}), do: {name, compile_patterns(sub)}

  # The value against the schema. `path` is the property path so far, innermost last.
  #
  # The order is by cost. The type is one test. The size keywords are a count. Everything after
  # them walks the value: `enum` and `const` compare the whole of it, the shape checks descend
  # into it. So a bound the host wrote (`maxItems`, `maxLength`, `maxProperties`) is read before
  # the work it was written to prevent, and a value over it is refused at the cost of counting.
  defp check(value, schema, path) do
    with :ok <- check_type(value, Map.get(schema, "type"), path),
         :ok <- check_size(value, schema, path),
         :ok <- check_enum(value, schema, path),
         :ok <- check_const(value, schema, path) do
      check_shape(value, schema, path)
    end
  end

  defp check_size(value, schema, path) when is_map(value),
    do: check_count(map_size(value), schema, "Properties", "properties", path)

  defp check_size(value, schema, path) when is_list(value),
    do: check_count(length(value), schema, "Items", "items", path)

  # A string is counted only when the schema bounds its length: the count reads every byte.
  defp check_size(value, schema, path) when is_binary(value) do
    if is_map_key(schema, "minLength") or is_map_key(schema, "maxLength"),
      do: check_count(code_points(value), schema, "Length", "characters", path),
      else: :ok
  end

  defp check_size(_value, _schema, _path), do: :ok

  defp check_shape(value, schema, path) when is_map(value) do
    properties = Map.get(schema, "properties", %{})

    with :ok <- check_required(value, Map.get(schema, "required", []), path),
         :ok <- check_additional(value, properties, schema, path) do
      check_properties(value, properties, path)
    end
  end

  defp check_shape(value, schema, path) when is_list(value) do
    with :ok <- check_unique(value, schema, path) do
      check_items(value, Map.get(schema, "items"), path)
    end
  end

  defp check_shape(value, schema, path) when is_binary(value),
    do: check_pattern(value, Map.get(schema, "pattern"), path)

  defp check_shape(value, schema, path) when is_number(value),
    do: check_range(value, schema, path)

  defp check_shape(_value, _schema, _path), do: :ok

  defp check_required(object, required, path) do
    case Enum.reject(required, &Map.has_key?(object, &1)) do
      [] ->
        :ok

      missing ->
        {:error, "missing required propert#{plural(missing)}#{within(path)}: #{names(missing)}"}
    end
  end

  # Keys are visited in sorted order, never the map's: a map of more than 32 keys iterates in
  # hash order, which differs between OTP releases, and the refusal (which property it names
  # first, the order it lists unknown ones in) is bytes on the wire.
  defp check_additional(object, properties, schema, path) do
    extra = object |> Map.keys() |> Enum.sort() |> Enum.reject(&Map.has_key?(properties, &1))

    case Map.get(schema, "additionalProperties", true) do
      false when extra != [] ->
        {:error, "unknown propert#{plural(extra)}#{within(path)}: #{names(extra)}"}

      %{} = sub ->
        Enum.reduce_while(extra, :ok, fn key, :ok ->
          continue_or_halt(check(Map.fetch!(object, key), sub, path ++ [key]))
        end)

      _ ->
        :ok
    end
  end

  defp check_properties(object, properties, path) do
    object
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn key, :ok ->
      case Map.fetch(properties, key) do
        {:ok, sub} -> continue_or_halt(check(Map.fetch!(object, key), sub, path ++ [key]))
        :error -> {:cont, :ok}
      end
    end)
  end

  defp check_items(_list, nil, _path), do: :ok

  defp check_items(list, sub, path) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {value, index}, :ok ->
      continue_or_halt(check(value, sub, path ++ [index]))
    end)
  end

  defp check_unique(list, schema, path) do
    if Map.get(schema, "uniqueItems") == true and
         length(Enum.uniq_by(list, &json_form/1)) != length(list),
       do: {:error, "#{label(path)} must not repeat items"},
       else: :ok
  end

  # min/max counts share one shape: minItems/maxItems, minLength/maxLength,
  # minProperties/maxProperties.
  defp check_count(count, schema, suffix, noun, path) do
    min = Map.get(schema, "min" <> suffix)
    max = Map.get(schema, "max" <> suffix)

    cond do
      is_integer(min) and count < min ->
        {:error, "#{label(path)} must have at least #{min} #{noun}"}

      is_integer(max) and count > max ->
        {:error, "#{label(path)} must have at most #{max} #{noun}"}

      true ->
        :ok
    end
  end

  # JSON Schema counts a string's length in code points (not graphemes, not bytes); the
  # value is valid UTF-8, since the decoder refused anything else.
  defp code_points(string), do: for(<<_::utf8 <- string>>, reduce: 0, do: (n -> n + 1))

  defp check_pattern(_value, nil, _path), do: :ok

  defp check_pattern(value, pattern, path) do
    if Regex.match?(pattern, value),
      do: :ok,
      else: {:error, "#{label(path)} does not match the required pattern"}
  end

  defp check_type(_value, nil, _path), do: :ok

  defp check_type(value, type, path) do
    types = List.wrap(type)

    if Enum.any?(types, &type?(value, &1)),
      do: :ok,
      else: {:error, "#{label(path)} must be of type #{Enum.join(types, " or ")}"}
  end

  defp type?(value, "string"), do: is_binary(value)
  defp type?(value, "integer"), do: is_integer(value)
  defp type?(value, "number"), do: is_number(value)
  defp type?(value, "boolean"), do: is_boolean(value)
  defp type?(value, "object"), do: is_map(value)
  defp type?(value, "array"), do: is_list(value)
  defp type?(value, "null"), do: is_nil(value)

  defp check_enum(value, schema, path) do
    case Map.fetch(schema, "enum") do
      # The client's value is put in its JSON form once, not once per allowed entry: the form
      # is a copy of the whole value, and an `enum` of a thousand entries against a 1 MB value
      # was a thousand copies (6.6 s for one request, measured).
      {:ok, allowed} ->
        form = json_form(value)

        if Enum.any?(allowed, &(json_form(&1) === form)),
          do: :ok,
          else: {:error, "#{label(path)} must be one of: #{join(allowed)}"}

      :error ->
        :ok
    end
  end

  defp check_const(value, schema, path) do
    case Map.fetch(schema, "const") do
      {:ok, expected} ->
        if json_form(expected) === json_form(value),
          do: :ok,
          else: {:error, "#{label(path)} must be #{display(expected)}"}

      :error ->
        :ok
    end
  end

  # A value as JSON compares it: a float with no fraction is the integer it equals (`1.0` is
  # `1`), at every depth; everything else is itself.
  defp json_form(value) when is_float(value) do
    whole = trunc(value)
    if whole == value, do: whole, else: value
  end

  defp json_form(value) when is_list(value), do: Enum.map(value, &json_form/1)
  defp json_form(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, json_form(v)} end)
  defp json_form(value), do: value

  # Each bound: its keyword, the comparison a value must pass, and the operator the refusal names.
  @bounds [
    {"minimum", &Kernel.>=/2, ">="},
    {"maximum", &Kernel.<=/2, "<="},
    {"exclusiveMinimum", &Kernel.>/2, ">"},
    {"exclusiveMaximum", &Kernel.</2, "<"}
  ]

  defp check_range(value, schema, path) do
    Enum.find_value(@bounds, :ok, fn {key, passes?, operator} ->
      bound = Map.get(schema, key)

      if is_number(bound) and not passes?.(value, bound),
        do: {:error, "#{label(path)} must be #{operator} #{bound}"}
    end)
  end

  # Extracted so the reduce bodies nest two deep rather than three. A passing check continues
  # the fold, a failing one halts it carrying the error.
  defp continue_or_halt(:ok), do: {:cont, :ok}
  defp continue_or_halt(error), do: {:halt, error}

  # A refusal's size is bounded in BYTES whatever the request holds. Two rules, and both are
  # needed:
  #
  #   1. A key the client chose is shown to at most @segment_max code points, so at most
  #      4 x @segment_max bytes. The unit is the code point because its size in bytes has a
  #      ceiling. A grapheme has none: a base letter followed by any number of combining marks
  #      is one grapheme, so a cut that counted graphemes (String.slice/3, the first form of
  #      this bound) returned such a key whole, and a 1 MB request drew a 128 MB refusal.
  #   2. The path is written once per refusal and the names after it, never the path again for
  #      every name. A list of names stops at @names_max with a count of the rest.
  #
  # So a refusal is at most the path (one bounded segment per level of the host's schema) plus
  # @names_max bounded names. The test that holds this asserts byte_size/1 on the whole
  # refusal, with keys that are long in bytes and short in graphemes.
  @segment_max 32
  @names_max 64

  defp label([]), do: "arguments"
  defp label(path), do: Enum.reduce(path, "", &segment/2)

  defp segment(index, acc) when is_integer(index), do: acc <> "[#{index}]"
  defp segment(key, ""), do: short(key)
  defp segment(key, acc), do: acc <> "." <> short(key)

  # The first @segment_max code points, then "…" when anything was cut. The walk stops at the
  # cut, so a long key costs no more than a short one.
  defp short(key) do
    case prefix_size(key, @segment_max, 0) do
      :whole -> key
      size -> binary_part(key, 0, size) <> "…"
    end
  end

  # The size in bytes of the first `left` code points, or :whole when the key has no more than
  # that. A byte that is not UTF-8 counts as one code point of one byte: a decoded request
  # carries none, and validate/2 called with one still gets a bounded answer.
  defp prefix_size(<<>>, _left, _size), do: :whole
  defp prefix_size(_rest, 0, size), do: size

  defp prefix_size(<<point::utf8, rest::binary>>, left, size),
    do: prefix_size(rest, left - 1, size + byte_size(<<point::utf8>>))

  defp prefix_size(<<_byte, rest::binary>>, left, size),
    do: prefix_size(rest, left - 1, size + 1)

  # " in <path>" for a refusal that lists names under a path; nothing at the top level, where
  # the refusal reads as it always has.
  defp within([]), do: ""
  defp within(path), do: " in " <> label(path)

  defp names(keys) do
    {shown, rest} = Enum.split(keys, @names_max)
    listed = Enum.map_join(shown, ", ", &short/1)

    case length(rest) do
      0 -> listed
      n -> listed <> " and #{n} more"
    end
  end

  # Schema values rendered for a message, whatever JSON they are: a string as itself, anything
  # else as its JSON text (a map or a list in an enum has no to_string/1).
  defp display(value) when is_binary(value), do: value
  defp display(value), do: BeamMCP.JSON.encode!(value)

  defp plural([_]), do: "y"
  defp plural(_), do: "ies"
  defp join(values), do: Enum.map_join(values, ", ", &display/1)
end
