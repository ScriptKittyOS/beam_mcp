# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Catalog do
  @moduledoc """
  The contract a host implements to tell a `BeamMCP.Server` what it offers.

  The server holds no catalog of its own. It advertises what `capabilities/0` returns and
  accepts a `tools/call` only for a tool `capabilities/0` names, so one implementation governs
  both: a tool advertised by `tools/list` and refused by `tools/call` is the defect this
  behaviour exists to make impossible.

  ## The shape

      %{
        tools: [BeamMCP.ToolSpec.t()],
        resources: [BeamMCP.ResourceSpec.t() | BeamMCP.ResourceTemplateSpec.t()],
        prompts: [BeamMCP.PromptSpec.t()]
      }

  Every key is **required and may be empty**. `resources` holds both resources and resource
  templates -- one list, two structs -- so that serving templates added a reader rather than
  a key, and every host that had written `capabilities/0` with an empty list kept working.
  `prompts` holds `BeamMCP.PromptSpec` structs, read by `prompts/list` and `prompts/get`.

  A key that is absent is a malformed catalog, not an empty one; the two are different claims
  and only one of them is checkable.

  ## Resources: advertise and read from one reader, as tools do

  `resources/1` and `templates/1` are the single readers. `resources/list` and
  `resources/templates/list` advertise what they return, and `readable?/2` decides through
  the same readers whether a `resources/read` uri is served at all: a uri the catalog lists,
  or one a listed template matches, is passed to the catalog's `read_resource/1`; any other
  is refused before the reader runs. A catalog that lists a resource or a template must
  export `read_resource/1` -- `validate/1` refuses one that does not, because advertising
  what cannot be read is the defect this behaviour exists to make impossible -- and must
  not name one `uri` or `uri_template` twice, because the lists are paged by key and a
  repeated key is a page boundary that drops an entry (`validate/1` refuses that too).

  `read_resource/1` answers `{:ok, contents}` -- a list of `%{uri: String.t(), text:
  String.t()}` or `%{uri: String.t(), blob: binary()}` maps, each with an optional
  `mime_type:`; the server base64-encodes a blob -- or `{:error, reason}`, which reaches
  the client as the revision's not-found code (`-32602` under 2026-07-28, `-32002` under
  2025-11-25) carrying the reason as data.

  ## Prompts: the same shape, and the tools' own validator

  `prompts/1` is the single reader: `prompts/list` advertises what it returns, and
  `prompts/get` renders only a prompt it names, through the catalog's `get_prompt/2`. A
  prompt's argument list is derived into a JSON Schema (`BeamMCP.PromptSpec.argument_schema/1`)
  and validated by the tools validator before the reader runs, so a prompt argument and a
  tool argument go through one path, and a caller's argument name never becomes an atom.
  `get_prompt/2` receives the arguments keyed by the **declared** names as atoms, as a tool
  dispatch does, and answers `{:ok, %{messages: [...], description: ...}}` -- each message
  `%{role: :user | :assistant, text: String.t()}`, `description` optional -- or
  `{:error, reason}`, which reaches the client as `-32602` carrying the reason as data. A
  catalog that lists a prompt must export `get_prompt/2` and must not name a prompt, or an
  argument within one, twice, nor name either with anything but a string; `validate/1`
  refuses each.

  ## A reader that raises

  `read_resource/1` and `get_prompt/2` are called as a tool's dispatch is: an exception in
  them is not caught by the core. Over HTTP the transport answers `-32603 Internal error`
  with the request's id and logs the exception; on stdio the same answer is written, the
  exception is reported on standard error, and the loop goes on. The shape the reader
  must return is checked, and a wrong shape is `-32603` by name; a raise is the host's.

  ## Why `capabilities/0` and not `BeamMCP.ToolCatalog.all/0`

  This behaviour replaces `BeamMCP.ToolCatalog`, whose callback was `BeamMCP.ToolCatalog.all/0`,
  returning a list.
  Keeping the name while changing the return from a list to a map would compile against every
  existing host and fail at the first request with a `BadMapError`, a silent shape change,
  which is the defect class this repository keeps finding. Renaming makes the break arrive at
  compile time as an unimplemented callback, which is the loudest place it can arrive.
  """

  @typedoc """
  What a host offers. Every key is required, every entry a struct of its key's kind, and
  `validate/1` holds the shape at `BeamMCP.Server.new/1`.
  """
  @type t :: %{
          required(:tools) => [BeamMCP.ToolSpec.t()],
          required(:resources) => [BeamMCP.ResourceSpec.t() | BeamMCP.ResourceTemplateSpec.t()],
          required(:prompts) => [BeamMCP.PromptSpec.t()]
        }

  @typedoc """
  One item of a resource's contents, as the catalog's reader returns it: text as a string, or
  a blob as raw bytes (the server encodes it), with the uri it belongs to and an optional
  MIME type.
  """
  @type contents ::
          %{
            required(:uri) => String.t(),
            required(:text) => String.t(),
            optional(:mime_type) => String.t()
          }
          | %{
              required(:uri) => String.t(),
              required(:blob) => binary(),
              optional(:mime_type) => String.t()
            }

  @callback capabilities() :: t()

  @doc """
  Reads a resource the catalog lists, or one a listed template matches. Required when
  `capabilities/0` names any resource or template; `validate/1` refuses a catalog that lists
  either without it.
  """
  @callback read_resource(uri :: String.t()) :: {:ok, [contents()]} | {:error, term()}

  @typedoc """
  A rendered prompt, as the catalog's reader returns it: the messages in order, each a role
  and its text (this package emits text content only, as it does for tools), and an
  optional description.
  """
  @type rendered :: %{
          required(:messages) => [
            %{required(:role) => :user | :assistant, required(:text) => String.t()}
          ],
          optional(:description) => String.t() | nil
        }

  @doc """
  Renders a prompt the catalog lists, with its arguments validated and keyed by the declared
  names. Required when `capabilities/0` names any prompt; `validate/1` refuses a catalog that
  lists one without it.
  """
  @callback get_prompt(name :: String.t(), arguments :: map()) ::
              {:ok, rendered()} | {:error, term()}

  @optional_callbacks read_resource: 1, get_prompt: 2

  @required_keys [:tools, :resources, :prompts]

  @doc """
  The tools a catalog offers.

  **This is the single reader, and that is the point rather than a convenience.** Both paths go
  through it: `tools/list` advertises what it returns, and `fetch/2` decides callability from
  the same call. Slice 002 fixed a real defect where advertising honoured an injected catalog
  and calling ignored it: two readers, two answers. One function is how that stays fixed, and
  a mutant that gives the two paths different sources is scored in the repository's record
  of the catalog generalisation (a slice archive; not in the package).
  """
  @spec tools(module()) :: [BeamMCP.ToolSpec.t()]
  def tools(catalog), do: catalog.capabilities().tools

  @doc """
  The resources a catalog offers -- the `BeamMCP.ResourceSpec` entries of its `resources`
  list, sorted by `uri`. The single reader for `resources/list` and for readability.
  """
  @spec resources(module()) :: [BeamMCP.ResourceSpec.t()]
  def resources(catalog) do
    entries = for %BeamMCP.ResourceSpec{} = r <- entries(catalog), do: r
    Enum.sort_by(entries, & &1.uri)
  end

  @doc """
  The resource templates a catalog offers -- the `BeamMCP.ResourceTemplateSpec` entries of its
  `resources` list, sorted by `uri_template`. The single reader for
  `resources/templates/list` and for readability.
  """
  @spec templates(module()) :: [BeamMCP.ResourceTemplateSpec.t()]
  def templates(catalog) do
    entries = for %BeamMCP.ResourceTemplateSpec{} = t <- entries(catalog), do: t
    Enum.sort_by(entries, & &1.uri_template)
  end

  # The one call behind both resource readers.
  defp entries(catalog), do: catalog.capabilities().resources

  # The longest uri a template is tried on. One read walks the uri once for every template
  # listed: 1 MB of dots cost 234 ms against one template and 6.6 s against thirty (measured
  # before this bound). At 8,192 bytes thirty templates cost tens of milliseconds.
  @template_uri_max 8_192

  @doc """
  Whether a `resources/read` uri is served at all: listed by `resources/1`, or matched by a
  template `templates/1` returns. RFC 6570 level 1 plus reserved expansion, and nothing more;
  every character of a template outside an expression is literal. A template carrying any
  other expression is refused by `validate/1`, so nothing is matched by a rule the package
  does not state.

  The uri is matched, and handed to `c:read_resource/1`, exactly as the client sent it: it is
  not percent-decoded and not normalised. So a variable is held to what it may be read as,
  sent raw or percent-decoded once:

    * `{var}` matches one non-empty segment. It does not match a run holding `/`, `\\`, `?`
      or `#`, raw or percent-encoded (`%2F`, `%5C`, `%3F`, `%23`), which end a path or a
      host to a reader that parses the uri; and it does not match a dot segment: `.` or
      `..`, with `%2E` read as the dot. A resource with an empty id is not one the template
      names.
    * A `{var}` in the authority of a template (after a scheme and `//`, before the next
      `/`, `?` or `#`: `https://{tenant}.example.com/`) also does not match `:`, `@`, `[`
      or `]`, raw or percent-encoded, which divide an authority into userinfo, host and
      port.
    * `{+var}` matches one or more characters across segments. Reserved expansion carries
      separators by definition, so `/`, `\\`, `?`, `#`, `..` and their encodings are
      matched and are the reader's to decide.
    * Neither matches a control character or a line break, raw or percent-encoded: 0x00 to
      0x1F, 0x7F, U+0080 to U+009F, U+2028, U+2029.
    * No template matches a uri that is not UTF-8 once its percent-escapes are decoded
      (`%C0%AF`, the two-byte form of `/` that UTF-8 forbids; `%FF`). A `%` that begins no
      escape is itself.
    * No template is tried on a uri longer than 8,192 bytes. One read costs the uri's length
      for every template listed, so the length is what a client can multiply; a uri listed
      by `resources/1` is read at any length.

  A uri is served when any one template matches it, and the reader is handed the uri, not
  the template: a reader that trusts `{id}` to be one segment must not also list a
  `{+path}` whose matches reach the same uris.

  Until 1.0.2 `{var}` was any run of bytes without a raw `/`, and `{+var}` any bytes at all.
  What this does not do for a reader: a uri is decoded once here and a reader that decodes
  twice (`%252F`) is not covered; a character that only looks like a dot or a separator, or becomes
  one under Unicode normalisation (U+2024, U+FF0F), is plain text here; and what a file
  system does with a name (a trailing dot or space, a reserved device name) is the reader's.
  """
  @spec readable?(module(), String.t()) :: boolean()
  def readable?(catalog, uri) when is_binary(uri) do
    Enum.any?(resources(catalog), &(&1.uri == uri)) or
      (byte_size(uri) <= @template_uri_max and not control?(uri) and text?(uri) and
         Enum.any?(templates(catalog), &variables_match?(&1.uri_template, uri)))
  end

  # An expression the matcher claims: `{varname}` or `{+varname}`, varname as RFC 6570 spells
  # it -- varchars (letters, digits, `_`, a percent-encoded octet) with single dots between
  # them, so `{.e}` is the label operator and not a name. Every other `{...}` is refused by
  # `validate/1` rather than matched by a rule nobody stated.
  @expression ~r/\{[^}]*\}/
  @varchar "(?:[A-Za-z0-9_]|%[0-9A-Fa-f]{2})"
  @claimed ~r/\A\{\+?#{@varchar}(?:\.?#{@varchar})*\}\z/

  # A control character or a line break, or the percent-encoding of one: C0, DEL, C1 (U+0080
  # to U+009F, which holds NEL), U+2028 and U+2029. No variable of either kind matches one,
  # so the question is asked of the whole uri, once, before any template is tried. The
  # expression reads bytes; a uri is UTF-8, where 0xC2 and 0xE2 only ever begin a character.
  @control ~r/[\x00-\x1F\x7F]|\xC2[\x80-\x9F]|\xE2\x80[\xA8\xA9]|%(?:[01][0-9A-Fa-f]|7[Ff]|[Cc]2%[89][0-9A-Fa-f]|[Ee]2%80%[Aa][89])/

  defp control?(uri), do: Regex.match?(@control, uri)

  # The same characters as they stand in text, for the uri once it is decoded.
  @raw_control ~r/[\x00-\x1F\x7F]|\xC2[\x80-\x9F]|\xE2\x80[\xA8\xA9]/

  # Is the uri UTF-8, as it stands and once its percent-escapes are decoded? `%C0%AF` is no
  # character's encoding: it is the two-byte form of `/`, which UTF-8 forbids and a lenient
  # decoder reads as the slash. No rule for a value sees a separator in it, so, like a
  # control character, it is asked of the whole uri before any template is tried. Both
  # forms are asked: a uri that is not UTF-8 as it stands can spell a character half raw and
  # half escaped (0xC2 and then `%85`), which the expression above reads as neither, and the
  # decoded form is asked for the control characters once more for the same reason. (No JSON
  # string is such a uri; a host that calls `readable?/2` with bytes of its own may hold one.)
  defp text?(uri) do
    String.valid?(uri) and
      case :binary.match(uri, "%") do
        :nomatch ->
          true

        _found ->
          decoded = uri |> unescaped([]) |> IO.iodata_to_binary()
          String.valid?(decoded) and not Regex.match?(@raw_control, decoded)
      end
  end

  # One pass: a `%` that begins no escape is itself, and what follows it is read from where
  # it stands (rebuilt for each such `%`, a uri of them cost the square of its length).
  defp unescaped(<<?%, a, b, rest::binary>> = from_percent, acc) do
    case {hex(a), hex(b)} do
      {high, low} when is_integer(high) and is_integer(low) ->
        unescaped(rest, [acc, high * 16 + low])

      _not_an_escape ->
        <<?%, after_percent::binary>> = from_percent
        unescaped(after_percent, [acc, ?%])
    end
  end

  defp unescaped(<<byte, rest::binary>>, acc), do: unescaped(rest, [acc, byte])
  defp unescaped(<<>>, acc), do: acc

  defp hex(c) when c in ?0..?9, do: c - ?0
  defp hex(c) when c in ?A..?F, do: c - ?A + 10
  defp hex(c) when c in ?a..?f, do: c - ?a + 10
  defp hex(_other), do: nil

  # ---- the matcher ----------------------------------------------------------------------
  #
  # A template is walked as a row of places, and the uri is read once, a byte at a time, with
  # the set of places the match may be at kept as it goes. Nothing is tried twice, so the cost
  # is the uri's length times the template's, whatever either holds. Until 1.0.2 a template
  # was turned into a regular expression (`[^/]+` for a variable), and the library that ran
  # it backtracks: two variables in one segment cost the square of the uri, 37 seconds for
  # one 600 KB uri (measured on 1.0.1), and the library's step limit did not count the steps
  # that cost it.
  #
  # The answer is the one the expression gave: true when there is some way to give every
  # variable a value. Each token of the template keeps one small integer:
  #
  #   * a literal, a bit per byte of it: bit j is set when its first j + 1 bytes have just
  #     been read (several may be, in a literal that repeats itself);
  #   * a `{+var}`, 1 once it holds at least one byte;
  #   * a `{var}`, seven bits, for what it holds so far: one dot, two dots, or anything else,
  #     with two bits apiece for being inside the `%2E` that spells a first or a second dot.
  #     Only "anything else" lets the next token begin, which is the rule that a variable is
  #     not a dot segment, kept without ever knowing where the variable began.
  #
  # A token may take the byte at hand when the token before it was complete after the byte
  # before: a literal read to its end, a `{+var}` holding a byte, a `{var}` holding anything
  # but dots.
  import Bitwise

  @in_first_dot 0b0000011
  @one_dot 0b0000100
  @in_second_dot 0b0011000
  @two_dots 0b0100000
  @held 0b1000000

  @doc false
  def template_matches?(template, uri),
    do: not control?(uri) and text?(uri) and variables_match?(template, uri)

  defp variables_match?(template, uri) do
    tokens = template_tokens(template)
    walk(uri, tokens, Enum.map(tokens, fn _token -> 0 end), 1, %{})
  end

  # A `{var}` is `:host` when what the template spells before it is a scheme, `//`, and
  # nothing that ends an authority: it stands in the host, the port or the userinfo, where
  # `:`, `@`, `[` and `]` divide one from another. (An expression before it is read as one
  # letter: what a `{+var}` there may hold is not known, and the stricter rule is the safe
  # one.)
  @in_authority ~r/\A(?:[A-Za-z][A-Za-z0-9+.\-]*:)?\/\/[^\/?#\\]*\z/

  defp template_tokens(template) do
    pieces =
      for piece <- String.split(template, @expression, include_captures: true),
          piece != "",
          do: piece

    {tokens, _before} =
      Enum.map_reduce(pieces, "", fn
        "{+" <> _, before ->
          {:reserved, before <> "v"}

        "{" <> _, before ->
          {if(Regex.match?(@in_authority, before), do: :host, else: :segment), before <> "v"}

        literal, before ->
          {{:literal, byte_size(literal), literal_table(literal, 0, %{})}, before <> literal}
      end)

    tokens
  end

  # For each byte of the literal, the bits of the places it stands at.
  defp literal_table(<<>>, _at, table), do: table

  defp literal_table(<<byte, rest::binary>>, at, table),
    do: literal_table(rest, at + 1, Map.update(table, byte, 1 <<< at, &(&1 ||| 1 <<< at)))

  defp walk(<<>>, tokens, states, first, _skips), do: matched?(tokens, states, first)

  defp walk(<<byte, rest::binary>> = uri, tokens, states, first, skips) do
    next = step(tokens, states, first, byte, byte_kind(uri))

    cond do
      Enum.all?(next, &(&1 == 0)) -> false
      next == states -> skip(rest, tokens, next, skips)
      true -> walk(rest, tokens, next, 0, skips)
    end
  end

  # The template is matched when its last token is complete after the uri's last byte; a
  # template with no token matches the uri with no byte.
  defp matched?([], [], first), do: first == 1
  defp matched?([token], [state], _first), do: complete(token, state) == 1
  defp matched?([_token | tokens], [_state | states], first), do: matched?(tokens, states, first)

  defp step([], [], _may_begin, _byte, _kind), do: []

  defp step([token | tokens], [state | states], may_begin, byte, kind) do
    [
      advance(token, state, may_begin, byte, kind)
      | step(tokens, states, complete(token, state), byte, kind)
    ]
  end

  defp complete({:literal, size, _table}, state), do: state >>> (size - 1) &&& 1
  defp complete(:reserved, state), do: state
  defp complete(segment, state) when segment in [:segment, :host], do: state >>> 6 &&& 1

  defp advance({:literal, _size, table}, state, may_begin, byte, _kind),
    do: (state <<< 1 ||| may_begin) &&& Map.get(table, byte, 0)

  defp advance(:reserved, state, may_begin, _byte, _kind), do: state ||| may_begin

  # A `{var}` and the byte at hand. A separator, raw or as the `%` that begins the encoding
  # of one, is taken by no state. The bytes after the `%` of a `%2E` carry the two "inside a
  # dot" bits along to the dot they spell, whatever else takes them.
  #
  # A `{var}` in an authority is the same, and takes no mark of an authority either; to one
  # anywhere else such a mark is a plain byte.
  defp advance(_segment, _state, _may_begin, _byte, :separator), do: 0
  defp advance(:host, _state, _may_begin, _byte, :authority_mark), do: 0

  defp advance(_segment, state, may_begin, _byte, kind) do
    inside = (state &&& (@in_first_dot ||| @in_second_dot)) <<< 1
    one = state &&& @one_dot
    past = if (state &&& (@two_dots ||| @held)) == 0, do: 0, else: @held

    case kind do
      :dot -> inside ||| may_begin <<< 2 ||| one <<< 3 ||| past
      :encoded_dot -> inside ||| may_begin ||| one <<< 1 ||| past
      _plain -> inside ||| past ||| if(may_begin == 1 or one != 0, do: @held, else: 0)
    end
  end

  defp byte_kind(<<?., _::binary>>), do: :dot
  # `?` and `#` end a path or a host as `/` ends a segment: a `{var}` takes neither, raw or
  # encoded. (The candidate for 1.0.2 took `%3F` and `%23`: a reader that decodes and then
  # parses read a query or a fragment where the template spelled a path.)
  defp byte_kind(<<c, _::binary>>) when c in [?/, ?\\, ??, ?#], do: :separator
  defp byte_kind(<<c, _::binary>>) when c in [?:, ?@, ?[, ?]], do: :authority_mark
  defp byte_kind(<<?%, ?2, e, _::binary>>) when e in [?E, ?e], do: :encoded_dot
  defp byte_kind(<<?%, ?2, f, _::binary>>) when f in [?F, ?f], do: :separator
  defp byte_kind(<<?%, ?5, c, _::binary>>) when c in [?C, ?c], do: :separator
  defp byte_kind(<<?%, ?2, ?3, _::binary>>), do: :separator
  defp byte_kind(<<?%, ?3, f, _::binary>>) when f in [?F, ?f], do: :separator
  defp byte_kind(<<?%, ?3, a, _::binary>>) when a in [?A, ?a], do: :authority_mark
  defp byte_kind(<<?%, ?4, ?0, _::binary>>), do: :authority_mark
  defp byte_kind(<<?%, ?5, b, _::binary>>) when b in [?B, ?b, ?D, ?d], do: :authority_mark
  defp byte_kind(_other), do: :plain

  # A byte left the states as they were. If any byte that no token is waiting for would too
  # (no literal is part read, no `{var}` is counting dots), the walk jumps to the next byte
  # some token is waiting for: the first byte of a literal that may begin, and for a `{var}`
  # the four that are not plain to it. A long value is then one search, not a step per byte.
  defp skip(rest, tokens, states, skips) do
    if step(tokens, states, 0, :none, :plain) == states do
      {pattern, skips} = waited_for(tokens, states, skips)

      case next_waited(rest, pattern) do
        :nomatch -> matched?(tokens, states, 0)
        {0, _} -> walk(rest, tokens, states, 0, skips)
        {at, _} -> walk(binary_part(rest, at, byte_size(rest) - at), tokens, states, 0, skips)
      end
    else
      walk(rest, tokens, states, 0, skips)
    end
  end

  # No byte is waited for (nil) reads as no match. Told apart by the clause, not by `&&`:
  # Elixir 1.17 compiles `pattern && ...` to a guard comparing the compiled pattern, which
  # is opaque, with `false`, and Dialyzer refused that (the OTP 27 / Elixir 1.17 floor leg
  # through 1.0.2; kept, since the clauses say the same on every compiler).
  defp next_waited(_rest, nil), do: :nomatch
  defp next_waited(rest, pattern), do: :binary.match(rest, pattern)

  defp waited_for(tokens, states, skips) do
    case skips do
      %{^states => pattern} ->
        {pattern, skips}

      _ ->
        bytes = waited_bytes(tokens, states, 0)
        pattern = if bytes != [], do: :binary.compile_pattern(Enum.uniq(bytes))
        {pattern, Map.put(skips, states, pattern)}
    end
  end

  defp waited_bytes([], [], _may_begin), do: []

  defp waited_bytes([token | tokens], [state | states], may_begin) do
    here =
      case token do
        {:literal, _size, table} when may_begin == 1 ->
          for {byte, bits} <- table, (bits &&& 1) == 1, do: <<byte>>

        :segment when may_begin == 1 or state != 0 ->
          [".", "/", "\\", "%", "?", "#"]

        :host when may_begin == 1 or state != 0 ->
          [".", "/", "\\", "%", "?", "#", ":", "@", "[", "]"]

        _ ->
          []
      end

    here ++ waited_bytes(tokens, states, complete(token, state))
  end

  # The first `{...}` the matcher does not claim, or a bare brace outside any expression (not
  # an expression, and not a literal a client can expand: RFC 6570 forbids it), or a `%` in
  # a literal that does not begin a percent-encoded octet, or nil.
  #
  # The `%` is asked of each literal by itself, as the matcher reads them. A literal ending
  # in `%` or `%2` before a `{var}` let the value supply the rest of an escape the rules for
  # a value never saw begin: `x://d/%{a}` matched `x://d/%2E%2E` and `x://d/%2Fetc`.
  @doc false
  def unclaimed_expression(template) do
    expressions = @expression |> Regex.scan(template) |> List.flatten()
    literals = String.split(template, @expression)

    cond do
      expression = Enum.find(expressions, &(not Regex.match?(@claimed, &1))) ->
        expression

      Enum.any?(literals, &String.contains?(&1, ["{", "}"])) ->
        "a brace outside any expression"

      Enum.any?(literals, &Regex.match?(~r/%(?![0-9A-Fa-f]{2})/, &1)) ->
        "a % that does not begin a percent-encoded octet"

      true ->
        nil
    end
  end

  @doc """
  The prompts a catalog offers, sorted by `name`. The single reader for `prompts/list` and
  for `prompts/get`.
  """
  @spec prompts(module()) :: [BeamMCP.PromptSpec.t()]
  def prompts(catalog), do: Enum.sort_by(catalog.capabilities().prompts, & &1.name)

  @doc "Finds the spec a prompt name refers to, or `:error` -- through `prompts/1`."
  @spec fetch_prompt(module(), String.t()) :: {:ok, BeamMCP.PromptSpec.t()} | :error
  def fetch_prompt(catalog, name) when is_binary(name) do
    Enum.find_value(prompts(catalog), :error, &if(&1.name == name, do: {:ok, &1}))
  end

  @doc """
  Finds the spec a tool name refers to, or `:error`.

  One lookup, used by every caller that has to answer "which tool does this name mean". The
  core uses it to decide whether a `tools/call` is callable at all; the HTTP transport uses it
  to read the `x-mcp-header` annotations it must validate against. Two implementations of this
  question would be two answers, which is precisely the header-versus-body disagreement the
  transport's validation exists to prevent.

  ## This function raises on a malformed catalog, and the `@spec` does not say so

  Stated rather than caught, and the reason is the guarantee above. A host bug turned into
  `:error` is indistinguishable from "no such tool", so a catalog that is broken would present
  exactly as a catalog that is working and simply does not have that tool. That is the
  advertise-versus-call disagreement this behaviour exists to prevent, reintroduced by the
  error handling meant to be defensive.

  Measured on this tree rather than inherited from a prior note (the probe's transcript is
  in the repository's record of the catalog generalisation, not in the package):

      host spec.name is a binary, not an atom       ArgumentError
      capabilities/0 returns a non-list map         BadMapError
      capabilities/0 returns nil                    Protocol.UndefinedError
      module is not loaded / does not exist         UndefinedFunctionError

  Use `validate/1` to refuse these at startup instead, which is what `BeamMCP.Server.new/1`
  does.
  """
  @spec fetch(module(), String.t() | atom()) :: {:ok, BeamMCP.ToolSpec.t()} | :error
  def fetch(catalog, name) when is_atom(name), do: fetch(catalog, Atom.to_string(name))

  def fetch(catalog, name) when is_atom(catalog) and is_binary(name) do
    catalog
    |> tools()
    |> Enum.find_value(:error, fn spec ->
      if Atom.to_string(spec.name) == name, do: {:ok, spec}
    end)
  end

  def fetch(_catalog, _name), do: :error

  @doc false
  # The values a request may carry, asked by both transports of a body past
  # `BeamMCP.JSON.max_values/0` before it is decoded: that many, and for a `tools/call` that
  # many plus what the named tool's `inputSchema` admits in its arguments
  # (`BeamMCP.Schema.max_values/1`). The tool is found by `fetch/2`, the one lookup the core
  # makes, so the bound is the one for the tool the core would call. A tool the catalog does
  # not list admits nothing past the base, and a schema that bounds nothing, nothing at all
  # (`:infinity`). It calls the host's `capabilities/0`, and raises when that does.
  @spec max_values(module() | nil, map()) :: non_neg_integer() | :infinity
  def max_values(catalog, %{method: "tools/call", name: name})
      when is_atom(catalog) and not is_nil(catalog) and is_binary(name) do
    base = BeamMCP.JSON.max_values()

    case fetch(catalog, name) do
      {:ok, spec} ->
        case BeamMCP.Schema.max_values(spec.input_schema) do
          :infinity -> :infinity
          values -> base + values
        end

      :error ->
        base
    end
  end

  def max_values(_catalog, _survey), do: BeamMCP.JSON.max_values()

  @doc """
  Checks that a module is a usable catalog, returning `:ok` or `{:error, reason}`.

  Calls `capabilities/0`, so it belongs where host code may safely run. `BeamMCP.Server.new/1`
  calls it; the HTTP transport's `Plug` `init` callback deliberately does not, because Plug's
  default initialisation is the host's **compile** time and a catalog reading config or ETS
  there would fail for a correct host. That transport checks the export and leaves the shape to
  `BeamMCP.Server.new/1`. (The transport's `init` callback is not linked here: it is a hidden
  callback, and a doc reference to it is a broken link rather than a useful one.) An HTTP host
  that wants the check at startup puts `child_spec/1` in its supervision tree.
  """
  @spec validate(module()) :: :ok | {:error, String.t()}
  def validate(catalog), do: validate(catalog, [])

  @doc """
  Checks that a module is a usable catalog, as `validate/1` does, under `opts`.

  `opts` takes `:pattern_dialect`, `:ecma` (the default) or `:pcre`: how a tool schema's
  `pattern` is read, as `BeamMCP.Schema.validate/3` reads it. `BeamMCP.Server.new/1` passes
  its own.
  """
  @spec validate(module(), keyword()) :: :ok | {:error, String.t()}
  def validate(catalog, opts) when is_atom(catalog) and not is_nil(catalog) do
    dialect = BeamMCP.Schema.dialect!(opts)

    with {:module, _} <- Code.ensure_compiled(catalog),
         true <- function_exported?(catalog, :capabilities, 0) do
      validate_shape(catalog, dialect)
    else
      _ -> {:error, "#{inspect(catalog)} does not export capabilities/0"}
    end
  end

  def validate(other, _opts), do: {:error, "expected a module, got: #{inspect(other)}"}

  @doc """
  A child for the host's supervision tree that checks a catalog when the tree starts.

      children = [
        {BeamMCP.Catalog, catalog: MyApp.Catalog},
        {Bandit, plug: {BeamMCP.Transport.HTTP, catalog: MyApp.Catalog, ...}, port: 4000}
      ]

  It calls `validate/2` once, as the supervisor starts its children, and keeps no process. A
  catalog `validate/2` accepts starts nothing (`:ignore`). One it refuses fails the
  supervisor's start, so the host does not come up, with
  `{:invalid_catalog, catalog, reason}` in the start error and `reason` the sentence
  `validate/2` gives.

  `BeamMCP.Server.new/1`, and with it the stdio transport, refuses such a catalog when it
  starts. The HTTP transport checks only that the module exports `capabilities/0`, because
  Plug may initialise it at the host's compile time (see `validate/1`). Its requests then
  answer `500` / `-32603`. This child is how an HTTP host refuses the catalog at startup
  instead. Place it before the transport, and after any child whose state `capabilities/0`
  reads.

  Options: `:catalog`, the module (required), and `:pattern_dialect`, as `validate/2` takes it.
  Pass the dialect the transport is given. Any other option raises `ArgumentError`, as a
  missing catalog or an unknown dialect does, when the child spec is built.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    {catalog, rest} = Keyword.pop(opts, :catalog)

    case Keyword.keys(rest) -- [:pattern_dialect] do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown option(s) for BeamMCP.Catalog: #{inspect(unknown)}"
    end

    unless is_atom(catalog) and not is_nil(catalog) and catalog not in [true, false] do
      raise ArgumentError, "BeamMCP.Catalog requires :catalog, a module; got: #{inspect(catalog)}"
    end

    _ = BeamMCP.Schema.dialect!(rest)

    %{
      id: {__MODULE__, catalog},
      start: {__MODULE__, :check_at_start, [catalog, rest]},
      restart: :temporary
    }
  end

  @doc false
  def check_at_start(catalog, opts) do
    case validate(catalog, opts) do
      :ok -> :ignore
      {:error, reason} -> {:error, {:invalid_catalog, catalog, reason}}
    end
  end

  defp validate_shape(catalog, dialect) do
    case catalog.capabilities() do
      %{} = caps ->
        validate_keys(catalog, caps, dialect)

      other ->
        {:error, "#{inspect(catalog)}.capabilities/0 must return a map, got: #{inspect(other)}"}
    end
  rescue
    e -> {:error, "#{inspect(catalog)}.capabilities/0 raised #{inspect(e.__struct__)}"}
  end

  defp validate_keys(catalog, caps, dialect) do
    missing = Enum.reject(@required_keys, &Map.has_key?(caps, &1))

    cond do
      missing != [] ->
        {:error,
         "#{inspect(catalog)}.capabilities/0 is missing required key(s): #{inspect(missing)}"}

      not is_list(caps.tools) ->
        {:error, "#{inspect(catalog)}.capabilities/0's :tools must be a list"}

      not is_list(caps.resources) ->
        {:error, "#{inspect(catalog)}.capabilities/0's :resources must be a list"}

      not is_list(caps.prompts) ->
        {:error, "#{inspect(catalog)}.capabilities/0's :prompts must be a list"}

      true ->
        with :ok <- validate_tools(catalog, caps.tools, dialect),
             :ok <- validate_resources(catalog, caps.resources),
             do: validate_prompts(catalog, caps.prompts)
    end
  end

  # The tools list: ToolSpec structs only, each named by an atom no other tool has, each with
  # an input schema enforced in full.
  defp validate_tools(catalog, tools, dialect) do
    cond do
      not Enum.all?(tools, &match?(%BeamMCP.ToolSpec{}, &1)) ->
        {:error, "#{inspect(catalog)}.capabilities/0's :tools must all be %BeamMCP.ToolSpec{}"}

      # A TOOL'S NAME IS AN ATOM, AND NO TWO TOOLS SHARE ONE. Until 1.0.2 neither was
      # checked here. A name that was a string passed startup and raised at the first
      # `tools/list`. Two tools with one name were both advertised, and `fetch/2` returns the
      # first, so the first one's schema was enforced for both: a call the second schema
      # refuses was dispatched (measured on 1.0.1). Before the schema check, which reads the
      # name.
      (kind = Enum.find_value(tools, &bad_tool_name/1)) != nil ->
        {:error, "#{inspect(catalog)}.capabilities/0's :tools carries #{kind}"}

      (name = repeated_tool_name(tools)) != nil ->
        {:error,
         "#{inspect(catalog)}.capabilities/0's :tools names the tool #{inspect(name)} more " <>
           "than once; a call is checked against the first of them"}

      (bad = Enum.find_value(tools, &unenforceable_schema(&1, dialect))) != nil ->
        {:error, "#{inspect(catalog)}.capabilities/0's #{bad}"}

      true ->
        :ok
    end
  end

  # The kind of a name that is not one, never the value: the message goes to whoever reads
  # the host's startup failure, and a kind is enough to find it.
  defp bad_tool_name(%BeamMCP.ToolSpec{name: nil}), do: "a tool name that is nil"
  defp bad_tool_name(%BeamMCP.ToolSpec{name: name}) when is_atom(name), do: nil

  defp bad_tool_name(%BeamMCP.ToolSpec{name: name}) when is_binary(name),
    do: "a tool name that is a string, not an atom"

  defp bad_tool_name(%BeamMCP.ToolSpec{}), do: "a tool name that is not an atom"

  defp repeated_tool_name(tools) do
    names = Enum.map(tools, &Atom.to_string(&1.name))
    List.first(names -- Enum.uniq(names))
  end

  # A tool's input schema must be one BeamMCP.Schema enforces in full: a keyword it would not
  # enforce is refused here, at startup, by name, never advertised and then ignored.
  defp unenforceable_schema(%BeamMCP.ToolSpec{name: name, input_schema: schema}, dialect) do
    case BeamMCP.Schema.check_schema(schema, pattern_dialect: dialect) do
      :ok -> nil
      {:error, reason} -> "tool #{name}: #{reason}"
    end
  end

  # The prompts list: PromptSpec structs only, each with a list of PromptArguments; every
  # name a string; a reader once anything is listed; no prompt named twice, no argument named
  # twice within a prompt.
  defp validate_prompts(catalog, prompts) do
    cond do
      not Enum.all?(prompts, &match?(%BeamMCP.PromptSpec{}, &1)) ->
        {:error,
         "#{inspect(catalog)}.capabilities/0's :prompts must all be %BeamMCP.PromptSpec{}"}

      loose_arguments(prompts) != nil ->
        {:error,
         "#{inspect(catalog)}.capabilities/0's prompt #{inspect(loose_arguments(prompts))} " <>
           "must carry a list of %BeamMCP.PromptArgument{} as its arguments"}

      non_string_name(prompts) != nil ->
        {:bad, value} = non_string_name(prompts)

        {:error,
         "#{inspect(catalog)}.capabilities/0's :prompts carries the name " <>
           "#{inspect(value)}, which is not a string"}

      prompts != [] and not function_exported?(catalog, :get_prompt, 2) ->
        {:error,
         "#{inspect(catalog)} lists a prompt and does not export get_prompt/2, " <>
           "so what it advertises could not be rendered"}

      repeated(Enum.map(prompts, & &1.name)) != nil ->
        {:error,
         "#{inspect(catalog)}.capabilities/0's :prompts names " <>
           "#{inspect(repeated(Enum.map(prompts, & &1.name)))} more than once; the list is paged by name"}

      repeated_argument(prompts) != nil ->
        {prompt, argument} = repeated_argument(prompts)

        {:error,
         "#{inspect(catalog)}.capabilities/0's prompt #{inspect(prompt)} names the argument " <>
           "#{inspect(argument)} more than once"}

      true ->
        :ok
    end
  end

  defp repeated(names) do
    names |> Enum.frequencies() |> Enum.find_value(fn {name, n} -> if n > 1, do: name end)
  end

  # The first prompt whose arguments are not a list of PromptArguments, by name, or nil.
  defp loose_arguments(prompts) do
    Enum.find_value(prompts, fn %BeamMCP.PromptSpec{name: name, arguments: args} ->
      unless is_list(args) and Enum.all?(args, &match?(%BeamMCP.PromptArgument{}, &1)), do: name
    end)
  end

  # The first prompt or argument name that is not a string, tagged, or nil. An atom would be
  # advertised as a string by the encoder and then refused or crashed on: held here, at
  # startup. Tagged because the offending value may itself be nil or false, which a find by
  # value would report as "not found" (a review lane got `name: nil` past the first cut).
  defp non_string_name(prompts) do
    Enum.find_value(prompts, fn %BeamMCP.PromptSpec{name: name, arguments: args} ->
      non_string([name | Enum.map(args, & &1.name)])
    end)
  end

  defp non_string(values),
    do: Enum.find_value(values, &if(not is_binary(&1), do: {:bad, &1}))

  defp repeated_argument(prompts) do
    Enum.find_value(prompts, fn %BeamMCP.PromptSpec{name: name, arguments: args} ->
      if r = repeated(Enum.map(args, & &1.name)), do: {name, r}
    end)
  end

  # The resources list: two structs only; every uri, uri_template and name a string; a reader
  # once anything is listed; no key twice; no template expression the matcher does not claim.
  defp validate_resources(catalog, resources) do
    cond do
      not Enum.all?(resources, &resource_entry?/1) ->
        {:error,
         "#{inspect(catalog)}.capabilities/0's :resources must all be %BeamMCP.ResourceSpec{} " <>
           "or %BeamMCP.ResourceTemplateSpec{}"}

      non_string_field(resources) != nil ->
        {:bad, field, value} = non_string_field(resources)

        {:error,
         "#{inspect(catalog)}.capabilities/0's :resources carries a #{field} of " <>
           "#{inspect(value)}, which is not a string"}

      resources != [] and not function_exported?(catalog, :read_resource, 1) ->
        {:error,
         "#{inspect(catalog)} lists a resource or a template and does not export " <>
           "read_resource/1, so what it advertises could not be read"}

      repeated_key(resources) != nil ->
        {:error,
         "#{inspect(catalog)}.capabilities/0's :resources names " <>
           "#{inspect(repeated_key(resources))} more than once; the lists are paged by key"}

      unclaimed_template(resources) != nil ->
        {template, expression} = unclaimed_template(resources)

        {:error,
         "#{inspect(catalog)}.capabilities/0's :resources has a uri_template #{inspect(template)} " <>
           "with #{inspect(expression)}, which the matcher does not claim " <>
           "(only {varname} and {+varname} are)"}

      true ->
        :ok
    end
  end

  defp unclaimed_template(entries) do
    Enum.find_value(entries, fn
      %BeamMCP.ResourceTemplateSpec{uri_template: t} ->
        if e = unclaimed_expression(t), do: {t, e}

      _ ->
        nil
    end)
  end

  # The first uri or uri_template that appears twice, or nil. The two are separate key spaces
  # (a resource and a template are two lists on the wire), so a uri equal to a template string
  # is not a repeat.
  defp repeated_key(entries) do
    entries
    |> Enum.map(fn
      %BeamMCP.ResourceSpec{uri: uri} -> {:uri, uri}
      %BeamMCP.ResourceTemplateSpec{uri_template: t} -> {:uri_template, t}
    end)
    |> Enum.frequencies()
    |> Enum.find_value(fn {{_, key}, n} -> if n > 1, do: key end)
  end

  # The first uri, uri_template or name that is not a string, tagged with its field, or nil.
  defp non_string_field(entries) do
    Enum.find_value(entries, fn
      %BeamMCP.ResourceSpec{uri: uri, name: name} ->
        non_string_of(uri: uri, name: name)

      %BeamMCP.ResourceTemplateSpec{uri_template: t, name: name} ->
        non_string_of(uri_template: t, name: name)
    end)
  end

  defp non_string_of(fields),
    do: Enum.find_value(fields, fn {field, v} -> if not is_binary(v), do: {:bad, field, v} end)

  defp resource_entry?(%BeamMCP.ResourceSpec{}), do: true
  defp resource_entry?(%BeamMCP.ResourceTemplateSpec{}), do: true
  defp resource_entry?(_), do: false
end
