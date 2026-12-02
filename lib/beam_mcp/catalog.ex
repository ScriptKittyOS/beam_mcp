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

  @doc """
  Whether a `resources/read` uri is served at all: listed by `resources/1`, or matched by a
  template `templates/1` returns. RFC 6570 level 1 plus reserved expansion, and nothing more;
  every character of a template outside an expression is literal. A template carrying any
  other expression is refused by `validate/1`, so nothing is matched by a rule the package
  does not state.

  The uri is matched, and handed to `c:read_resource/1`, exactly as the client sent it: it is
  not percent-decoded and not normalised. So a variable is held to what it may be read as,
  sent raw or percent-decoded once:

    * `{var}` matches one non-empty segment. It does not match a run holding `/` or `\\`,
      `%2F` or `%5C`, a control character (0x00 to 0x1F, 0x7F) or the percent-encoding of
      one, and it does not match a dot segment: `.` or `..`, with `%2E` read as the dot. A
      resource with an empty id is not one the template names.
    * `{+var}` matches one or more characters across segments. Reserved expansion carries
      separators by definition, so `/`, `\\`, `..` and their encodings are matched and are
      the reader's to decide. A control character or the percent-encoding of one is not.

  Until 1.0.2 `{var}` was any run of bytes without a raw `/`, and `{+var}` any bytes at all.
  What this does not do for a reader: a uri is decoded once here and a reader that decodes
  twice (`%252F`) is not covered, nor is what a file system does with a name (a trailing dot
  or space, a reserved device name).
  """
  @spec readable?(module(), String.t()) :: boolean()
  def readable?(catalog, uri) when is_binary(uri) do
    Enum.any?(resources(catalog), &(&1.uri == uri)) or
      (not control?(uri) and
         Enum.any?(templates(catalog), &variables_match?(&1.uri_template, uri)))
  end

  # An expression the matcher claims: `{varname}` or `{+varname}`, varname as RFC 6570 spells
  # it -- varchars (letters, digits, `_`, a percent-encoded octet) with single dots between
  # them, so `{.e}` is the label operator and not a name. Every other `{...}` is refused by
  # `validate/1` rather than matched by a rule nobody stated.
  @expression ~r/\{[^}]*\}/
  @varchar "(?:[A-Za-z0-9_]|%[0-9A-Fa-f]{2})"
  @claimed ~r/\A\{\+?#{@varchar}(?:\.?#{@varchar})*\}\z/

  # A control character, or the percent-encoding of one. No variable of either kind matches
  # one, so the question is asked of the whole uri, once, before any template is tried.
  @control ~r/[\x00-\x1F\x7F]|%(?:[01][0-9A-Fa-f]|7[Ff])/

  defp control?(uri), do: Regex.match?(@control, uri)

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
  def template_matches?(template, uri), do: not control?(uri) and variables_match?(template, uri)

  defp variables_match?(template, uri) do
    tokens = template_tokens(template)
    walk(uri, tokens, Enum.map(tokens, fn _token -> 0 end), 1, %{})
  end

  defp template_tokens(template) do
    for piece <- String.split(template, @expression, include_captures: true), piece != "" do
      case piece do
        "{+" <> _ -> :reserved
        "{" <> _ -> :segment
        literal -> {:literal, byte_size(literal), literal_table(literal, 0, %{})}
      end
    end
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
  defp complete(:segment, state), do: state >>> 6 &&& 1

  defp advance({:literal, _size, table}, state, may_begin, byte, _kind),
    do: (state <<< 1 ||| may_begin) &&& Map.get(table, byte, 0)

  defp advance(:reserved, state, may_begin, _byte, _kind), do: state ||| may_begin

  # A `{var}` and the byte at hand. A separator, raw or as the `%` that begins the encoding
  # of one, is taken by no state. The bytes after the `%` of a `%2E` carry the two "inside a
  # dot" bits along to the dot they spell, whatever else takes them.
  defp advance(:segment, _state, _may_begin, _byte, :separator), do: 0

  defp advance(:segment, state, may_begin, _byte, kind) do
    inside = (state &&& (@in_first_dot ||| @in_second_dot)) <<< 1
    one = state &&& @one_dot
    past = if (state &&& (@two_dots ||| @held)) == 0, do: 0, else: @held

    case kind do
      :dot -> inside ||| may_begin <<< 2 ||| one <<< 3 ||| past
      :encoded_dot -> inside ||| may_begin ||| one <<< 1 ||| past
      :plain -> inside ||| past ||| if(may_begin == 1 or one != 0, do: @held, else: 0)
    end
  end

  defp byte_kind(<<?., _::binary>>), do: :dot
  defp byte_kind(<<c, _::binary>>) when c in [?/, ?\\], do: :separator
  defp byte_kind(<<?%, ?2, e, _::binary>>) when e in [?E, ?e], do: :encoded_dot
  defp byte_kind(<<?%, ?2, f, _::binary>>) when f in [?F, ?f], do: :separator
  defp byte_kind(<<?%, ?5, c, _::binary>>) when c in [?C, ?c], do: :separator
  defp byte_kind(_other), do: :plain

  # A byte left the states as they were. If any byte that no token is waiting for would too
  # (no literal is part read, no `{var}` is counting dots), the walk jumps to the next byte
  # some token is waiting for: the first byte of a literal that may begin, and for a `{var}`
  # the four that are not plain to it. A long value is then one search, not a step per byte.
  defp skip(rest, tokens, states, skips) do
    if step(tokens, states, 0, :none, :plain) == states do
      {pattern, skips} = waited_for(tokens, states, skips)

      case pattern && :binary.match(rest, pattern) do
        nil -> matched?(tokens, states, 0)
        :nomatch -> matched?(tokens, states, 0)
        {0, _} -> walk(rest, tokens, states, 0, skips)
        {at, _} -> walk(binary_part(rest, at, byte_size(rest) - at), tokens, states, 0, skips)
      end
    else
      walk(rest, tokens, states, 0, skips)
    end
  end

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
          [".", "/", "\\", "%"]

        _ ->
          []
      end

    here ++ waited_bytes(tokens, states, complete(token, state))
  end

  # The first `{...}` the matcher does not claim, or a bare brace outside any expression (not
  # an expression, and not a literal a client can expand: RFC 6570 forbids it), or nil.
  @doc false
  def unclaimed_expression(template) do
    expressions = @expression |> Regex.scan(template) |> List.flatten()
    literal = Regex.replace(@expression, template, "")

    Enum.find(expressions, &(not Regex.match?(@claimed, &1))) ||
      if String.contains?(literal, ["{", "}"]), do: "a brace outside any expression"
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

  @doc """
  Checks that a module is a usable catalog, returning `:ok` or `{:error, reason}`.

  Calls `capabilities/0`, so it belongs where host code may safely run. `BeamMCP.Server.new/1`
  calls it; the HTTP transport's `Plug` `init` callback deliberately does not, because Plug's
  default initialisation is the host's **compile** time and a catalog reading config or ETS
  there would fail for a correct host. That transport checks the export and leaves the shape to
  `BeamMCP.Server.new/1`. (The transport's `init` callback is not linked here: it is a hidden
  callback, and a doc reference to it is a broken link rather than a useful one.)
  """
  @spec validate(module()) :: :ok | {:error, String.t()}
  def validate(catalog) when is_atom(catalog) and not is_nil(catalog) do
    with {:module, _} <- Code.ensure_compiled(catalog),
         true <- function_exported?(catalog, :capabilities, 0) do
      validate_shape(catalog)
    else
      _ -> {:error, "#{inspect(catalog)} does not export capabilities/0"}
    end
  end

  def validate(other), do: {:error, "expected a module, got: #{inspect(other)}"}

  defp validate_shape(catalog) do
    case catalog.capabilities() do
      %{} = caps ->
        validate_keys(catalog, caps)

      other ->
        {:error, "#{inspect(catalog)}.capabilities/0 must return a map, got: #{inspect(other)}"}
    end
  rescue
    e -> {:error, "#{inspect(catalog)}.capabilities/0 raised #{inspect(e.__struct__)}"}
  end

  defp validate_keys(catalog, caps) do
    missing = Enum.reject(@required_keys, &Map.has_key?(caps, &1))

    cond do
      missing != [] ->
        {:error,
         "#{inspect(catalog)}.capabilities/0 is missing required key(s): #{inspect(missing)}"}

      not is_list(caps.tools) ->
        {:error, "#{inspect(catalog)}.capabilities/0's :tools must be a list"}

      not Enum.all?(caps.tools, &match?(%BeamMCP.ToolSpec{}, &1)) ->
        {:error, "#{inspect(catalog)}.capabilities/0's :tools must all be %BeamMCP.ToolSpec{}"}

      # A TOOL'S NAME IS AN ATOM, AND NO TWO TOOLS SHARE ONE. Until 1.0.2 neither was
      # checked here. A name that was a string passed startup and raised at the first
      # `tools/list`. Two tools with one name were both advertised, and `fetch/2` returns the
      # first, so the first one's schema was enforced for both: a call the second schema
      # refuses was dispatched (measured on 1.0.1). Before the schema check, which reads the
      # name.
      (kind = Enum.find_value(caps.tools, &bad_tool_name/1)) != nil ->
        {:error, "#{inspect(catalog)}.capabilities/0's :tools carries #{kind}"}

      (name = repeated_tool_name(caps.tools)) != nil ->
        {:error,
         "#{inspect(catalog)}.capabilities/0's :tools names the tool #{inspect(name)} more " <>
           "than once; a call is checked against the first of them"}

      (bad = Enum.find_value(caps.tools, &unenforceable_schema/1)) != nil ->
        {:error, "#{inspect(catalog)}.capabilities/0's #{bad}"}

      not is_list(caps.resources) ->
        {:error, "#{inspect(catalog)}.capabilities/0's :resources must be a list"}

      not is_list(caps.prompts) ->
        {:error, "#{inspect(catalog)}.capabilities/0's :prompts must be a list"}

      true ->
        with :ok <- validate_resources(catalog, caps.resources),
             do: validate_prompts(catalog, caps.prompts)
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
  defp unenforceable_schema(%BeamMCP.ToolSpec{name: name, input_schema: schema}) do
    case BeamMCP.Schema.check_schema(schema) do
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
