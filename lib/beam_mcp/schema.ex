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

  One reading is stricter than JSON Schema's, so that a host never receives what its own
  types would not expect, and is stated here rather than discovered. `integer` means a number
  sent without a fraction or exponent: `1.0` is a `number` and not an `integer` (JSON Schema
  counts it an integer).
  `enum`, `const` and `uniqueItems` compare as JSON does: `1` and `1.0` are the same value.
  The value a tool receives is the client's, not the schema's: under `enum: [1, 2]` a client
  that sends `1.0` is admitted and the tool is handed `1.0`, a float. A host that needs an
  integer says so, `type: integer` beside the `enum`, and `1.0` is then refused.

  ## How a pattern is read

  As ECMA-262 reads it, with the `u` flag: what JSON Schema says a pattern is, and how a
  client's own validator compiles it (`new RegExp(pattern, "u")`). The pattern is parsed by
  ECMA-262's grammar and written out for the runtime's regular-expression library (PCRE2),
  every class as the code points it holds, so that the library answers what an ECMA-262
  engine answers. `\\s` is ECMA-262's white space (tab, line feed, vertical tab, form feed,
  carriage return, space, U+FEFF, U+2028, U+2029 and every space separator), and `\\S` and
  `[^\\s]` everything else; `.` is every character but the four line terminators; `\\d`,
  `\\w` and `\\b` are ASCII; `$` matches only at the end. `\\uXXXX`, `\\u{...}`, a surrogate
  pair written as two escapes, `[]` (nothing) and `[^]` (anything) are read. `\\p{...}` takes
  the names ECMA-262 takes (`\\p{L}`, `\\p{gc=Lu}`, `\\p{Script=Greek}`,
  `\\p{Script_Extensions=Latn}`, `\\p{Alphabetic}` and the other binary properties), and
  its members are those of the runtime's Unicode tables: on OTP 28.5.0.9 Unicode 17's, as
  node 22's; OTP 29.1's library has Unicode 16's, so there a character Unicode 17 assigned
  is not in `\\p{L}`, and a script it added cannot be named. A client's engine reads its own
  Unicode version too. Checked against node 22's `RegExp` on OTP 28 and 29: 3,000 generated
  patterns against 100 strings each, the 80 distinct patterns of a public catalog of 9,971
  MCP tools against 55 strings each, and 201 cases at the edges of the grammar against 50,
  with no answer different.

  A pattern ECMA-262 does not read is refused when the catalog is loaded, naming what it
  holds and the character it stands at: an atomic group, a possessive quantifier, `\\Q`,
  inline options, a backtracking verb, a recursion, `\\X`, `\\A`, `\\z`, `\\h`, `\\x{...}`,
  a POSIX class, `\\pL` without braces, and every other construct of PCRE's that ECMA-262 has
  not. So is a pattern ECMA-262 reads that the library would read otherwise, or cannot read
  (each measured against node): a back-reference to a group inside a repeated atom
  (ECMA-262 clears the group at each repetition), inside a lookbehind (ECMA-262 matches a
  lookbehind right to left), or inside the group it names; a lookbehind of unbounded length;
  a count above 65,535; `\\p{Bidi_Mirrored}`, `\\p{scx=Common}` and `\\p{scx=Inherited}`,
  whose sets the library has otherwise, and `\\p{Changes_When_NFKC_Casefolded}`, which it
  has not. A back-reference to a group that has not matched matches the empty string, as in
  ECMA-262.

  `pattern_dialect: :pcre` (an option of `BeamMCP.Server.new/1`, of `validate/3` and of
  `BeamMCP.Catalog.validate/2`) reads a pattern as 1.0.2 did: compiled by the library as
  written, with `:unicode` and `:dollar_endonly`. Under it `\\d`, `\\w`, `\\b` and `$`
  read as ECMA-262 reads them, but `\\s` is the six ASCII white-space characters, so
  `^\\S+$` also matches the no-break space, U+2028, U+FEFF and every other space ECMA-262
  counts, and `.` matches every character but a line feed; `\\uXXXX`, `\\u{...}`, `[]` and
  `[^]` are refused, and every construct of PCRE's is read.

  ## What a check costs

  A check costs the client's value, read once, whatever the schema's size. The host's `enum`
  and `const` are put in their comparable form once a call. A refusal names at most 16
  entries of an `enum`, each cut to 32 code points, and counts the rest.

  A `pattern` is the host's and the string is the client's, and a pattern can cost far more
  than its string: one that nests quantifiers (`(a+)+$`) tries every way of dividing it,
  one that reads ahead from every position (`[0-9]+[a-z]` against digits) costs the square
  of its length, `\\X`, a back-reference or a script run reads as much as the whole string
  in one step the VM is charged little for, and a group that repeats keeps a frame of
  memory for each repetition. So every pattern check has a bound, and a call has one over
  all of them:

    * a string of 256 bytes or less is matched under a limit on the library's
      steps, 32 for each byte and 256 besides, over four times what ordinary patterns were
      measured to need (5 steps a byte on OTP 28 and 29);
    * a longer string is matched with an allowance of work, 32
      reductions for each byte and 4,096 besides: about forty times what a pattern that
      reads the string once spends on OTP 28 and 29 (0.06 to 0.81 a byte, measured);
    * the pattern checks of one `validate/2` call may take a second between them, two
      microseconds for each byte they have read and eight for each check. Time is the one
      bound here that the machine's load can move; it is there for the work neither count
      sees: a pattern that reads a megabyte once takes 1 to 45 ms, and a check of a short
      string 2.3 microseconds (the 349,525 empty strings a body of 1 MiB can hold were
      measured at 0.8 s on OTP 28);
    * a pattern holding `\\X`, a back-reference (`\\1`, `\\k<name>` and the other
      spellings) or a script run (`(*sr:...)` and its three other spellings) is matched
      only against a string of 16,384 bytes or less. A match the VM is not charged for
      does not yield, and what does not yield cannot be stopped by an allowance or a
      clock: before this rule `\\X[0-9]` against a megabyte of combining marks ran 25.7 s
      on OTP 28, a caseless back-reference against a megabyte of one letter 9.1 s, and a
      script run against 200 KB of one letter 44 s (measured). At 16,384 bytes the worst
      string measured holds its call 1.0 to 1.6 s (the clock's second and one stretch
      without a yield), where a pattern that reads such a string once takes well under a
      millisecond: a host that cannot give a request that long bounds the string with
      `maxLength` or leaves the construct out;
    * a match may go 65,536 frames deep. A group that repeats (`(?:a|b)*`) keeps a frame
      for each repetition until the match ends, and none of the bounds above counts
      memory: a megabyte of one letter against `^(?:a|b)*c` held 545 MB on OTP 28 and
      592 MB on OTP 29 for the one check (resident, measured). At
      the limit a match holds 17 to 18 MB on OTP 28 and 29 for a pattern with no
      capturing group, 34 to 36 MB for one with eight and 78 to 120 MB for one with
      thirty-two (a frame carries the captures).
      Under it a group of one letter is served to 32,766 repetitions, a group of four
      (`(?:[A-Za-z0-9+/]{4})*`) to 262 KB and one of words to 109 KB (measured on both);
      a class (`[ab]*`) or a possessive group (`(?:a|b)*+`) keeps no frame for
      each repetition and is served at any length.

  Past any of the first four the check is stopped and the call refused with `... could not
  be matched against the required pattern in the work its length allows`; past the frames,
  with `... could not be matched against the required pattern in the memory a check may
  hold`. A host whose pattern needs more anchors it, writes a class where its repeated group
  is one (`[ab]*` for `(?:a|b)*`), or bounds the string with `maxLength`, which is read
  first; under `pattern_dialect: :pcre` it may also make the group possessive (`*+`), which
  ECMA-262 has not. Every bound reads what the library is given: under the default, the
  pattern as written out.

  A short string is matched as one try from the start of the string, behind a prefix that
  reads up to where the pattern would have begun: it answers as the pattern does (measured),
  and its work is one count where each position of the string had its own.

  Under `pattern_dialect: :pcre`, three kinds of pattern cannot be run as one try: one
  holding a backtracking verb (`(*PRUNE)` and the like), one that recurses into the whole of
  itself (`(?R)`), and one that does not compile inside a group (an unclosed `\\Q`, or a `#` comment under `(?x)`
  that runs to the end). None is ECMA-262, which is what JSON Schema says a pattern is.
  Whether a pattern holds a verb or such a recursion is the library's own reading, not a
  reading of the text: `\\(*`, `[(*]`, `[(*-9]` and an escaped backslash before `g<0>`
  hold neither (31 spellings that are characters and 23 that are tokens were each judged
  as the library reads them on OTP 28 and 29). (The three constructs of
  the 16,384-byte rule above are looked for as characters anywhere in the pattern, so an
  escaped backslash before a digit counts as a back-reference there.) Such a pattern is
  matched plain at any length, under the allowance and the clock, in two
  processes where a short string against any other pattern takes one.

  Every match runs in a process of its own, which the caller watches and is not linked to.
  Under `pattern_dialect: :pcre` the runtime's library can end the process it runs in, past
  any `try` (under the default, neither kind of pattern below can be written): a match that
  has given its time slice back and then meets a heap limit the pattern names
  (`(*LIMIT_HEAP=...)`), or a recursion that comes back to where it began (`(?R)`, `(?1)`),
  is raised as `internal_error`, which the runtime hands to no handler (read in the
  runtime's source for OTP 28 and 29, and measured on both). Such a check is refused
  as not matching, which is what the library answers for the same match when it has not
  given its slice back, and the caller goes on. The runtime logs that end itself, as an
  error that carries the start of the string: that line is the runtime's, and only a
  pattern of one of those two kinds can cause it.

  **Any other keyword is refused, not ignored**: a schema using `oneOf`, `$ref`, `if`, or
  anything else outside the list above is refused when the catalog is validated at startup,
  and a call against such a schema is refused rather than dispatched. A schema the server
  advertises is therefore always one it enforces in full.
  """

  alias BeamMCP.Schema.ECMA

  @type result :: :ok | {:error, String.t()}

  # PCRE, brought as near ECMA-262 as its options go: `:unicode` without `:ucp` keeps `\d` and
  # `\w` ASCII, and `:dollar_endonly` keeps `$` from matching before a trailing newline. No
  # option gives ECMA-262's `\s` or `.`: `:ucp` would make `\s` Unicode's White_Space (which
  # has U+0085 and lacks U+FEFF) and take `\d` and `\w` with it, and the newline options stop
  # `.` at too little or too much. So the default does not use the library's: it writes every
  # class out as its code points (BeamMCP.Schema.ECMA), and `:pcre` keeps the difference,
  # which the moduledoc states and a test pins.
  @pattern_options [:unicode, :dollar_endonly]

  # Where a call keeps what its pattern checks have spent (see "what a pattern check may cost").
  @clock {__MODULE__, :pattern_clock}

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
  def validate(arguments, schema), do: validate(arguments, schema, [])

  @doc """
  Validates `arguments` against `schema`, as `validate/2` does, under `opts`.

  `opts` takes `:pattern_dialect`: `:ecma` (the default) reads a `pattern` as ECMA-262 reads
  it, which is what JSON Schema says a pattern is; `:pcre` reads it as 1.0.2 did, by the
  runtime's PCRE. Anything else raises `ArgumentError`. See "How a pattern is read" above.
  """
  @spec validate(map(), map(), keyword()) :: result()
  def validate(arguments, schema, opts) when is_map(arguments) and is_map(schema) do
    dialect = dialect!(opts)

    with :ok <- check_schema_at(schema, "the schema", dialect) do
      outer = Process.put(@clock, {0, 0, 0})

      try do
        check(arguments, compile_patterns(schema, dialect), [])
      after
        if outer, do: Process.put(@clock, outer), else: Process.delete(@clock)
      end
    end
  end

  def validate(_arguments, _schema, opts) do
    dialect!(opts)
    {:error, "arguments must be an object"}
  end

  @dialects [:ecma, :pcre]

  @doc false
  # The `:pattern_dialect` of `opts`, `:ecma` when there is none. Anything else raises: it
  # is the host's option, and a typo read as the default would change what every pattern
  # admits without a word.
  @spec dialect!(keyword()) :: :ecma | :pcre
  def dialect!(opts) when is_list(opts) do
    case Keyword.get(opts, :pattern_dialect, :ecma) do
      dialect when dialect in @dialects ->
        dialect

      other ->
        raise ArgumentError,
              "pattern_dialect must be :ecma or :pcre, got: #{inspect(other)}"
    end
  end

  @doc false
  # The schema itself: every keyword enforced or an annotation, every value well-formed. Read
  # by `BeamMCP.Catalog.validate/1` at startup, and by `validate/2` on every call, so a
  # catalog whose answer changes after startup cannot advertise what is not enforced either.
  @spec check_schema(term(), keyword()) :: result()
  def check_schema(schema, opts \\ []), do: check_schema_at(schema, "the schema", dialect!(opts))

  @doc false
  # The most values an instance of `schema` can carry, counted as `BeamMCP.JSON` counts a body
  # (each value one, each key one), or `:infinity` where the schema bounds nothing. Read as
  # `validate/2` reads the schema, so no value it admits carries more: each kind the `type`
  # allows (every kind when there is none); an array's `maxItems` times its `items`; an
  # object's declared properties when `additionalProperties` is `false`, or `maxProperties`
  # times the largest of its property and additional schemas; `const` and `enum` may only
  # lower the answer. A keyword whose value is not well-formed bounds nothing here:
  # `validate/2` refuses that schema on its own.
  @spec max_values(term()) :: non_neg_integer() | :infinity
  def max_values(schema) when is_map(schema) and not is_struct(schema) do
    kinds =
      case Map.get(schema, "type") do
        nil -> @types
        type -> List.wrap(type)
      end

    by_kind = kinds |> Enum.map(&kind_values(&1, schema)) |> largest()

    [by_kind, const_values(schema), enum_values(schema)]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(&least/2)
  end

  def max_values(_schema), do: :infinity

  defp kind_values(kind, _schema) when kind in ["string", "integer", "number", "boolean", "null"],
    do: 1

  defp kind_values("array", schema) do
    case Map.get(schema, "maxItems") do
      0 ->
        1

      max when is_integer(max) and max > 0 ->
        plus(1, times(max, max_values(Map.get(schema, "items", true))))

      _none ->
        :infinity
    end
  end

  defp kind_values("object", schema) do
    case Map.get(schema, "properties", %{}) do
      %{} = properties when not is_struct(properties) ->
        declared = Enum.map(properties, fn {_name, sub} -> max_values(sub) end)
        additional = Map.get(schema, "additionalProperties", true)
        least(only_declared(declared, additional), by_count(schema, declared, additional))

      _malformed ->
        :infinity
    end
  end

  defp kind_values(_unknown, _schema), do: :infinity

  # `additionalProperties: false`: the object holds the declared properties or fewer, each a
  # key and its value.
  defp only_declared(declared, false),
    do: Enum.reduce(declared, 1, fn values, sum -> plus(sum, plus(1, values)) end)

  defp only_declared(_declared, _additional), do: :infinity

  # `maxProperties`: that many keys at most, each holding the largest value any of them may.
  defp by_count(schema, declared, additional) do
    case Map.get(schema, "maxProperties") do
      0 ->
        1

      max when is_integer(max) and max > 0 ->
        others =
          case additional do
            false -> []
            %{} = sub when not is_struct(sub) -> [max_values(sub)]
            _any -> [:infinity]
          end

        plus(1, times(max, plus(1, largest(declared ++ others))))

      _none ->
        :infinity
    end
  end

  defp const_values(%{"const" => value}), do: json_values(value)
  defp const_values(_schema), do: nil

  defp enum_values(%{"enum" => values}) when is_list(values),
    do: values |> Enum.map(&json_values/1) |> largest()

  defp enum_values(_schema), do: nil

  # A value's count, as the body carries it.
  defp json_values(%{} = map) when not is_struct(map),
    do: Enum.reduce(map, 1, fn {_key, value}, sum -> sum + 1 + json_values(value) end)

  defp json_values(list) when is_list(list),
    do: Enum.reduce(list, 1, fn value, sum -> sum + json_values(value) end)

  defp json_values(_scalar), do: 1

  defp largest([]), do: 0
  defp largest(counts), do: Enum.reduce(counts, &greater/2)

  defp greater(:infinity, _b), do: :infinity
  defp greater(_a, :infinity), do: :infinity
  defp greater(a, b), do: max(a, b)

  defp least(:infinity, b), do: b
  defp least(a, :infinity), do: a
  defp least(a, b), do: min(a, b)

  defp plus(:infinity, _b), do: :infinity
  defp plus(_a, :infinity), do: :infinity
  defp plus(a, b), do: a + b

  defp times(_a, :infinity), do: :infinity
  defp times(a, b), do: a * b

  # Sorted, as `check_properties/3` is: the first defect named is part of a -32603's text.
  defp check_schema_at(schema, where, dialect) when is_map(schema) and not is_struct(schema) do
    Enum.reduce_while(Enum.sort(schema), :ok, fn {key, value}, :ok ->
      continue_or_halt(check_keyword(key, value, where, dialect))
    end)
  end

  defp check_schema_at(_schema, where, _dialect), do: {:error, "#{where} must be a JSON object"}

  defp check_keyword(key, _value, _where, _dialect) when key in @annotations, do: :ok

  defp check_keyword("x-" <> _, _value, _where, _dialect), do: :ok

  defp check_keyword("type", type, where, _dialect) do
    types = List.wrap(type)

    if types != [] and proper_list?(types) and Enum.all?(types, &(&1 in @types)),
      do: :ok,
      else: {:error, "#{where}: type must name JSON types (#{Enum.join(@types, ", ")})"}
  end

  # The values a refusal displays and a comparison reads: JSON values only, so neither can
  # raise on a host's term (a tuple in an enum has no JSON text).
  defp check_keyword("enum", values, where, _dialect) do
    if is_list(values) and json_value?(values),
      do: :ok,
      else: {:error, "#{where}: enum must be a list of JSON values"}
  end

  defp check_keyword("const", value, where, _dialect) do
    if json_value?(value), do: :ok, else: {:error, "#{where}: const must be a JSON value"}
  end

  # A property's name is the key a client's string meets: anything else could never match,
  # so the property would be advertised and never checked.
  #
  # `__struct__` is refused by name, at every depth. A declared top-level property becomes an
  # atom key of the arguments the host receives, and a map whose `:__struct__` key a caller
  # fills is the shape of a forged struct: the class of hex.pm's CVE-2026-129514, where such
  # maps reached code that trusted their struct-ness. No legitimate schema needs the name.
  defp check_keyword("properties", properties, where, dialect)
       when is_map(properties) and not is_struct(properties) do
    Enum.reduce_while(Enum.sort(properties), :ok, fn
      {"__struct__", _sub}, :ok ->
        {:halt,
         {:error,
          "#{where}: property name \"__struct__\" is refused: the arguments would carry the key that marks a struct"}}

      {name, sub}, :ok when is_binary(name) ->
        continue_or_halt(check_schema_at(sub, "#{where}, property #{name}", dialect))

      {name, _sub}, :ok ->
        {:halt, {:error, "#{where}: a property name is #{kind_of(name)}, not a string"}}
    end)
  end

  defp check_keyword("properties", _, where, _dialect),
    do: {:error, "#{where}: properties must be an object"}

  defp check_keyword("required", required, where, _dialect) do
    if proper_list?(required) and Enum.all?(required, &is_binary/1),
      do: :ok,
      else: {:error, "#{where}: required must be a list of property names"}
  end

  defp check_keyword("additionalProperties", value, _where, _dialect) when is_boolean(value),
    do: :ok

  defp check_keyword("additionalProperties", value, where, dialect),
    do: check_schema_at(value, "#{where}, additionalProperties", dialect)

  defp check_keyword("items", value, where, dialect),
    do: check_schema_at(value, "#{where}, items", dialect)

  defp check_keyword("uniqueItems", value, where, _dialect) do
    if is_boolean(value), do: :ok, else: {:error, "#{where}: uniqueItems must be a boolean"}
  end

  defp check_keyword("pattern", pattern, where, :pcre) when is_binary(pattern) do
    case Regex.compile(pattern, @pattern_options) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "#{where}: pattern is not a valid regular expression"}
    end
  end

  # ECMA-262's reading: the pattern is parsed by ECMA-262's grammar and written out for the
  # library (`BeamMCP.Schema.ECMA`), and what is written out must compile. A pattern either
  # step refuses is refused by name, so a host learns at startup what it wrote and why.
  defp check_keyword("pattern", pattern, where, :ecma) when is_binary(pattern) do
    with {:ok, source} <- ECMA.translate(pattern),
         {:ok, _} <- Regex.compile(source, @pattern_options) do
      :ok
    else
      {:error, {reason, _at}} ->
        {:error,
         "#{where}: pattern cannot be compiled by this runtime's regular-expression library: #{reason}"}

      {:error, reason} ->
        {:error, "#{where}: pattern is not read as ECMA-262 reads it: #{reason}"}
    end
  end

  defp check_keyword("pattern", _, where, _dialect),
    do: {:error, "#{where}: pattern must be a string"}

  defp check_keyword(key, value, where, _dialect)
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

  defp check_keyword(key, value, where, _dialect)
       when key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"] do
    if is_number(value), do: :ok, else: {:error, "#{where}: #{key} must be a number"}
  end

  defp check_keyword(key, _value, where, _dialect) when is_binary(key),
    do: {:error, "#{where} uses #{key}, which this server does not enforce"}

  defp check_keyword(key, _value, where, _dialect),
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
  # already checked, so every pattern compiles. The host's `enum` and `const` are put in
  # their comparable form here too, once per call: built at each comparison, an `enum` of E
  # entries under `items` cost E forms for every item of the client's array.
  defp compile_patterns(schema, dialect) do
    Map.new(schema, fn
      {"pattern", pattern} ->
        source = source(pattern, dialect)
        {"pattern", {Regex.compile!(source, @pattern_options), one_try(source), longest(source)}}

      {"enum", allowed} ->
        {"enum", {allowed, MapSet.new(allowed, &json_form/1)}}

      {"const", expected} ->
        {"const", {expected, json_form(expected)}}

      {"properties", properties} ->
        {"properties", Map.new(properties, &compile_property(&1, dialect))}

      {"additionalProperties", %{} = sub} ->
        {"additionalProperties", compile_patterns(sub, dialect)}

      {"items", sub} ->
        {"items", compile_patterns(sub, dialect)}

      other ->
        other
    end)
  end

  defp compile_property({name, sub}, dialect), do: {name, compile_patterns(sub, dialect)}

  # What the library is given: the pattern as written under `:pcre`, and under `:ecma` the
  # pattern as ECMA-262 reads it, written out (the schema was checked, so it translates).
  # Every bound below reads what the library is given.
  defp source(pattern, :pcre), do: pattern

  defp source(pattern, :ecma) do
    {:ok, source} = ECMA.translate(pattern)
    source
  end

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

  # How a refusal for a pattern check's cost ends, and the test of a reason for one: by its
  # end, which this module writes, and not by its start, which names the client's path.
  @over " in the work its length allows"
  @deep " in the memory a check may hold"

  @doc false
  def pattern_cost?(reason) when is_binary(reason),
    do:
      String.ends_with?(reason, "the required pattern" <> @over) or
        String.ends_with?(reason, "the required pattern" <> @deep)

  defp check_pattern(_value, nil, _path), do: :ok

  defp check_pattern(value, pattern, path) do
    case matched(pattern, value) do
      :match ->
        :ok

      :over ->
        {:error, "#{label(path)} could not be matched against the required pattern" <> @over}

      :deep ->
        {:error, "#{label(path)} could not be matched against the required pattern" <> @deep}

      :nomatch ->
        {:error, "#{label(path)} does not match the required pattern"}
    end
  end

  # ---- what a pattern check may cost -----------------------------------------------------
  #
  # PCRE tries a pattern at each position of the string in turn, and the pattern is the
  # host's. Three things make a match cost more than its string, and each has its own bound.
  #
  # STEPS. A pattern that nests quantifiers (`(a+)+$`) tries its ways of dividing the string
  # one by one. The library counts those tries, its steps, and stops at ten million of them
  # for each position: 80 ms for 64 bytes, and 22 ms for a 21-byte string that then matches.
  # Until 1.0.2 that was the only bound, so an array of short strings cost that for each.
  #
  # READS INSIDE A STEP, COUNTED. A pattern that reads ahead before it fails (`[0-9]+[a-z]`
  # against digits) reads the rest of the string from every position, the square of its
  # length, in a loop inside one step: 100 KB of digits spent 100,000 steps and four
  # seconds. What counts that is the process's reductions: the VM charges a match for its
  # loops so that it can be scheduled. A pattern that reads a string once spends under one
  # reduction a byte (measured on OTP 28 and 29: 0.06 to 0.81 over nine patterns at 1 MiB),
  # and the quadratic one a thirty-second of the square of the length.
  #
  # READS INSIDE A STEP, CHARGED LITTLE OR NOTHING. Three constructs read as much as the
  # whole string in one step, in a loop the VM is charged little for: `\X`, which reads a
  # grapheme cluster; a back-reference, which compares a capture; and a script run
  # (`(*sr:...)`), which walks all its group matched each time the group closes. An
  # ordinary read is charged a reduction for every 7 to 92 ns of work (22 patterns,
  # measured at 60 KB on OTP 27, 28 and 29). On PCRE2 `\X` is charged one for 84,000 ns, a
  # back-reference one for up to 3,800 and a script run one for 144,000 (at 16 KB). The
  # three are where OTP 28's source for the library charges
  # nothing for a loop over the string (read whole, not run), and generated patterns found
  # no fourth: 3,485 on OTP 28 and 2,252 on OTP 29 against ten strings of 16 KB each (a
  # third of them made of PCRE2's own constructs), every one charged too little holding
  # one of them. The cost of such a step grows with the string, and a match
  # yields only when its charge is spent, so on a long string it does not yield for seconds, and
  # a process that does not yield answers no question, cannot be killed, and holds the
  # timers of its scheduler: no allowance and no clock stops it. Measured on the 1.0.2
  # candidate, whose clock was at 3.1 s for a megabyte: `\X[0-9]` against a letter and a
  # megabyte of combining marks, 25.7 s; `(?i)(\p{L}*)\1[0-9]` against a megabyte of one
  # letter, 9.1 s; `^(*sr:\p{L}*)!!` against 200 KB of one letter, 44 s (all PCRE2).
  #
  # What cannot be stopped is not started. A pattern holding one of them is run against a
  # string of @uncharged_bytes or less, and a longer string is refused. At that length the
  # clock below ends what the allowance does not see, at the match's next yield: the worst
  # string measured held its call 1.0 to 1.6 s (the clock's second and then one stretch of
  # up to 0.55 s without a yield).
  #
  # FRAMES. None of the three counts memory. A group that repeats (`(?:a|b)*`, `(\w+\s?)*`)
  # keeps a frame for each repetition until the match ends, so that it can come back to
  # it, and a megabyte of one letter against `^(?:a|b)*c` held 545 to 592 MB for the one
  # check (resident, measured), for 0.1 to 0.3 s: far inside
  # the allowance. The library counts how deep its frames go and has a limit for it, ten
  # million by default; a check runs under @frames. At that depth a match was measured
  # holding 17 to 18 MB for a pattern with no capturing group, 34 to 36 MB for one with
  # eight and 78 MB (OTP 28) or 120 MB (OTP 29) for one with thirty-two (a frame carries the
  # captures): for eight groups or fewer, under the 49 MiB that decoding a body at the cap may hold. Under it a group of
  # one letter is served to 32,766 repetitions, one of four
  # (`(?:[A-Za-z0-9+/]{4})*`) to 262 KB, words to 109 KB (measured); a class
  # (`[ab]*`) and a group that gives nothing back (`(?:a|b)*+`) keep no frame for each
  # repetition and are served at any length. Past it the check is refused, by its own
  # words, since what was short is memory and not work.
  #
  # So:
  #
  #   * A string of @inline_bytes or less is run as ONE TRY, under a limit of
  #     @steps_per_byte steps for each byte and @steps_base besides. One try is the pattern
  #     with `(?s:.*?)` in front, anchored: it matches exactly where the pattern matches
  #     anywhere (4,224 generated patterns against nine strings each, on PCRE2 and on OTP 27's
  #     PCRE 8,
  #     and 30 ordinary patterns against 57 short strings: no answer differs), and its one
  #     try is one count against the limit, where each position had a count of its own.
  #     Ordinary patterns need 5 steps a byte at most (measured), so
  #     the limit is over four times that. At this length a step reads 256 bytes at most.
  #   * A longer string is matched with an allowance of @reductions_per_byte reductions for
  #     each byte and @reductions_base besides: about forty times what a single read spends.
  #     The answer comes back with what it spent, and
  #     the allowance is applied to that figure, not to when the watch happened to look: the
  #     same string against the same pattern is answered the same way every time.
  #   * The whole call has a clock: @clock_base_us microseconds, @clock_us_per_byte for
  #     each byte of the strings its patterns have read, and @clock_us_per_check for each
  #     check. A single read of a megabyte takes 1 to 45 ms and a refusal by the allowance
  #     under half a second, so the clock is four times past either and stops only what
  #     neither count sees. A check of a short string costs 2.3 microseconds, most of it the
  #     process it runs in (measured: the 349,525 empty strings a body at the cap can hold
  #     take 0.8 s), so each check brings over three times that. It is the call's, so many
  #     strings share it. Time is the one bound here that the machine's load can move, which
  #     is why it is the last and the widest.
  #
  # A check past any of the three is refused, and the total a request can make a schema
  # spend on patterns is in proportion to the request. Every run, one try or plain, on
  # either library, is under the frame limit besides.
  #
  # NO MATCH RUNS IN THE CALLER. The library can end the process it runs in, and no `try`
  # is given the error: the runtime's code for a match that comes back from a yield has no
  # case for two of the library's answers (its heap limit, which a pattern may set with
  # `(*LIMIT_HEAP=n)`, and a recursion that loops, `(?R)` or `(?1)` reached again where it
  # began) and raises `internal_error` for them, an error the
  # runtime marks as one no handler gets. The same answers before any yield are "no match".
  # Read in erl_bif_re.c and beam_common.c for OTP 28 and 29, and measured on both: a
  # match in the caller ended the caller on the 31st string of 250 bytes, and 200,000
  # bytes ended it every time. So:
  #
  #   * a short string's one try runs in a process by itself. Its step limit is its bound,
  #     so nothing has to be able to stop it, and a caller killed meanwhile leaves it the
  #     steps it had;
  #   * a longer string's match runs linked under a guard, which counts what it spends,
  #     reads the clock, traps exits so that it sees the match end whoever ended it, and
  #     watches the caller, so that a caller killed in the middle of a check (its client
  #     closed the connection) takes the check with it.
  #
  # The caller is linked to neither and watches the one it started. That process ends with
  # the answer as its reason, so the caller waits on one fresh reference for one message,
  # whoever ended the process: the runtime finds a message to a fresh reference without
  # reading the messages that were waiting before it, so a check does not cost the caller's
  # mailbox (it did: a thousand long strings against 150,000 waiting messages was measured
  # in seconds), and a caller that traps exits (a Plug under Bandit's HTTP/1 handler, a
  # host's GenServer) is left no message of any kind. A match the runtime ended is "no
  # match", as the library has it before a yield. The runtime logs that end itself.
  #
  # OTP 27 IS NOT RUN. Its library, PCRE 8, could stop counting reductions in a plain match
  # and stop yielding, and a process in that state could not be stopped (measured: 100 KB of
  # digits, 7 runs of 12, five seconds each). 1.0.2 ran every long string there as one try
  # to keep it stoppable; from 1.1.0 the floor is OTP 28 (mix.exs), and that path is gone.
  #
  # THREE KINDS OF PATTERN CANNOT BE RUN AS ONE TRY: one holding a backtracking verb
  # (`(*PRUNE)`), one that recurses into the whole of itself (`(?R)`, `(?0)`, `\g<0>`), and
  # one the library will not compile with a group around it (an unclosed `\Q`, a `#` comment
  # under `(?x)` to the end). Such a pattern is run plain in the process, at any length,
  # under the allowance and the clock.
  @inline_bytes 256
  @steps_per_byte 32
  @steps_base 256
  @reductions_per_byte 32
  @reductions_base 4_096
  @watch_ms 1
  @clock_base_us 1_000_000
  @clock_us_per_byte 2
  @clock_us_per_check 8
  @uncharged_bytes 16_384
  @frames 65_536

  defp one_try(pattern) do
    with false <- whole_pattern?(pattern),
         {:ok, compiled} <-
           :re.compile("(?s:.*?)(?:" <> pattern <> ")", [:anchored | @pattern_options]) do
      compiled
    else
      _plain -> nil
    end
  end

  # Does the pattern hold a backtracking verb, or call the whole of itself? THE LIBRARY IS
  # ASKED, NOT A READER OF OUR OWN. `\(*` is a literal parenthesis any number of times and
  # `[(*]` is a class, so the characters anywhere are not the answer (the candidate looked
  # for them anywhere, and ran a telephone number's pattern plain). A second cut followed
  # the pattern itself, past escapes, quotations and classes, and a review found spellings
  # it followed differently from the library (a class that opens with `\E` keeps a `]`
  # that follows as a character): what came after was read as inside the class, a `(?R)`
  # there was not seen, and the one-try form below then recursed into its own prefix and
  # could admit what the pattern refuses. So each mark is put to the library: the pattern
  # is compiled once more with characters put inside the mark that no token can hold (`Z`
  # after `(?`, which is no group the library knows; `!` where a group's number or name
  # goes). Where the mark stood as characters (escaped, quoted, in a class, in a comment)
  # the pattern still compiles; where it stood as a token it cannot. The changed copy is
  # longer by what was put in, so a place where length counts could refuse it for that and
  # take characters for a token: one such place was measured on OTP 27's PCRE 8 (a group
  # inside a lookbehind, `(?<=a(?:\Q(?R\E|bcd))x`), and on OTP 28 and 29 (PCRE2 10.48,
  # 10.47) it is read as characters (measured). No token was read as characters (the 23
  # measured). What would settle it for good is the library saying what it read. THE MARK
  # ITSELF IS
  # KEPT WHOLE, first character to last: a third cut replaced it, and in a class where its
  # last character began a range (`[(*-9]`, `[(?0-9]`) the replacement made a range out of
  # order, the pattern stopped compiling and an ECMA-262 class was taken for a verb. That
  # cut also looked for the three spellings with `\g` anywhere, and took an escaped
  # backslash before `g<0` for a recursion. Each mark is given with what it becomes and
  # with the shortest token of its kind in that spelling: if the library ever comes to
  # compile that, every pattern holding the mark is taken to hold the token. (Measured:
  # 31 spellings that are characters and 23 that are tokens, each judged as the library
  # reads it on PCRE2 10.48 and 10.47.)
  @whole_marks [
    {"(*", "(?Z*", "(?Z*F)"},
    {"(?R", "(?ZR", "(?ZR)"},
    {"(?0", "(?Z0", "(?Z0)"},
    {"\\g<0", "\\g<!0", "()\\g<!0>"},
    {"\\g'0", "\\g'!0", "()\\g'!0'"},
    {"\\g{0", "\\g{!0", "()\\g{!0}"}
  ]

  defp whole_pattern?(pattern), do: Enum.any?(@whole_marks, &token?(pattern, &1))

  defp token?(pattern, {mark, unknown, shortest}) do
    String.contains?(pattern, mark) and
      (compiles?(shortest) or not compiles?(String.replace(pattern, mark, unknown)))
  end

  defp compiles?(pattern), do: match?({:ok, _compiled}, :re.compile(pattern, @pattern_options))

  # The longest string a pattern is run against: any, but for a pattern holding a
  # construct the library charges too little for (above). A back-reference in any of its
  # spellings (`\g` and `\k` are taken whole: what else they spell is not ECMA-262), and
  # a script run in its four. The characters
  # are looked for ANYWHERE in the pattern: an escaped backslash before a digit (`\\1`) or
  # `\X` inside a quotation counts, and such a pattern refuses a long string it could have
  # been run against. That is the direction this errs in on purpose: a reading that can
  # miss the construct runs a megabyte against it.
  @back_references ["\\1", "\\2", "\\3", "\\4", "\\5", "\\6", "\\7", "\\8", "\\9"] ++
                     ["\\g", "\\k", "(?P="]
  @script_runs ["(*sr:", "(*script_run:", "(*asr:", "(*atomic_script_run:"]
  @uncharged ["\\X" | @back_references] ++ @script_runs

  defp longest(pattern),
    do: if(String.contains?(pattern, @uncharged), do: @uncharged_bytes, else: :any)

  # One check, on the call's clock: refused before it starts if the clock is spent, and
  # after it if it spent the clock. `validate/2` starts the clock.
  defp matched({_plain, _one_try, longest}, value)
       when is_integer(longest) and byte_size(value) > longest,
       do: :over

  defp matched(prepared, value) do
    {spent, bytes, checks} = Process.get(@clock, {0, 0, 0})
    bytes = bytes + byte_size(value)
    checks = checks + 1

    left =
      @clock_base_us + @clock_us_per_byte * bytes + @clock_us_per_check * checks - spent

    if left <= 0 do
      :over
    else
      started = System.monotonic_time(:microsecond)
      answer = within(prepared, value, started + left)
      took = System.monotonic_time(:microsecond) - started
      Process.put(@clock, {spent + took, bytes, checks})
      if took > left, do: :over, else: answer
    end
  end

  # A short string: one try under a step limit, in a process the caller watches.
  defp within({_plain, one_try, _longest}, value, _until)
       when one_try != nil and byte_size(value) <= @inline_bytes do
    steps = @steps_per_byte * byte_size(value) + @steps_base
    alone(fn -> run_once(one_try, value, steps) end)
  end

  # A longer string, or a pattern with no one-try form: plain, under the allowance and the
  # clock.
  defp within({plain, _one_try, _longest}, value, until) do
    allowance = @reductions_per_byte * byte_size(value) + @reductions_base
    guarded(fn -> run(plain, value) end, allowance, until)
  end

  # A match whose own limit is its bound (one try, a short string, a step limit): one
  # process. It ends with its answer as its reason, so the answer and the news that the
  # runtime ended it are one message, to the one reference the caller waits on. Not linked:
  # a caller killed meanwhile leaves it the steps it had.
  defp alone(match) do
    {_pid, ended} = spawn_monitor(fn -> exit({:answered, match.()}) end)
    answer(ended)
  end

  # A match another process must be able to stop: a guard the caller watches, and under
  # the guard the match, linked to it. The guard counts what the match spends and reads
  # the clock; it sees the match end whoever ended it (it traps exits); and it watches the
  # caller, so a caller killed in the middle of a check takes the check with it.
  defp guarded(match, allowance, until) do
    caller = self()

    {_pid, ended} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        caller_gone = Process.monitor(caller)
        guard = self()

        matcher =
          spawn_link(fn ->
            answer = match.()
            {:reductions, spent} = Process.info(self(), :reductions)
            send(guard, {:matched, answer, spent})
          end)

        watch(matcher, caller_gone, allowance, until)
      end)

    answer(ended)
  end

  # A process the runtime ended (the library's `internal_error`, which no `try` is given)
  # did not match, which is what the library answers for the same match when it has not
  # given its time slice back.
  defp answer(ended) do
    receive do
      {:DOWN, ^ended, :process, _pid, {:answered, answer}} -> answer
      {:DOWN, ^ended, :process, _pid, _ended_by_the_runtime} -> :nomatch
    end
  end

  defp watch(matcher, caller_gone, allowance, until) do
    receive do
      {:matched, answer, spent} ->
        answered(answer, spent, allowance)

      {:EXIT, ^matcher, _ended_by_the_runtime} ->
        exit({:answered, :nomatch})

      # Not a normal end, so the link takes the match.
      {:DOWN, ^caller_gone, :process, _pid, _reason} ->
        exit(:caller_gone)
    after
      @watch_ms ->
        case Process.info(matcher, :reductions) do
          {:reductions, spent} when spent <= allowance ->
            if System.monotonic_time(:microsecond) > until,
              do: stopped(matcher, allowance),
              else: watch(matcher, caller_gone, allowance, until)

          _over_or_gone ->
            stopped(matcher, allowance)
        end
    end
  end

  # An answer that came before the stop is the answer, by what it spent: it was sent
  # before the exit, so it is read before the exit. A match that had already ended by
  # itself with no answer was ended by the runtime. Like `watch/4` and `answered/3`, it
  # ends the watching process with the answer as its reason and does not return.
  @spec stopped(pid(), non_neg_integer()) :: no_return()
  defp stopped(matcher, allowance) do
    Process.exit(matcher, :kill)

    receive do
      {:matched, answer, spent} -> answered(answer, spent, allowance)
      {:EXIT, ^matcher, :killed} -> exit({:answered, :over})
      {:EXIT, ^matcher, _ended_by_the_runtime} -> exit({:answered, :nomatch})
    end
  end

  # The allowance is applied to what the match says it spent, not to when the watch
  # happened to look: the same string against the same pattern is answered the same way
  # every time.
  defp answered(answer, spent, allowance),
    do: exit({:answered, if(spent > allowance, do: :over, else: answer)})

  # A string the library stops reading at its own step limit does not match, as before.
  # Neither does one it will not read at all: bytes that are not UTF-8, which no JSON string
  # is and a host calling `validate/2` itself may hand over.
  defp run(pattern, value) do
    limits = [:report_errors, capture: :none, match_limit_recursion: @frames]

    case :re.run(value, Regex.re_pattern(pattern), limits) do
      :match -> :match
      :nomatch -> :nomatch
      {:error, :match_limit_recursion} -> :deep
      {:error, _step_limit_or_not_text} -> :nomatch
    end
  rescue
    ArgumentError -> :nomatch
  end

  defp run_once(compiled, value, steps) do
    limits = [:report_errors, capture: :none, match_limit: steps, match_limit_recursion: @frames]

    case :re.run(value, compiled, limits) do
      :match -> :match
      :nomatch -> :nomatch
      {:error, :match_limit} -> :over
      {:error, :match_limit_recursion} -> :deep
      {:error, _not_text} -> :nomatch
    end
  rescue
    ArgumentError -> :nomatch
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
      #
      # The host's entries were put in their forms when the schema was prepared, as a set:
      # one lookup for each value, however many entries there are.
      {:ok, {allowed, forms}} ->
        if MapSet.member?(forms, json_form(value)),
          do: :ok,
          else: {:error, "#{label(path)} must be one of: #{entries(allowed)}"}

      :error ->
        :ok
    end
  end

  defp check_const(value, schema, path) do
    case Map.fetch(schema, "const") do
      {:ok, {expected, form}} ->
        if form === json_form(value),
          do: :ok,
          else: {:error, "#{label(path)} must be #{entry(expected)}"}

      :error ->
        :ok
    end
  end

  # A value as JSON compares it: by what a number is, not by how it was written (`1.0` is
  # `1`), at every depth; everything else is itself. One number has one form:
  #
  #   * below 2^53 in size, a whole number is the integer, and a float with a fraction is
  #     itself;
  #   * from 2^53 up, every float is whole, and a number a float holds exactly is that float;
  #     an integer no float holds is itself, and is equal to no float.
  #
  # Until 1.0.2 every whole float became the integer, at any size. A float near 1.0e308 is
  # an integer of 1,024 bits, 136 bytes for the float's eight, so an array of them had a
  # form about 19 times the request that carried it.
  @exact 9_007_199_254_740_992
  # The largest float, 2^1024 - 2^971. An integer past it is itself, and is never multiplied:
  # `* 1.0` raises from 2^1024 - 2^970 up, half a step past the largest float.
  @largest_float Integer.pow(2, 1_024) - Integer.pow(2, 971)

  defp json_form(value) when is_float(value) do
    if value < @exact and value > -@exact and trunc(value) == value, do: trunc(value), else: value
  end

  defp json_form(value) when is_integer(value) and (value >= @exact or value <= -@exact) do
    if value <= @largest_float and value >= -@largest_float and trunc(value * 1.0) == value,
      do: value * 1.0,
      else: value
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

  defp plural([_]), do: "y"
  defp plural(_), do: "ies"

  # The host's `enum` in a refusal: its first @entries_max entries, each cut as a key is, and
  # a count of the rest. The whole list is in `tools/list`; written whole into every refusal
  # (and a refusal is on the wire twice), 1,000 entries answered a 90-byte call with 42 KB.
  @entries_max 16

  defp entries(allowed) do
    {shown, rest} = Enum.split(allowed, @entries_max)
    listed = Enum.map_join(shown, ", ", &entry/1)

    case length(rest) do
      0 -> listed
      n -> listed <> " and #{n} more"
    end
  end

  # One value of the host's for a message: text as itself, anything else by its kind. Its
  # JSON would be the whole of it, written in order to be cut.
  defp entry(value) when is_binary(value), do: short(value)
  defp entry(value) when is_map(value), do: "an object"
  defp entry(value) when is_list(value), do: "an array"
  defp entry(value), do: short(BeamMCP.JSON.encode!(value))
end
