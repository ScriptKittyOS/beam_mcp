# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.ArgumentsSchemaAndFaultsTest do
  @moduledoc """
  0.10.1's fixes, each pinned by the behaviour a client or a host can observe:

  - JSON `true`, `false` and `null` reach dispatch as `true`, `false` and `nil`, never as the
    strings `"true"`, `"false"` and `"nil"`.
  - The schema a tool advertises is enforced at every depth, and a keyword the server would not
    enforce is refused (at startup, and at call time), never advertised and then ignored.
  - On stdio nothing but protocol messages reaches standard output; the transport's reports go
    to standard error; a response the encoder refuses is answered `-32603` and the loop goes on.
  - A client-facing `-32603` names the broken contract, never the host's module or its term.
  - The pagination cursor is read by the wire's one JSON reader.
  - The HTTP transport logs arities, never a hook's arguments (the conn, the body).
  - A `method` or tool `name` that is not a string is refused by name, not raised on.
  """
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias BeamMCP.{Cursor, Server}
  alias BeamMCP.Schema.ECMA
  alias BeamMCP.Transport.{HTTP, Stdio}

  @meta %{
    "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }

  defmodule Catalog do
    @behaviour BeamMCP.Catalog

    @nested %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "dry_run" => %{"type" => "boolean"},
        "note" => %{"type" => ["string", "null"]},
        "opts" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["mode"],
          "properties" => %{"mode" => %{"type" => "string", "enum" => ["safe"]}}
        },
        "q" => %{"type" => "string", "maxLength" => 3, "pattern" => "^[a-z]+$"},
        "tags" => %{"type" => "array", "items" => %{"type" => "string"}, "maxItems" => 2},
        "flags" => %{"type" => "array", "items" => %{"type" => "boolean"}}
      }
    }

    @impl true
    def capabilities do
      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :t,
            command_class: :observe,
            mode: :read_only,
            description: "t",
            input_schema: @nested
          }
        ],
        resources: [
          %BeamMCP.ResourceSpec{uri: "r://odd", name: "odd"},
          %BeamMCP.ResourceSpec{uri: "r://baditem", name: "baditem"}
        ],
        prompts: []
      }
    end

    @impl true
    def read_resource("r://odd"), do: {:weird, %{db_url: "postgres://admin:HOSTSECRET@db"}}
    def read_resource("r://baditem"), do: {:ok, [%{token: "ITEMSECRET"}]}
  end

  # A catalog whose answer can change after startup: capabilities/0 runs in the calling
  # process, so the schema is read from its dictionary on every call.
  defmodule ChangingCatalog do
    @behaviour BeamMCP.Catalog

    @impl true
    def capabilities do
      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :later,
            command_class: :observe,
            mode: :read_only,
            description: "l",
            input_schema: Process.get(:later_schema, %{"type" => "object"})
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  defmodule OneOfCatalog do
    @behaviour BeamMCP.Catalog

    @impl true
    def capabilities do
      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :either,
            command_class: :observe,
            mode: :read_only,
            description: "e",
            input_schema: %{"type" => "object", "oneOf" => [%{"required" => ["a"]}]}
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  defmodule StructCatalog do
    @behaviour BeamMCP.Catalog

    @impl true
    def capabilities do
      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :forge,
            command_class: :observe,
            mode: :read_only,
            description: "f",
            input_schema: %{
              "type" => "object",
              "properties" => %{"__struct__" => %{"type" => "string"}}
            }
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  defp state(dispatch \\ nil) do
    me = self()

    Server.new(
      catalog: Catalog,
      dispatch:
        dispatch ||
          fn _name, args, _opts ->
            send(me, {:dispatched, args})
            {:ok, %{"echo" => args}}
          end
    )
  end

  defp call(arguments, st \\ state()) do
    message = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "t", "arguments" => arguments, "_meta" => @meta}
    }

    {_state, response} = Server.handle_message(st, message)
    response
  end

  defp dispatched do
    receive do
      {:dispatched, args} -> {:dispatched, args}
    after
      100 -> :not_dispatched
    end
  end

  describe "JSON booleans and null reach dispatch as themselves" do
    test "false is false, true is true, null is nil, at the top level and nested" do
      call(%{"dry_run" => false, "note" => nil, "flags" => [true, false]})

      assert {:dispatched, %{dry_run: false, note: nil, flags: [true, false]}} = dispatched()
    end

    test "a host result carrying booleans and nil goes out as JSON booleans and null" do
      response = call(%{"dry_run" => true})
      assert %{"result" => %{"structuredContent" => %{"echo" => %{"dry_run" => true}}}} = response
    end
  end

  describe "the advertised schema is enforced at every depth" do
    test "a nested additionalProperties: false is refused, naming the path" do
      response = call(%{"opts" => %{"mode" => "safe", "evil" => 1}})
      assert :not_dispatched = dispatched()
      assert %{"result" => %{"isError" => true} = result} = response
      assert inspect(result) =~ "unknown property in opts: evil"
    end

    test "a nested required and a nested enum are refused" do
      call(%{"opts" => %{}})
      assert :not_dispatched = dispatched()
      call(%{"opts" => %{"mode" => "unsafe"}})
      assert :not_dispatched = dispatched()
    end

    test "maxLength, pattern, items and maxItems are refused" do
      for args <- [
            %{"q" => "abcd"},
            %{"q" => "AB"},
            %{"tags" => ["a", 1]},
            %{"tags" => ["a", "b", "c"]}
          ] do
        call(args)
        assert :not_dispatched = dispatched(), "dispatched #{inspect(args)}"
      end
    end

    test "a call that meets the whole schema is dispatched" do
      call(%{"opts" => %{"mode" => "safe"}, "q" => "abc", "tags" => ["x"]})
      assert {:dispatched, %{opts: %{"mode" => "safe"}, q: "abc", tags: ["x"]}} = dispatched()
    end

    # A refusal is bounded whatever the request holds. It once spelled the whole client-chosen
    # path again for every unknown key: one long key above many unknown ones made a 13 KB body
    # build a 4 MB refusal, and a body at the 1 MiB cap gigabytes (a review lane, measured).
    test "a refusal's size does not grow with the request: long keys are cut, long lists counted" do
      schema = %{
        "type" => "object",
        "additionalProperties" => %{
          "type" => "object",
          "properties" => %{},
          "additionalProperties" => false
        }
      }

      long = String.duplicate("k", 4_000)
      inner = Map.new(1..1_000, &{"p#{String.pad_leading(Integer.to_string(&1), 4, "0")}", 0})
      assert {:error, reason} = BeamMCP.Schema.validate(%{long => inner}, schema)

      assert byte_size(reason) < 1_024, "a #{byte_size(reason)}-byte refusal"
      assert reason =~ "unknown properties in " <> String.duplicate("k", 32) <> "…: p0001, p0002"
      refute reason =~ String.duplicate("k", 33)
      assert reason =~ ~r/ and 936 more$/

      # The path is written once, before the names; at the top level there is none.
      assert {:error, "unknown properties in a: x, y"} =
               BeamMCP.Schema.validate(%{"a" => %{"x" => 1, "y" => 2}}, schema)

      assert {:error, "unknown properties: x, y"} =
               BeamMCP.Schema.validate(%{"x" => 1, "y" => 2}, %{
                 "type" => "object",
                 "additionalProperties" => false
               })
    end

    # The bound is in bytes. Its first form cut a key at 32 "characters" with String.slice/3,
    # which counts graphemes, and a base letter followed by any number of combining marks is
    # one grapheme: the key came back whole, once per unknown name, and a 1 MB request drew a
    # 128 MB response. Every size here is asserted with byte_size/1 on the whole refusal, with
    # keys that are long in bytes and short in graphemes.
    @grapheme_schema %{
      "type" => "object",
      "additionalProperties" => %{
        "type" => "object",
        "properties" => %{},
        "additionalProperties" => false
      }
    }

    for {label, key} <- [
          {"combining marks", "k" <> String.duplicate("\u0301", 6_000)},
          {"a zero-width joiner chain", String.duplicate("\u{1F468}\u200D", 2_000)},
          {"a Hangul jamo run", "ᄀ" <> String.duplicate("ᅡ", 4_000)},
          {"plain ASCII", String.duplicate("k", 12_000)},
          {"bytes that are not UTF-8", String.duplicate(<<0xFF>>, 12_000)}
        ] do
      test "a refusal stays small when a path segment is one long key of #{label}" do
        key = unquote(key)
        arguments = %{key => Map.new(1..100, &{"p#{&1}", 0})}
        assert {:error, reason} = BeamMCP.Schema.validate(arguments, @grapheme_schema)

        assert byte_size(reason) < 1_024,
               "a #{byte_size(key)}-byte key gave a #{byte_size(reason)}-byte refusal"
      end
    end

    test "a refusal is the same size whatever the size of the key above it" do
      sizes =
        for marks <- [100, 10_000, 500_000] do
          key = "k" <> String.duplicate("\u0301", marks)
          arguments = %{key => Map.new(1..100, &{"p#{&1}", 0})}
          assert {:error, reason} = BeamMCP.Schema.validate(arguments, @grapheme_schema)
          byte_size(reason)
        end

      assert [size, size, size] = sizes
    end

    test "long keys at every level of the path, and long names under them, stay bounded" do
      leaf = %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

      schema =
        Enum.reduce(1..3, leaf, fn _, sub ->
          %{"type" => "object", "additionalProperties" => sub}
        end)

      key = fn n -> "#{n}" <> String.duplicate("\u0301", 5_000) end
      names = Map.new(1..100, &{String.duplicate("\u{1F468}\u200D", 500) <> "#{&1}", 0})
      arguments = %{key.(1) => %{key.(2) => %{key.(3) => names}}}

      assert {:error, reason} = BeamMCP.Schema.validate(arguments, schema)
      # 3 path segments and 64 names, each at most 32 code points of at most 4 bytes, plus "…".
      assert byte_size(reason) < (3 + 64) * (32 * 4 + 3 + 2) + 64
      assert reason =~ ~r/ and 36 more$/
    end

    test "a tools/call refusal on the wire does not grow with the request" do
      Process.put(:later_schema, @grapheme_schema)
      server = Server.new(catalog: ChangingCatalog, dispatch: fn _, _, _ -> {:ok, %{}} end)

      [small, large] =
        for marks <- [100, 400_000] do
          key = "k" <> String.duplicate("\u0301", marks)

          body =
            BeamMCP.JSON.encode!(%{
              "jsonrpc" => "2.0",
              "id" => 1,
              "method" => "tools/call",
              "params" => %{
                "name" => "later",
                "arguments" => %{key => Map.new(1..100, &{"p#{&1}", 0})},
                "_meta" => @meta
              }
            })

          {:ok, message} = BeamMCP.JSON.decode(body)
          {_state, response} = Server.handle_message(server, message)
          assert response["result"]["isError"]
          byte_size(BeamMCP.JSON.encode!(response))
        end

      assert small == large
      assert large < 4_096
    end

    # The work to refuse a value must not be the value's size times the schema's. `enum` and
    # `const` compare the whole value, so the value is put in its comparable form once, and a
    # size keyword the host wrote is read before either. Counted in reductions, not timed, so
    # the answer is the same on a slow machine.
    test "an enum costs one pass over the client's value, not one per allowed entry" do
      schema = fn n ->
        %{"type" => "object", "properties" => %{"mode" => %{"enum" => Enum.map(1..n, &"v#{&1}")}}}
      end

      arguments = %{"mode" => List.duplicate(0, 100_000)}

      cost = fn n ->
        {:reductions, before} = Process.info(self(), :reductions)
        assert {:error, _} = BeamMCP.Schema.validate(arguments, schema.(n))
        {:reductions, after_} = Process.info(self(), :reductions)
        after_ - before
      end

      {one, hundred} = {cost.(1), cost.(100)}

      assert hundred < 5 * one,
             "100 allowed values cost #{Float.round(hundred / one, 1)} times one allowed value"
    end

    test "a size keyword is read before enum, const and the walk into the value" do
      at = &%{"type" => "object", "properties" => %{"a" => &1}}
      v = &BeamMCP.Schema.validate(%{"a" => &1}, at.(&2))

      # Each value fails two keywords; the refusal is the size keyword's.
      assert {:error, "a must have at most 2 items"} =
               v.([1, 2, 3], %{"enum" => [[1]], "maxItems" => 2})

      assert {:error, "a must have at most 2 items"} =
               v.([1, 2, 3], %{"const" => [1], "maxItems" => 2})

      assert {:error, "a must have at most 2 characters"} =
               v.("abc", %{"enum" => ["x"], "maxLength" => 2})

      assert {:error, "a must have at most 1 properties"} =
               v.(%{"x" => 1, "y" => 2}, %{"const" => %{}, "maxProperties" => 1})

      assert {:error, "a must have at most 1 properties"} =
               v.(%{"x" => 1, "y" => 2}, %{"additionalProperties" => false, "maxProperties" => 1})

      # And at the cost of the count: a list a hundred times longer costs the same to refuse.
      cost = fn size ->
        value = List.duplicate(%{"deep" => [1, 2, 3]}, size)
        schema = at.(%{"maxItems" => 2, "enum" => [[1]], "items" => %{"type" => "object"}})
        {:reductions, before} = Process.info(self(), :reductions)

        assert {:error, "a must have at most 2 items"} =
                 BeamMCP.Schema.validate(%{"a" => value}, schema)

        {:reductions, after_} = Process.info(self(), :reductions)
        after_ - before
      end

      {small, large} = {cost.(1_000), cost.(100_000)}

      assert large < 5 * small + 5_000,
             "refusing 100,000 items cost #{large} reductions, 1,000 cost #{small}"
    end

    test "additionalProperties as a schema checks every undeclared property, naming its path" do
      schema = %{
        "type" => "object",
        "properties" => %{"a" => %{"type" => "string"}},
        "additionalProperties" => %{"type" => "integer"}
      }

      assert {:error, reason} = BeamMCP.Schema.validate(%{"a" => "x", "extra" => "no"}, schema)
      assert reason =~ "extra must be of type integer"
      assert :ok = BeamMCP.Schema.validate(%{"a" => "x", "extra" => 1}, schema)
    end

    test "a list-form type refuses a value of none of its types" do
      call(%{"note" => 1})
      assert :not_dispatched = dispatched()
      call(%{"note" => "fine"})
      assert {:dispatched, %{note: "fine"}} = dispatched()
    end

    test "every keyword the README lists is accepted with a well-formed value" do
      for {key, value} <- [
            {"type", "object"},
            {"enum", [1]},
            {"const", 1},
            {"properties", %{}},
            {"required", []},
            {"additionalProperties", false},
            {"minProperties", 0},
            {"maxProperties", 1},
            {"items", %{}},
            {"minItems", 0},
            {"maxItems", 1},
            {"uniqueItems", true},
            {"minLength", 0},
            {"maxLength", 1},
            {"pattern", "^a$"},
            {"minimum", 0},
            {"maximum", 1},
            {"exclusiveMinimum", 0},
            {"exclusiveMaximum", 1}
          ] do
        assert :ok = BeamMCP.Schema.check_schema(%{key => value}), key
      end
    end

    test "a schema that becomes unenforceable after startup is a server fault (-32603), never blamed on the client" do
      st = Server.new(catalog: ChangingCatalog, dispatch: fn _, a, _ -> {:ok, a} end)
      Process.put(:later_schema, %{"type" => "object", "oneOf" => []})

      {_state, response} =
        Server.handle_message(st, %{
          "jsonrpc" => "2.0",
          "id" => 5,
          "method" => "tools/call",
          "params" => %{"name" => "later", "arguments" => %{}, "_meta" => @meta}
        })

      assert %{"id" => 5, "error" => %{"code" => -32_603, "message" => message}} = response
      assert message =~ "tool later"
      assert message =~ "oneOf"
      refute Map.has_key?(response, "result")
    after
      Process.delete(:later_schema)
    end

    test "a schema using a keyword the server does not enforce is refused at startup, by name" do
      error = assert_raise ArgumentError, fn -> Server.new(catalog: OneOfCatalog) end
      assert error.message =~ "oneOf"
    end

    test "a tool declaring a property named __struct__ is refused at startup, before any atom is made" do
      error = assert_raise ArgumentError, fn -> Server.new(catalog: StructCatalog) end
      assert error.message =~ ~s("__struct__" is refused)
      assert error.message =~ "tool forge"
    end

    test "each numeric bound refuses the value on its wrong side, and only there" do
      schema = fn key, bound ->
        %{"type" => "object", "properties" => %{"n" => %{"type" => "number", key => bound}}}
      end

      for {key, refused, passed} <- [
            {"minimum", 4, 5},
            {"maximum", 6, 5},
            {"exclusiveMinimum", 5, 6},
            {"exclusiveMaximum", 5, 4}
          ] do
        assert {:error, reason} = BeamMCP.Schema.validate(%{"n" => refused}, schema.(key, 5))
        assert reason =~ "n must be"
        assert :ok = BeamMCP.Schema.validate(%{"n" => passed}, schema.(key, 5)), key
      end
    end

    test "pattern reads \\d, \\w and $ as ECMA-262 does, in both dialects: no match before a trailing newline, ASCII digits only" do
      only = fn pattern -> %{"properties" => %{"a" => %{"pattern" => pattern}}} end

      for opts <- [[], [pattern_dialect: :pcre]] do
        v = &BeamMCP.Schema.validate(%{"a" => &1}, only.(&2), opts)

        assert {:error, _} = v.("abc\n", "^[a-z]+$")
        assert {:error, _} = v.("٣", "^\\d$")

        # \w is ASCII (PCRE2, from OTP 28; OTP 27's PCRE 8 also took U+00AA to U+00FF, and the
        # floor is 28 from 1.1.0).
        assert {:error, _} = v.("Ā", "^\\w$")
        assert {:error, _} = v.("é", "^\\w$")

        assert :ok = v.("abc", "^[a-z]+$")
        assert :ok = v.("é", "^.$")
      end
    end

    # ECMA-262's `\s` is TAB, LF, VT, FF, CR, SP, U+FEFF, U+2028, U+2029 and every Zs; its `.`
    # stops at LF, CR, U+2028 and U+2029. The library's own `\s` and `.` are not those, so the
    # default writes each out as its code points (BeamMCP.Schema.ECMA), and an allowlist such
    # as `^\\S+$` refuses what a client's validator refuses. The sets were checked against node
    # 22's `/\\s/u` over every code point.
    @ecma_space ["\t", "\n", "\v", "\f", "\r", " "] ++
                  ["\u00A0", "\u1680", "\u2000", "\u2007", "\u200A", "\u2028", "\u2029"] ++
                  ["\u202F", "\u205F", "\u3000", "\uFEFF"]

    test "pattern reads \\s, \\S and . as ECMA-262 does, by default, inside a class and under negation too" do
      only = fn pattern -> %{"properties" => %{"a" => %{"pattern" => pattern}}} end
      v = &BeamMCP.Schema.validate(%{"a" => &1}, only.(&2))

      for space <- @ecma_space do
        assert :ok = v.(space, "^\\s$")
        assert :ok = v.(space, "^[\\s]$")
        assert {:error, _} = v.(space, "^[^\\s]$")
        assert {:error, _} = v.(space, "^[\\S]$")
        assert {:error, _} = v.("a" <> space <> "b", "^\\S+$")
      end

      # Neither is white space to ECMA-262: U+0085 (the library's \s with Unicode properties
      # takes it), U+180E (Zs until Unicode 6.3), U+200B.
      for other <- ["\u0085", "\u180E", "\u200B"] do
        assert {:error, _} = v.(other, "^\\s$")
        assert :ok = v.("a" <> other <> "b", "^\\S+$")
        assert :ok = v.(other, "^[^\\s]$")
      end

      for terminator <- ["\n", "\r", "\u2028", "\u2029"] do
        assert {:error, _} = v.("a" <> terminator <> "b", "^a.b$")
        # In a class a `.` is the character.
        assert :ok = v.(terminator, "^[^.]$")
      end

      assert :ok = v.("a\u0085b", "^a.b$")
      assert :ok = v.("a😀b", "^a.b$")
    end

    # Kept for a host that sets `pattern_dialect: :pcre`, which reads as 1.0.2 did: the
    # library's `\s` is ASCII's six and its `.` stops only at a line feed, so an allowlist
    # written as what it leaves out admits what a client's validator refuses.
    test "under pattern_dialect: :pcre, \\s is ASCII's six, and . stops only at a line feed, as in 1.0.2" do
      only = fn pattern -> %{"properties" => %{"a" => %{"pattern" => pattern}}} end
      v = &BeamMCP.Schema.validate(%{"a" => &1}, only.(&2), pattern_dialect: :pcre)

      for space <- ["\t", "\n", "\v", "\f", "\r", " "] do
        assert :ok = v.(space, "^\\s$")
        assert {:error, _} = v.("a" <> space <> "b", "^\\S+$")
      end

      for space <- @ecma_space -- ["\t", "\n", "\v", "\f", "\r", " "] do
        assert {:error, _} = v.(space, "^\\s$")
        assert :ok = v.("a" <> space <> "b", "^\\S+$")
        assert {:error, _} = v.("a" <> space <> "b", "^[A-Za-z0-9_.-]+$")
      end

      assert {:error, _} = v.("a\nb", "^a.b$")

      for terminator <- ["\r", "\u2028", "\u2029"] do
        assert :ok = v.("a" <> terminator <> "b", "^a.b$")
      end
    end

    test "lengths count code points, not bytes; every count bound refuses on its side only" do
      at = fn sub -> %{"properties" => %{"a" => sub}} end
      v = &BeamMCP.Schema.validate(%{"a" => &1}, at.(&2))

      # "héé" is 3 code points and 5 bytes; "é" is 1 code point and 2 bytes.
      assert :ok = v.("héé", %{"maxLength" => 3})
      assert {:error, _} = v.("héél", %{"maxLength" => 3})
      assert {:error, _} = v.("é", %{"minLength" => 2})
      assert :ok = v.("éé", %{"minLength" => 2})

      assert {:error, _} = v.([1], %{"minItems" => 2})
      assert :ok = v.([1, 2], %{"minItems" => 2})
      assert {:error, _} = v.(%{}, %{"minProperties" => 1})
      assert :ok = v.(%{"k" => 1}, %{"minProperties" => 1})
      assert {:error, _} = v.(%{"k" => 1, "l" => 2}, %{"maxProperties" => 1})
      assert :ok = v.(%{"k" => 1}, %{"maxProperties" => 1})

      assert {:error, reason} = v.([1, 1], %{"uniqueItems" => true})
      assert reason =~ "a must not repeat items"
      assert :ok = v.([1, 1], %{"uniqueItems" => false})
      assert :ok = v.([1, 2], %{"uniqueItems" => true})
    end

    test "an enum of integers admits 1.0 and hands it on as sent; type: integer beside it refuses" do
      # Stated in the Schema moduledoc: the value a tool receives is the client's spelling.
      open = %{"type" => "object", "properties" => %{"a" => %{"enum" => [1, 2]}}}
      assert :ok = BeamMCP.Schema.validate(%{"a" => 1.0}, open)

      strict = %{
        "type" => "object",
        "properties" => %{"a" => %{"type" => "integer", "enum" => [1, 2]}}
      }

      assert {:error, _} = BeamMCP.Schema.validate(%{"a" => 1.0}, strict)
      assert :ok = BeamMCP.Schema.validate(%{"a" => 1}, strict)

      defmodule Levels do
        def capabilities do
          tool = %BeamMCP.ToolSpec{
            name: :lvl,
            command_class: :observe,
            mode: :read_only,
            description: "d",
            input_schema: %{"type" => "object", "properties" => %{"level" => %{"enum" => [1, 2]}}}
          }

          %{tools: [tool], resources: [], prompts: []}
        end
      end

      me = self()
      dispatch = fn _n, args, _o -> send(me, {:dispatched, args}) && {:ok, %{}} end

      {_state, %{"result" => %{"isError" => false}}} =
        Server.handle_message(Server.new(catalog: Levels, dispatch: dispatch), %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "lvl", "arguments" => %{"level" => 1.0}, "_meta" => @meta}
        })

      assert {:dispatched, %{level: level}} = dispatched()
      assert is_float(level)
    end

    test "enum, const and uniqueItems compare as JSON: 1 is 1.0, at any depth" do
      at = fn sub -> %{"properties" => %{"a" => sub}} end

      assert :ok = BeamMCP.Schema.validate(%{"a" => 1}, at.(%{"enum" => [1.0]}))
      assert :ok = BeamMCP.Schema.validate(%{"a" => [1.0]}, at.(%{"const" => [1]}))
      assert {:error, _} = BeamMCP.Schema.validate(%{"a" => 2}, at.(%{"const" => 1.0}))

      assert {:error, reason} =
               BeamMCP.Schema.validate(%{"a" => [1, 1.0]}, at.(%{"uniqueItems" => true}))

      assert reason =~ "must not repeat items"

      assert {:error, _} =
               BeamMCP.Schema.validate(
                 %{"a" => [%{"n" => 2}, %{"n" => 2.0}]},
                 at.(%{"uniqueItems" => true})
               )

      assert :ok = BeamMCP.Schema.validate(%{"a" => [1, 1.5]}, at.(%{"uniqueItems" => true}))
    end

    test "a property name that is not a string, and an enum or const that is not JSON, are refused, never raised" do
      for schema <- [
            %{"properties" => %{mode: %{"type" => "string"}}},
            %{"properties" => %{1 => %{}}},
            %{"properties" => %{{:a, 1} => %{}}},
            %{{:a, 1} => true},
            %{"properties" => %{"a" => %{"enum" => [{:a, 1}]}}},
            %{"properties" => %{"a" => %{"const" => {:a}}}},
            %{"properties" => %{"a" => %{"enum" => [1 | 2]}}},
            %{"required" => ["a" | :b]},
            %{"type" => ["string" | "null"]},
            %{"properties" => %{"a" => ~r/x/}}
          ] do
        assert {:error, reason} = BeamMCP.Schema.check_schema(schema), inspect(schema)
        assert is_binary(reason)
        assert {:error, _} = BeamMCP.Schema.validate(%{"a" => "x"}, schema)
      end
    end

    test "a property named __struct__ is refused at any depth, at startup and at call time" do
      for schema <- [
            %{"type" => "object", "properties" => %{"__struct__" => %{"type" => "string"}}},
            %{
              "type" => "object",
              "properties" => %{
                "a" => %{"type" => "object", "properties" => %{"__struct__" => %{}}}
              }
            }
          ] do
        assert {:error, reason} = BeamMCP.Schema.check_schema(schema), inspect(schema)
        assert reason =~ ~s(property name "__struct__" is refused)
        assert {:error, _} = BeamMCP.Schema.validate(%{"__struct__" => "Elixir.Foo"}, schema)
      end

      # Its neighbours stay ordinary names.
      assert :ok =
               BeamMCP.Schema.check_schema(%{
                 "properties" => %{"__struct" => %{}, "struct" => %{}, "_struct_" => %{}}
               })
    end

    test "and refused at call time, never dispatched, if it arrives after startup" do
      assert {:error, reason} = BeamMCP.Schema.validate(%{"a" => 1}, %{"oneOf" => []})
      assert reason =~ "oneOf"
    end
  end

  # Four found by the review of the 1.0.2 candidate, each a cost or a size the first fixes
  # left to the client.
  describe "what checking a value costs is the value's size, whatever the schema's" do
    # A test below that names a construct ECMA-262 does not have (a verb, `\\X`, a possessive
    # quantifier, `\\Q`, inline options, recursion) runs under `pattern_dialect: :pcre`, which
    # reads as 1.0.2 did and keeps every bound. Where the same bound reaches ECMA-262's syntax,
    # the default is tested beside it.
    defp pcre(args, schema), do: BeamMCP.Schema.validate(args, schema, pattern_dialect: :pcre)

    defp spent(fun) do
      parent = self()

      spawn_link(fn ->
        {:reductions, before} = Process.info(self(), :reductions)
        result = fun.()
        {:reductions, later} = Process.info(self(), :reductions)
        send(parent, {:spent, result, later - before})
      end)

      assert_receive {:spent, result, reductions}, 60_000
      {result, reductions}
    end

    # The first fix put the client's value in its comparable form once. Each of the host's
    # entries was still put in its form at every comparison, so an array of N small items
    # under `items: {enum: E entries}` cost N x E.
    test "many small values against a long enum cost one lookup each, not one per entry" do
      cost = fn entries ->
        enum = Enum.map(1..entries, &"v#{&1}")
        schema = %{"type" => "object", "properties" => %{"v" => %{"items" => %{"enum" => enum}}}}
        args = %{"v" => List.duplicate("v#{entries}", 50_000)}
        {:ok, reductions} = spent(fn -> BeamMCP.Schema.validate(args, schema) end)
        reductions
      end

      {one, thousand} = {cost.(1), cost.(1_000)}
      assert thousand < 3 * one, "#{one} reductions for 1 entry, #{thousand} for 1,000"
    end

    test "an enum refusal lists a bounded part of the enum, and const is cut like a key" do
      enum = Enum.map(1..1_000, &String.pad_leading(Integer.to_string(&1), 40, "e"))
      schema = %{"type" => "object", "properties" => %{"m" => %{"enum" => enum}}}

      assert {:error, reason} = BeamMCP.Schema.validate(%{"m" => "x"}, schema)
      # Sixteen entries, each cut at 32 characters as a key is, and a count of the rest.
      assert reason =~ "m must be one of: " <> String.duplicate("e", 32) <> "…, "
      assert length(String.split(reason, ", ")) == 16
      assert reason =~ ~r/ and 984 more$/
      assert byte_size(reason) < 1_024

      long = %{
        "type" => "object",
        "properties" => %{"m" => %{"const" => String.duplicate("c", 50_000)}}
      }

      assert {:error, reason} = BeamMCP.Schema.validate(%{"m" => "x"}, long)
      assert byte_size(reason) < 256

      nested = %{
        "type" => "object",
        "properties" => %{"m" => %{"enum" => [%{"k" => List.duplicate(1, 9_000)}]}}
      }

      assert {:error, reason} = BeamMCP.Schema.validate(%{"m" => "x"}, nested)
      assert byte_size(reason) < 256
    end

    # PCRE tries a pattern at every position of the string. One that scans ahead before it
    # fails (`[0-9]+[a-z]` on digits) costs the square of the string, and the library's step
    # limit does not see it: the limit counts calls, and the scan is a loop inside one. 100 KB
    # of digits took 4 s and 200 KB 15 s (measured on OTP 27, 28 and 29); 1 MB is minutes.
    test "a pattern check is given work in proportion to the string, and refuses past it" do
      schema = fn pattern ->
        %{
          "type" => "object",
          "properties" => %{"s" => %{"type" => "string", "pattern" => pattern}}
        }
      end

      for {pattern, string} <- [
            {"[0-9]+[a-z]", String.duplicate("7", 200_000)},
            {"[0-9]+[a-z]", String.duplicate("7", 1_000_000)},
            {"[a-z]+[0-9]", String.duplicate("xyz", 100_000)}
          ] do
        {micros, result} =
          :timer.tc(fn -> BeamMCP.Schema.validate(%{"s" => string}, schema.(pattern)) end)

        assert {:error, reason} = result

        assert reason ==
                 "s could not be matched against the required pattern in the work its length allows"

        assert micros < 3_000_000, "#{div(micros, 1000)} ms for #{byte_size(string)} bytes"
      end
    end

    # A short string is run as one try from the start of the string, and through 1.0.2 on
    # OTP 27 a long one was too. The answer has to be the plain match's, whatever the pattern: where it matches,
    # what it looks behind at, which line its `^` is on. The last four are run plain there:
    # with the prefix, `(*PRUNE)` would end the one try where it ends one of many, and a
    # recursion into the whole pattern would take the prefix with it and skip `zz`.
    test "a long string is answered as the pattern answers, however the check is run" do
      filler = String.duplicate("xy ", 200)

      patterns = [
        "foo",
        "^foo",
        "foo$",
        "^xy",
        "\\Axy foo",
        "(?m)^foo$",
        "(?<=xy )foo",
        "(?<!xy )foo",
        "\\bfoo\\b",
        "(fo)o\\1",
        "foo|bar",
        "^(?:xy )+$",
        "(?i)FOO",
        "\\Gxy",
        "\\Gfoo",
        "é{2}",
        "[^\\n]foo",
        "(?s)xy.foo",
        "xy.foo",
        "(?x) f o o # the word",
        "a(*COMMIT)b|foo",
        "x(*PRUNE)q|foo",
        "(?(R)c|a(?R)b)",
        "\\Qfoo",
        "^[0-9(*)+-]+$",
        "\\(*x",
        "^\\(?0[0-9]+\\)?$",
        "[x](*PRUNE)q|foo",
        "x\\Qy\\E(*PRUNE)q|foo",
        "[[:x](*PRUNE)q|foo",
        "[[:x](*PRUNE)q|fo[o:]",
        "x(?#[)(*PRUNE)q|foo",
        "[]x](*PRUNE)q|foo",
        "[^]q](*PRUNE)q|foo",
        "[[:alpha:]](*PRUNE)q|foo",
        "x\\Q\\\\E(*PRUNE)q|foo"
      ]

      strings = [
        filler,
        filler <> "foo",
        "foo" <> filler,
        filler <> "foo" <> filler,
        filler <> "\nfoo\n" <> filler,
        filler <> "xy\nfoo",
        filler <> "foofo",
        filler <> "Foo bar",
        filler <> "éé",
        filler <> "ab",
        filler <> "acb",
        filler <> "azzcb",
        filler <> "[xy foo",
        "",
        "foo",
        "xy foo",
        "xy\nfoo",
        "foofo",
        "Foo bar",
        "éé",
        "acb",
        "((x",
        "(0123)",
        "+1(555)*12",
        "[xy foo"
      ]

      for pattern <- patterns, string <- strings do
        schema = %{
          "type" => "object",
          "properties" => %{"s" => %{"type" => "string", "pattern" => pattern}}
        }

        plain = Regex.match?(Regex.compile!(pattern, [:unicode, :dollar_endonly]), string)
        checked = pcre(%{"s" => string}, schema) == :ok

        assert checked == plain,
               "#{inspect(pattern)} on #{byte_size(string)} bytes: the pattern says #{plain}"
      end
    end

    test "the allowance is far above what a pattern that reads the string once spends" do
      mib = 1_048_576

      for {pattern, string, answer} <- [
            {"^[A-Za-z0-9_.-]+$", String.duplicate("a", mib), :ok},
            {"^[A-Za-z0-9_.-]+$", String.duplicate("a", mib - 1) <> "!", :refused},
            {"foo", String.duplicate("a", mib) <> "foo", :ok},
            {"(?:alpha|beta|gamma|delta|epsilon|zeta|eta|theta)$",
             String.duplicate("b", mib) <> "eta", :ok},
            {"^(?:[A-Za-z0-9+/]{4})*+$", String.duplicate("QUJD", div(mib, 4)), :ok},
            {"^[\\x{00E0}-\\x{00FF}]+$", String.duplicate("é", div(mib, 2)), :ok},
            {"[0-9]+[a-z]", String.duplicate("7", 200) <> "a", :ok},
            {"[0-9]+[a-z]", String.duplicate("7", 200), :refused}
          ] do
        schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}
        result = pcre(%{"s" => string}, schema)

        case answer do
          :ok -> assert result == :ok, pattern
          :refused -> assert result == {:error, "s does not match the required pattern"}, pattern
        end
      end
    end

    test "a pattern check leaves no process behind, served or refused or cut short" do
      schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => "[0-9]+[a-z]"}}}
      before = Process.list()

      BeamMCP.Schema.validate(%{"s" => String.duplicate("7", 300_000)}, schema)
      BeamMCP.Schema.validate(%{"s" => String.duplicate("7", 3_000) <> "a"}, schema)

      # A caller killed in the middle of a check takes the check with it.
      {pid, ref} =
        spawn_monitor(fn ->
          BeamMCP.Schema.validate(%{"s" => String.duplicate("7", 1_000_000)}, schema)
        end)

      Process.sleep(5)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      Process.sleep(50)

      assert Process.list() -- before == []
    end

    # A linked process that ends by itself leaves an exit message with a caller that traps
    # exits: a Plug under Bandit's HTTP/1 handler is one, and so is a host's GenServer. The
    # caller is linked to no process of a check, and the one message it is sent it reads.
    test "a pattern check leaves no message with a caller that traps exits" do
      schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => "[0-9]+[a-z]"}}}
      trapping = Process.flag(:trap_exit, true)

      assert BeamMCP.Schema.validate(%{"s" => String.duplicate("7", 3_000) <> "a"}, schema) ==
               :ok

      assert {:error, _} =
               BeamMCP.Schema.validate(%{"s" => String.duplicate("7", 300_000)}, schema)

      assert {:error, _} =
               BeamMCP.Schema.validate(%{"s" => String.duplicate("x", 3_000)}, schema)

      Process.sleep(50)
      assert Process.info(self(), :messages) == {:messages, []}
      Process.flag(:trap_exit, trapping)
    end

    # Four more from the review of the candidate's own budget (wave 1).

    # The allowance began at 257 bytes. Under it a string had only the library's ten million
    # steps for each position: `(a+)+$` on a 21-byte item ran 22 ms, matched, and the next
    # item was checked the same way; a megabyte of such items was a quarter of an hour.
    # Now a short string is run as one try under 32 steps a byte and 256 besides (ordinary
    # patterns need 7 a byte at most, measured on both libraries).
    # Read as a substring, `(*` and `(?0` are in `\(*`, `[(*]` and `\(?0`: a pattern for a
    # telephone number was taken for one that cannot be run as one try, and on OTP 27 ran
    # with no bound at all.
    test "a parenthesis that is escaped or in a class is not taken for a verb" do
      short = String.duplicate("a", 19) <> "!a"
      long = String.duplicate("7", 100_000)

      for prefix <- ["\\(*", "[(*]?", "\\(?0?", "(?:\\Q(*\\E)?", "[]\\\\(*]?", "[[:digit:](*]?"] do
        schema = fn pattern ->
          %{
            "type" => "object",
            "properties" => %{"s" => %{"type" => "string", "pattern" => pattern}}
          }
        end

        assert {:error, reason} =
                 pcre(%{"s" => short}, schema.(prefix <> "(a+)+$"))

        assert reason =~ "in the work its length allows", prefix

        assert {:error, reason} =
                 pcre(%{"s" => long}, schema.(prefix <> "[0-9]+[a-z]"))

        assert reason =~ "in the work its length allows", prefix
      end
    end

    # The second cut followed the pattern itself to tell a token from characters, and the
    # library follows some spellings another way: a class that opens with `\E` keeps a `]`
    # after it as a character, so in `[\E][]` the reader took the rest of the pattern for the
    # inside of a class. A `(?R)` there was not seen, the pattern was run as one try, the
    # recursion went into the one-try prefix, and 50 of the 5,461 strings below were served
    # that the pattern refuses (measured). The library is asked now. The answers here are
    # the library's own for every string of the four characters up to six long.
    test "whether a pattern calls the whole of itself is the library's reading, not ours" do
      schema = fn pattern ->
        %{
          "type" => "object",
          "properties" => %{"s" => %{"type" => "string", "pattern" => pattern}}
        }
      end

      strings =
        1..6
        |> Enum.reduce([[""]], fn _, [last | _] = all ->
          [for(s <- last, c <- ["]", "a", "b", "c"], do: s <> c) | all]
        end)
        |> List.flatten()

      patterns = [
        ~S/(?(R)c|[\E][]a(?R)b)/,
        ~S/(?(R)c|[\Q\E][]a(?0)b)/,
        ~S/(?(R)c|]a(?R)b)/,
        ~S/[\E][]c(*COMMIT)a|[\E][]cb/,
        ~S/\(*a(?:c)b/,
        ~S/[(*]a(?:c)b/,
        ~S/\cJ?\(?0?a(?:c)b/
      ]

      for pattern <- patterns do
        library = Regex.compile!(pattern, [:unicode, :dollar_endonly])

        differ =
          for s <- strings,
              pcre(%{"s" => s}, schema.(pattern)) == :ok !=
                Regex.match?(library, s),
              do: s

        assert differ == [], pattern
      end

      # The same spellings in front of a back-reference: a string past the limit is refused,
      # where the reader had not seen the back-reference and ran 20,000 bytes against it.
      tail = String.duplicate("a", 20_000) <> "b"

      for {pattern, first} <- [
            {~S/^[\E][](a*)\1b/, "]"},
            {~S/^[\Q\E][](a*)\1b/, "["},
            {~S/(*:[)^(a*)\1b/, ""}
          ],
          match?({:ok, _}, Regex.compile(pattern, [:unicode, :dollar_endonly])) do
        # Refused by the 16,384-byte rule and by nothing else: the words are those of
        # every refusal for work, so what tells them apart is that no process was started.
        assert {{:error, reason}, 0} =
                 started(fn ->
                   pcre(%{"s" => first <> tail}, schema.(pattern))
                 end)

        assert reason =~ "s could not be matched", pattern
      end
    end

    # A review of that cut found the other direction open. With the mark replaced whole, a
    # class in which the mark's last character begins a range stopped compiling (`[(*-9]`
    # became `[(?Z-9]`, a range out of order) and was taken for a verb, and the three `\g`
    # spellings were still looked for anywhere, so an escaped backslash before `g<0` was
    # taken for a recursion. Such a pattern, ECMA-262 as it is, was run plain: on OTP 27
    # with no bound on its time. Each of the six marks is put to the library now and kept
    # whole, with characters put inside it that no token can hold. What is counted here is
    # the processes one check of a short string starts: one is one try, two (a guard and the
    # match under it) is the plain run.
    test "a mark that is characters is run as one try, and a mark that is a token is not" do
      schema = fn pattern ->
        %{
          "type" => "object",
          "properties" => %{"s" => %{"type" => "string", "pattern" => pattern}}
        }
      end

      started = fn pattern, string ->
        started(fn -> pcre(%{"s" => string}, schema.(pattern)) end)
      end

      for {pattern, string} <- [
            {~S/^[(*-9]+$/, "(*7"},
            {~S/^[(?0-9]+$/, "(?7"},
            {~S/^[(?R-Y]+$/, "(?S"},
            {~S/^[!-(*-9]+$/, "!(7"},
            {~S/^\\g<0>$/, ~S/\g<0>/},
            {~S/^\\g'0'$/, ~S/\g'0'/},
            # `g{0}` is no `g` at all, so this one is a backslash and nothing more.
            {~S/^\\g{0}$/, "\\"},
            {~S/^\Q\g<0>\E$/, ~S/\g<0>/},
            {~S/^[\\g<0-9]+$/, ~S/\g<7/},
            {~S/^(?#\g<0>)a$/, "a"},
            {~S/^\(*a(?:c)b$/, "((acb"},
            {~S/^[(*]a(?:c)b$/, "*acb"},
            {~S/^\cJ?\(?0?a(?:c)b$/, "(0acb"}
          ] do
        assert Regex.match?(Regex.compile!(pattern, [:unicode, :dollar_endonly]), string), pattern
        assert started.(pattern, string) == {:ok, 1}, pattern
      end

      for {pattern, string} <- [
            {~S/[(*-9]+(*COMMIT)a/, "(*7a"},
            {~S/[(?0-9](*PRUNE)a/, "7a"},
            {~S/a(?R)?b/, "aabb"},
            {~S/a(?0)?b/, "aabb"},
            {~S/a\g<0>?b/, "aabb"},
            {~S/a\g'0'?b/, "aabb"},
            {~S/\\\g<0>?b/, ~S/\\bb/},
            {~S/\\g<0\g<0>?b/, ~S/\g<0\g<0bb/},
            {~S/[\E][]c(*COMMIT)a|[\E][]cb/, "]ca"}
          ] do
        assert Regex.match?(Regex.compile!(pattern, [:unicode, :dollar_endonly]), string), pattern
        assert started.(pattern, string) == {:ok, 2}, pattern
      end
    end

    # THE ONE PLACE WHERE THAT READING ERRED, held here so that a change in it is seen. The
    # changed copy is longer than the pattern, and OTP 27's PCRE 8 held the alternatives of a
    # group inside a lookbehind to one length: characters were taken for a token there. PCRE2
    # (OTP 28 on, the floor from 1.1.0) reads both as characters, one try like the pattern
    # beside each that differs by one letter. The first spelling holds `\g`, so the
    # 16,384-byte rule refuses a longer string; the second holds none of that rule's
    # characters and is served at any length.
    test "a mark in a lookbehind whose alternatives must be of one length is read as characters" do
      schema = fn pattern ->
        %{
          "type" => "object",
          "properties" => %{"s" => %{"type" => "string", "pattern" => pattern}}
        }
      end

      started = fn pattern, string ->
        started(fn -> pcre(%{"s" => string}, schema.(pattern)) end)
      end

      marked = 1

      long = String.duplicate("y", 20_000)

      for {pattern, beside, served} <- [
            {~S/^(?:(?<=a(?:\\g<0|bcde))x|y+)$/, ~S/^(?:(?<=a(?:\\h<0|bcde))x|y+)$/, false},
            {~S/^(?:(?<=a(?:\Q(?R\E|bcd))x|y+)$/, ~S/^(?:(?<=a(?:\Q(?S\E|bcd))x|y+)$/, true}
          ] do
        assert started.(pattern, "y") == {:ok, marked}, pattern
        assert started.(beside, "y") == {:ok, 1}, beside
        assert pcre(%{"s" => long}, schema.(beside)) == :ok, beside

        if served do
          assert pcre(%{"s" => long}, schema.(pattern)) == :ok, pattern
        else
          assert {:error, reason} = pcre(%{"s" => long}, schema.(pattern))
          assert reason =~ "s could not be matched", pattern
        end
      end
    end

    test "a short string has a bound of its own" do
      schema = fn pattern ->
        %{
          "type" => "object",
          "properties" => %{
            "v" => %{"type" => "array", "items" => %{"type" => "string", "pattern" => pattern}}
          }
        }
      end

      item = String.duplicate("a", 19) <> "!a"

      assert {:error, reason} =
               BeamMCP.Schema.validate(%{"v" => List.duplicate(item, 20)}, schema.("(a+)+$"))

      assert reason =~ "v[0] could not be matched against the required pattern in the work"

      # 50,000 of them, a megabyte: refused at the first, whatever follows.
      {micros, {:error, _}} =
        :timer.tc(fn ->
          BeamMCP.Schema.validate(%{"v" => List.duplicate(item, 50_000)}, schema.("(a+)+$"))
        end)

      assert micros < 2_000_000

      # Ordinary patterns on short strings are answered as they always were.
      for {pattern, good, bad} <- [
            {"^[a-z0-9_-]{3,64}$", "a-name_1", "A name"},
            {"^\\d{4}-\\d{2}-\\d{2}$", "2026-12-02", "2026-12-2"},
            {"error|warn|info", String.duplicate("x", 250) <> "warn", String.duplicate("x", 256)},
            {"^(a|b|c)+$", String.duplicate("abc", 85), String.duplicate("abc", 85) <> "d"},
            {"^(\\w+) \\1$", "word word", "word ward"},
            {"(?<=a)b", "xxab", "xxbb"},
            {"", "", nil}
          ] do
        assert BeamMCP.Schema.validate(%{"v" => [good]}, schema.(pattern)) == :ok, pattern

        if bad do
          assert {:error, refused} = BeamMCP.Schema.validate(%{"v" => [bad]}, schema.(pattern))
          assert refused =~ "does not match the required pattern", pattern
        end
      end
    end

    # The work a process is charged for is the library's steps and its counted loops. Some
    # constructs loop inside one step uncounted: `\X` reads a whole run of combining marks,
    # a back-reference compares a whole capture. `\X[0-9]` against a letter and 200,000 marks
    # spent a few thousand reductions and tens of seconds. So a call has a second bound, on
    # time: a second, two microseconds for each byte of the strings its patterns read, and
    # eight for each check.
    @tag timeout: 120_000
    test "a pattern whose work is not counted is stopped by the clock" do
      # Work the allowance does not see, in strings short enough to be stopped: a cluster
      # read again from every mark. One such string takes about a second; sixty in one call
      # share the call's clock, where without it they took a minute.
      {pattern, string} = {"(?:\\X|\\p{M})*!!", "a" <> String.duplicate("\u0301", 8_000) <> "!7"}

      many = %{
        "type" => "object",
        "properties" => %{
          "v" => %{"type" => "array", "items" => %{"type" => "string", "pattern" => pattern}}
        }
      }

      strings = List.duplicate(string, 60)
      {micros, answer} = :timer.tc(fn -> pcre(%{"v" => strings}, many) end)

      assert {:error, reason} = answer
      assert reason =~ "could not be matched against the required pattern in the work"
      assert micros < 5_000_000, "took #{div(micros, 1000)} ms"
    end

    # A check of a short string is 2.3 microseconds, most of it the process the match runs
    # in, and a body of 1 MiB can hold 349,525 empty strings: 0.8 s (measured on OTP 28).
    # The clock has eight microseconds for each check, so that a call of many short strings
    # is not refused for their number on a machine that is busy.
    @tag timeout: 120_000
    test "as many short strings as a body can hold are checked and served" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "v" => %{
            "type" => "array",
            "items" => %{"type" => "string", "pattern" => "^[a-z0-9_-]*$"}
          }
        }
      }

      before = Process.list()

      {micros, answer} =
        :timer.tc(fn ->
          BeamMCP.Schema.validate(%{"v" => List.duplicate("", 349_525)}, schema)
        end)

      assert answer == :ok
      assert micros < 4_000_000, "took #{div(micros, 1000)} ms"

      assert {:error, "v[262143] does not match the required pattern"} =
               BeamMCP.Schema.validate(%{"v" => List.duplicate("a", 262_143) ++ ["A"]}, schema)

      Process.sleep(50)
      assert Process.list() -- before == []
      assert Process.info(self(), :messages) == {:messages, []}
    end

    # The clock cannot stop what does not yield. `\X` reads a whole grapheme cluster in one
    # step and a back-reference compares a whole capture, and the VM is charged little for
    # either, so on a long string the match does not yield inside its time slice however
    # long that takes. Measured on the candidate, whose clock was at 3.1 s for a megabyte:
    # `\X[0-9]` against a letter and a megabyte of combining marks held its scheduler for
    # 25.7 s (a timer on that scheduler did not fire, and a kill did not land), and
    # `(?i)(\p{L}*)\1[0-9]` against a megabyte of one letter for 9.1 s, both on PCRE2. So
    # a pattern holding either is not run against a string over 16,384 bytes.
    @tag timeout: 120_000
    test "\\X and a back-reference are not run against a long string" do
      for {pattern, string} <- [
            {"\\X[0-9]", "e" <> String.duplicate("\u0301", 500_000)},
            {"(?i)(\\p{L}*)\\1[0-9]", String.duplicate("\u1100", 340_000) <> "!x"},
            {"(?<q>[\"'])\\k<q>x", String.duplicate("''", 500_000)},
            {"(a*)\\g{1}b", String.duplicate("a", 1_000_000) <> "cb"},
            {"(?P<n>a*)(?P=n)b", String.duplicate("a", 1_000_000) <> "cb"}
          ] do
        schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}

        {micros, answer} =
          :timer.tc(fn -> pcre(%{"s" => string}, schema) end)

        assert {:error, reason} = answer, pattern
        assert reason =~ "could not be matched against the required pattern in the work"
        assert micros < 2_000_000, "#{pattern} took #{div(micros, 1000)} ms"
      end

      # A script run walks all its group matched each time the group closes, and the walk
      # is charged nothing. Anchored, 200,000 letters cost one reduction for every 180,000 ns.
      for group <- ["(*sr:", "(*script_run:", "(*asr:", "(*atomic_script_run:"] do
        pattern = "^" <> group <> "\\p{L}*)!!"
        schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}
        string = String.duplicate("a", 200_000) <> "!x"

        {micros, answer} =
          :timer.tc(fn -> pcre(%{"s" => string}, schema) end)

        assert {:error, reason} = answer, pattern
        assert reason =~ "could not be matched against the required pattern in the work"
        assert micros < 2_000_000, "#{pattern} took #{div(micros, 1000)} ms"
      end

      # What they are for still works: clusters counted, and a quote closed by its like,
      # in strings of ordinary length, to the limit exactly.
      named = %{"type" => "object", "properties" => %{"s" => %{"pattern" => "^\\X{1,50}$"}}}
      assert :ok = pcre(%{"s" => String.duplicate("e\u0301", 50)}, named)

      assert {:error, _} =
               pcre(%{"s" => String.duplicate("e\u0301", 51)}, named)

      quoted = %{
        "type" => "object",
        "properties" => %{"s" => %{"pattern" => "^([\"'])[^\"']*\\1$"}}
      }

      at_limit = "'" <> String.duplicate("q", 16_382) <> "'"
      assert byte_size(at_limit) == 16_384
      assert :ok = pcre(%{"s" => at_limit}, quoted)
      assert {:error, "s does not match" <> _} = pcre(%{"s" => "'q\""}, quoted)

      assert {:error, "s could not be matched" <> _} =
               pcre(%{"s" => "'q" <> at_limit}, quoted)

      # The characters are looked for anywhere in the pattern, which errs one way only: an
      # escaped backslash before the letter, a class or a quotation holding the characters
      # counts, and a long string is refused for a pattern it could have been run against.
      # (A cut that followed the pattern to tell these apart read some spellings another
      # way than the library, and ran 20,000 bytes against a back-reference it had not seen.)
      string = String.duplicate("X", 100_000)

      for {pattern, anywhere?} <- [
            {"^\\\\X+$", true},
            {"^[\\\\X]+$", true},
            {"^\\Q\\X\\1(*sr:\\E+$", true},
            {"^[X\\1]+$", true},
            {"^[(*sr:X]+$", true},
            {"^X+$", false},
            {"^(?:\\(\\*sr:|X)++$", false}
          ] do
        refused? = anywhere?
        plain = %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}
        answer = pcre(%{"s" => string}, plain)
        assert match?({:error, "s could not be matched" <> _}, answer) == refused?, pattern
      end
    end

    # A group that repeats keeps a frame for each repetition until the match ends, so that
    # it can come back to it: a megabyte of one letter against `^(?:a|b)*c` held 545 MB on
    # OTP 28, 592 MB on OTP 29 and 789 MB on OTP 27 for one request (resident, measured), in 1.0.1 as in the
    # first cuts of 1.0.2: neither the steps nor the reductions count memory. The library's
    # depth limit does, and a check is refused past 65,536 frames deep.
    @tag timeout: 120_000
    test "a pattern check holds a bounded number of frames, whatever the string" do
      schema = fn pattern ->
        %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}
      end

      held = fn pattern, string ->
        :erlang.garbage_collect()
        base = :erlang.memory(:total)
        parent = self()

        sampler =
          spawn_link(fn ->
            sample = fn sample, most ->
              receive do
                :stop -> send(parent, {:most, most})
              after
                1 -> sample.(sample, max(most, :erlang.memory(:total)))
              end
            end

            sample.(sample, base)
          end)

        answer = pcre(%{"s" => string}, schema.(pattern))
        send(sampler, :stop)
        assert_receive {:most, most}
        {answer, most - base}
      end

      letters = String.duplicate("a", 1_000_000)

      for pattern <- ["^(?:a|b)*c", "^(a|b)*$", "(?:a|b)*[cd]", "^(?:a|b)*(*COMMIT)c"] do
        {answer, grew} = held.(pattern, letters)
        assert grew < 100_000_000, "#{pattern} held #{div(grew, 1_048_576)} MB"
        assert {:error, reason} = answer, pattern

        assert reason ==
                 "s could not be matched against the required pattern in the memory a check may hold"
      end

      # What does not keep a frame for each repetition is served at any length: a class,
      # and a group that gives nothing back.
      assert {:ok, _} = {elem(held.("^[ab]*$", letters), 0), :class}
      assert {:ok, _} = {elem(held.("^(?:a|b)*+$", letters), 0), :possessive}

      # And a repeated group is served to the limit: two frames a letter here.
      assert :ok =
               pcre(
                 %{"s" => String.duplicate("a", 32_000)},
                 schema.("^(?:a|b)*$")
               )

      assert {:error, "s could not be matched" <> _} =
               pcre(
                 %{"s" => String.duplicate("a", 33_000)},
                 schema.("^(?:a|b)*$")
               )
    end

    # The runtime's regular expression library can end the process it runs in, past any
    # `try`: a match that gave its time slice back and then met the library's heap limit
    # (a pattern may name one, `(*LIMIT_HEAP=1)`) or a recursion that came back to where it
    # began (`(?R)`, `(?1)`) is raised as `internal_error`, which the runtime gives to no
    # handler (read in the runtime's source; the same match that did not give its slice back
    # is answered "no match"). 1.0.1 ran the match in the caller, and the first cuts of 1.0.2
    # in a process linked to it: 200,000 letters ended the caller, and so did the thirty-first
    # string of 250 bytes (measured). A match now runs in a process the caller only watches.
    @tag timeout: 120_000
    test "a pattern check the runtime ends is a refusal, and the caller goes on" do
      schema = fn pattern ->
        %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}
      end

      looks = String.duplicate("(?=[ab]*+$)", 30)

      patterns =
        Enum.filter(
          [
            "(*LIMIT_HEAP=1)^(?:a|b)*c",
            "^(?:b|(?R))$",
            "(?:(?:a|b)*(?:a|b)*c|(?R))",
            "(" <> looks <> "x|(?1))",
            "(?<n>" <> looks <> "x|(?&n))"
          ],
          &match?({:ok, _}, Regex.compile(&1, "u"))
        )

      # All five compile on PCRE2 (OTP 28 on). OTP 27's PCRE 8 refused each of them.
      assert length(patterns) == 5

      parent = self()

      capture_log(fn ->
        {pid, ref} =
          spawn_monitor(fn ->
            for pattern <- patterns, n <- [250, 200_000] do
              # Three hundred calls each: whether a short match gives its time slice back
              # depends on how much of the slice was left when it began.
              for i <- 1..if(n == 250, do: 300, else: 3) do
                _ = Enum.reduce(1..rem(i * 37, 3_900), 0, &(&1 + &2))

                answer =
                  pcre(%{"s" => String.duplicate("a", n)}, schema.(pattern))

                send(parent, {:answer, pattern, n, answer})
              end
            end

            send(parent, :went_on)
          end)

        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 100_000
        assert reason == :normal
      end)

      assert_received :went_on

      answers =
        Stream.repeatedly(fn ->
          receive do
            {:answer, pattern, n, answer} -> {pattern, n, answer}
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(& &1)

      assert length(answers) == length(patterns) * 303

      for {pattern, n, answer} <- answers do
        assert {:error, "s " <> said} = answer, "#{pattern} on #{n} bytes: #{inspect(answer)}"
        assert said =~ "the required pattern"
      end

      assert Process.info(self(), :messages) == {:messages, []}
    end

    # The same bounds under the default reading, which hands the library the pattern as
    # ECMA-262 reads it, written out (BeamMCP.Schema.ECMA): every bound reads what the library
    # is given, so a written-out pattern is one try, an allowance and a clock like any other.
    test "under the default reading, a long string is answered as the written-out pattern answers" do
      filler = String.duplicate("xy ", 200)

      patterns = [
        "foo",
        "^foo",
        "foo$",
        "(?<=xy )foo",
        "(?<!xy )foo",
        "\\bfoo\\b",
        "(fo)o\\1",
        "\\1(fo)o",
        "foo|bar",
        "^(?:xy )+$",
        "é{2}",
        "[^\\n]foo",
        "xy.foo",
        "xy\\sfoo",
        "[\\s\\S]foo",
        "[^]foo",
        "\\u0066oo",
        "^[0-9(*)+-]+$",
        "\\(*x",
        "^\\(?0[0-9]+\\)?$"
      ]

      strings = [
        filler,
        filler <> "foo",
        "foo" <> filler,
        filler <> "\nfoo\n" <> filler,
        filler <> "xy\u00A0foo",
        filler <> "xy\u2028foo",
        filler <> "foofo",
        filler <> "éé",
        "",
        "foo",
        "xy foo",
        "xy\nfoo",
        "foofo",
        "éé",
        "((x",
        "(0123)",
        "+1(555)*12"
      ]

      for pattern <- patterns, string <- strings do
        schema = %{
          "type" => "object",
          "properties" => %{"s" => %{"type" => "string", "pattern" => pattern}}
        }

        {:ok, source} = ECMA.translate(pattern)
        plain = Regex.match?(Regex.compile!(source, [:unicode, :dollar_endonly]), string)
        checked = BeamMCP.Schema.validate(%{"s" => string}, schema) == :ok

        assert checked == plain,
               "#{inspect(pattern)} on #{byte_size(string)} bytes: the pattern says #{plain}"
      end
    end

    test "under the default reading, the allowance is far above what a pattern that reads the string once spends" do
      mib = 1_048_576

      for {pattern, string, answer} <- [
            {"^[A-Za-z0-9_.-]+$", String.duplicate("a", mib), :ok},
            {"^[A-Za-z0-9_.-]+$", String.duplicate("a", mib - 1) <> "!", :refused},
            {"^\\S+$", String.duplicate("a", mib), :ok},
            {"^.+$", String.duplicate("é", div(mib, 2)), :ok},
            {"foo", String.duplicate("a", mib) <> "foo", :ok},
            {"(?:alpha|beta|gamma|delta|epsilon|zeta|eta|theta)$",
             String.duplicate("b", mib) <> "eta", :ok},
            {"^[A-Za-z0-9+/]*={0,2}$", String.duplicate("QUJD", div(mib, 4)), :ok},
            {"^[\\u00E0-\\u00FF]+$", String.duplicate("é", div(mib, 2)), :ok},
            {"[0-9]+[a-z]", String.duplicate("7", 200) <> "a", :ok},
            {"[0-9]+[a-z]", String.duplicate("7", 200), :refused}
          ] do
        schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}
        result = BeamMCP.Schema.validate(%{"s" => string}, schema)

        case answer do
          :ok -> assert result == :ok, pattern
          :refused -> assert result == {:error, "s does not match the required pattern"}, pattern
        end
      end
    end

    # A back-reference is ECMA-262's, and is written out as one the library charges too
    # little for (`(?(1)\g{1}|)`): the 16,384-byte rule holds it as it holds 1.0.2's.
    test "under the default reading, a back-reference is not run against a long string" do
      for {pattern, string} <- [
            {"(a*)\\1b", String.duplicate("a", 1_000_000) <> "cb"},
            {"(?<q>[\"'])\\k<q>x", String.duplicate("''", 500_000)}
          ] do
        schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}

        {micros, answer} =
          :timer.tc(fn -> BeamMCP.Schema.validate(%{"s" => string}, schema) end)

        assert {:error, reason} = answer, pattern
        assert reason =~ "could not be matched against the required pattern in the work"
        assert micros < 2_000_000, "#{pattern} took #{div(micros, 1000)} ms"
      end

      quoted = %{
        "type" => "object",
        "properties" => %{"s" => %{"pattern" => "^([\"'])[^\"']*\\1$"}}
      }

      at_limit = "'" <> String.duplicate("q", 16_382) <> "'"
      assert :ok = BeamMCP.Schema.validate(%{"s" => at_limit}, quoted)
      assert {:error, "s does not match" <> _} = BeamMCP.Schema.validate(%{"s" => "'q\""}, quoted)

      assert {:error, "s could not be matched" <> _} =
               BeamMCP.Schema.validate(%{"s" => "'q" <> at_limit}, quoted)

      # A literal backslash is written out as a code point, so `\\1` (a backslash, then
      # a digit) is no back-reference here, and a long string is run against it.
      plain = %{"type" => "object", "properties" => %{"s" => %{"pattern" => "^[\\\\1X]+$"}}}
      assert :ok = BeamMCP.Schema.validate(%{"s" => String.duplicate("X", 100_000)}, plain)
    end

    @tag timeout: 120_000
    test "under the default reading, a pattern check holds a bounded number of frames" do
      schema = fn pattern ->
        %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}
      end

      letters = String.duplicate("a", 1_000_000)

      for pattern <- ["^(?:a|b)*c", "^(a|b)*$", "(?:a|b)*[cd]", "^(?:a|\\s)*$"] do
        assert {:error, reason} = BeamMCP.Schema.validate(%{"s" => letters}, schema.(pattern))

        assert reason ==
                 "s could not be matched against the required pattern in the memory a check may hold",
               pattern
      end

      # ECMA-262 has no possessive group; a class keeps no frame for each repetition.
      assert :ok = BeamMCP.Schema.validate(%{"s" => letters}, schema.("^[ab]*$"))
      assert :ok = BeamMCP.Schema.validate(%{"s" => letters}, schema.("^[a\\s]*$"))

      assert :ok =
               BeamMCP.Schema.validate(
                 %{"s" => String.duplicate("a", 32_000)},
                 schema.("^(?:a|b)*$")
               )
    end

    # What the runtime can end a match for (a heap limit the pattern names, a recursion) is
    # not ECMA-262, and the default refuses it at startup: no check of the default reading
    # can be ended by the runtime, nor leave the runtime's log line.
    test "under the default reading, a pattern the runtime could end is refused at startup, by name" do
      looks = String.duplicate("(?=[ab]*+$)", 30)

      for {pattern, named} <- [
            {"(*LIMIT_HEAP=1)^(?:a|b)*c", "a verb or option `(*...)`"},
            {"^(?:b|(?R))$", "a recursion or subroutine call"},
            {"(?:(?:a|b)*(?:a|b)*c|(?R))", "a recursion or subroutine call"},
            {"(" <> looks <> "x|(?1))", "a possessive quantifier"},
            {"(?<n>x|(?&n))", "a recursion or subroutine call"}
          ] do
        schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => pattern}}}
        assert {:error, reason} = BeamMCP.Schema.check_schema(schema)
        assert reason =~ "the schema, property s: pattern is not read as ECMA-262 reads it: "
        assert reason =~ named, reason
        assert {:error, ^reason} = BeamMCP.Schema.validate(%{"s" => "a"}, schema)
      end
    end

    # Each long check looked through the caller's whole mailbox, twice: a thousand strings
    # against 150,000 messages waiting was 150 million messages looked at. The answer now
    # comes as the end of a process the caller watches, to a reference made for the check,
    # which the runtime finds without looking at what was there before it.
    @tag timeout: 120_000
    test "a pattern check does not read the caller's mailbox" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "v" => %{"type" => "array", "items" => %{"type" => "string", "pattern" => "^x+$"}}
        }
      }

      args = %{"v" => List.duplicate(String.duplicate("x", 300), 1_000)}

      timed = fn queued ->
        parent = self()

        spawn_link(fn ->
          Enum.each(1..queued//1, &send(self(), {:queued, &1}))
          send(parent, {:timed, :timer.tc(fn -> BeamMCP.Schema.validate(args, schema) end)})
        end)

        assert_receive {:timed, result}, 100_000
        result
      end

      {empty, :ok} = timed.(0)
      {full, :ok} = timed.(150_000)
      assert full < 3 * empty + 200_000, "#{full} us with a full mailbox, #{empty} us with none"
    end

    # A check stopped over its allowance was killed, and the kill is not at once: its answer
    # could still be sent, and stayed with the caller. Nothing is sent to the caller now:
    # the one message it gets is that the process it watches has ended, and it takes it.
    test "a check that is stopped leaves no answer behind" do
      schema = %{"type" => "object", "properties" => %{"s" => %{"pattern" => "[0-9]+[a-z]"}}}

      for _pass <- 1..3, length <- 1_100..4_300//40 do
        BeamMCP.Schema.validate(%{"s" => String.duplicate("7", length)}, schema)
      end

      Process.sleep(50)
      assert Process.info(self(), :messages) == {:messages, []}
    end

    # The largest float is 2^1024 - 2^971. An integer half a step above it or more, and under
    # 2^1024, was multiplied by 1.0 to find its form, which raises: the call was answered
    # -32603 and logged as a host fault, for a number a client chose.
    test "an integer past the largest float is compared, not multiplied" do
      top = Integer.pow(2, 1_024) - Integer.pow(2, 971)
      half = Integer.pow(2, 970)
      schema = %{"type" => "object", "properties" => %{"n" => %{"enum" => [1, top]}}}

      for n <- [
            Integer.pow(2, 1_024) - 1,
            top + half,
            top + half - 1,
            top + 1,
            -(top + 1),
            -(top + half),
            Integer.pow(2, 1_024)
          ] do
        assert {:error, reason} = BeamMCP.Schema.validate(%{"n" => n}, schema)
        assert reason =~ "must be one of"
      end

      assert BeamMCP.Schema.validate(%{"n" => top}, schema) == :ok
      assert BeamMCP.Schema.validate(%{"n" => top * 1.0}, schema) == :ok

      unique = %{
        "type" => "object",
        "properties" => %{"v" => %{"type" => "array", "uniqueItems" => true}}
      }

      assert BeamMCP.Schema.validate(%{"v" => [top + 1, top + 2]}, unique) == :ok
      assert {:error, _} = BeamMCP.Schema.validate(%{"v" => [top + 1, top + 1]}, unique)
    end

    # The comparable form of a number made every whole float an integer, and a float near
    # 1.0e308 is an integer of 1,024 bits: an array of them became a form about 19 times the
    # body. A number a float holds exactly now has the float as its form, eight bytes, and
    # equality is what it was.
    test "a large number's comparable form is no larger than the number" do
      text = "1.0e308"
      body = ~s({"v":[) <> String.duplicate(text <> ",", 129_999) <> text <> "]}"
      {:ok, args} = BeamMCP.JSON.decode(body)
      schema = %{"type" => "object", "properties" => %{"v" => %{"enum" => [0]}}}
      limit = div(67 * :erts_debug.flat_size(args), 10)

      {pid, ref} =
        spawn_monitor(fn ->
          receive do
            value ->
              Process.flag(:fullsweep_after, 0)
              :erlang.garbage_collect()
              Process.flag(:max_heap_size, %{size: limit, kill: true, error_logger: false})
              exit({:answered, BeamMCP.Schema.validate(value, schema)})
          end
        end)

      send(pid, args)
      assert_receive {:DOWN, ^ref, :process, ^pid, {:answered, {:error, _}}}, 30_000
    end

    test "numbers compare as JSON's do at every size: by value, whichever way they are written" do
      admits? = fn allowed, value ->
        schema = %{"type" => "object", "properties" => %{"n" => %{"enum" => [allowed]}}}
        BeamMCP.Schema.validate(%{"n" => value}, schema) == :ok
      end

      two_70 = Integer.pow(2, 70)
      two_53 = Integer.pow(2, 53)
      # 2^70 is a float exactly (1.180591620717411303424e21).
      two_70_float = two_70 * 1.0

      assert admits?.(1, 1.0)
      assert admits?.(1.0, 1)
      assert admits?.(0, -0.0)
      assert admits?.(two_70, two_70_float)
      assert admits?.(two_70_float, two_70)
      assert admits?.(1.0e308, 1.0e308)
      assert admits?.(two_53, 9_007_199_254_740_992.0)
      assert admits?.(two_53 - 1, 9_007_199_254_740_991.0)
      # An integer no float holds is equal to no float, and to itself.
      refute admits?.(two_53 + 1, 9_007_199_254_740_992.0)
      assert admits?.(two_53 + 1, two_53 + 1)
      refute admits?.(two_70 + 1, two_70_float)
      # An integer past the largest float is itself.
      huge = Integer.pow(10, 400)
      assert admits?.(huge, huge)
      refute admits?.(huge, 1.0e308)

      unique = %{"type" => "object", "properties" => %{"v" => %{"uniqueItems" => true}}}

      assert {:error, _} =
               BeamMCP.Schema.validate(%{"v" => [two_70, two_70_float]}, unique)

      assert BeamMCP.Schema.validate(%{"v" => [two_70, two_70 + 1]}, unique) == :ok
    end
  end

  describe "stdio: standard output carries protocol messages only" do
    # The device is opened as latin1 so the transport reads the input's raw bytes, byte for
    # byte, as it reads a real pipe (the file is UTF-8 throughout; this is the device's mode,
    # not the text's).
    defp drive(input, opts) do
      {:ok, device} = StringIO.open(input, encoding: :latin1)
      original = Process.group_leader()
      Process.group_leader(self(), device)

      stderr =
        try do
          capture_io(:stderr, fn -> Stdio.run(opts) end)
        after
          Process.group_leader(self(), original)
        end

      {:ok, {_input, stdout}} = StringIO.close(device)
      {stdout, stderr}
    end

    defp lines(stdout), do: stdout |> String.split("\n", trim: true)

    test "a fault's report goes to standard error, and every stdout line is a JSON-RPC message" do
      input =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "t", "arguments" => %{}}
        }) <>
          "\n" <>
          ~s({"jsonrpc":"2.0","id":2,"method":"ping"}\n)

      {stdout, stderr} =
        drive(input, catalog: Catalog, dispatch: fn _, _, _ -> raise "HOSTFAULT" end)

      assert Enum.all?(lines(stdout), &match?({:ok, %{"jsonrpc" => "2.0"}}, Jason.decode(&1)))

      assert [%{"id" => 1, "error" => %{"code" => -32_603}}, %{"id" => 2}] =
               Enum.map(lines(stdout), &Jason.decode!/1)

      assert stderr =~ "HOSTFAULT"
    end

    test "a response the encoder refuses is answered -32603 with its id, and the loop goes on" do
      input =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 7,
          "method" => "tools/call",
          "params" => %{"name" => "t", "arguments" => %{}}
        }) <>
          "\n" <>
          ~s({"jsonrpc":"2.0","id":8,"method":"ping"}\n)

      {stdout, stderr} =
        drive(input,
          catalog: Catalog,
          dispatch: fn _, _, _ -> {:error, "HOSTSECRET" <> <<0xFF, 0xFE>>} end
        )

      assert [%{"id" => 7, "error" => %{"code" => -32_603}}, %{"id" => 8, "result" => %{}}] =
               Enum.map(lines(stdout), &Jason.decode!/1)

      # The report names the exception, not the bytes the encoder refused: they are the host's.
      assert stderr =~ "Jason.EncodeError"
      refute stderr =~ "HOSTSECRET"
      refute stderr =~ "72, 79, 83, 84"
    end
  end

  describe "a client-facing -32603 names the contract, never the host's term" do
    defp read(uri) do
      {_state, response} =
        Server.handle_message(state(), %{
          "jsonrpc" => "2.0",
          "id" => 3,
          "method" => "resources/read",
          "params" => %{"uri" => uri, "_meta" => @meta}
        })

      response
    end

    test "a reader answering an off-contract shape" do
      message = get_in(read("r://odd"), ["error", "message"])
      assert message =~ "read_resource/1"
      refute message =~ "HOSTSECRET"
      refute message =~ inspect(Catalog)
    end

    test "a reader returning an item without a uri" do
      message = get_in(read("r://baditem"), ["error", "message"])
      assert message =~ "read_resource/1"
      refute message =~ "ITEMSECRET"
    end
  end

  describe "the pagination cursor is read by the wire's one JSON reader" do
    test "a cursor that repeats a key is malformed, as a body that does is refused" do
      json = ~s({"v":1,"k":"resources","a":"x","a":"y"})

      assert {:error, :malformed} =
               Cursor.decode(:resources, Base.url_encode64(json, padding: false))
    end

    test "a cursor nested past the bound is malformed" do
      json = String.duplicate("[", 65) <> String.duplicate("]", 65)

      assert {:error, :malformed} =
               Cursor.decode(:resources, Base.url_encode64(json, padding: false))
    end
  end

  describe "the HTTP transport logs arities, never a hook's arguments" do
    defmodule Hooks do
      def authorize(%{method: "GET"}), do: :ok
    end

    test "a hook that raises function_clause: the Authorization header and the body stay out of the log" do
      opts =
        HTTP.init(
          catalog: Catalog,
          dispatch: fn _, a, _ -> {:ok, a} end,
          authorize: &Hooks.authorize/1,
          allowed_origins: :any
        )

      body = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "ping",
        "params" => %{"_meta" => @meta, "marker" => "BODYMARKER"}
      }

      log =
        capture_log(fn ->
          conn =
            conn(:post, "/mcp", Jason.encode!(body))
            |> put_req_header("content-type", "application/json")
            |> put_req_header("authorization", "Bearer TOKENMARKER")
            |> put_req_header("mcp-protocol-version", "2026-07-28")
            |> put_req_header("mcp-method", "ping")
            |> HTTP.call(opts)

          assert conn.status == 500
        end)

      assert log =~ "FunctionClauseError"
      refute log =~ "TOKENMARKER"
      refute log =~ "BODYMARKER"
    end
  end

  describe "a method or tool name that is not a string is refused by name" do
    defp handle(message), do: Server.handle_message(state(), message) |> elem(1)

    test "an object method is Invalid Request" do
      assert %{"error" => %{"code" => -32_600}} =
               handle(%{"jsonrpc" => "2.0", "id" => 1, "method" => %{"m" => 1}})
    end

    test "a JSON true, an object or a missing name on tools/call is invalid params" do
      for params <- [%{"name" => true}, %{"name" => %{"x" => 1}}, %{}] do
        response =
          handle(%{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => "tools/call",
            "params" => Map.put(params, "_meta", @meta)
          })

        assert %{"error" => %{"code" => -32_602}} = response, inspect(params)
      end

      assert :not_dispatched = dispatched()
    end

    test "initialize with params that are not an object is answered, not raised on" do
      assert %{"id" => 1} =
               handle(%{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => [1]})
    end
  end

  # What `fun` answers, and how many processes were started under the caller while it ran.
  defp started(fun) do
    :erlang.trace(self(), true, [:procs, :set_on_spawn])
    answer = fun.()
    :erlang.trace(self(), false, [:procs, :set_on_spawn])
    delivered = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^delivered}
    {answer, spawned(0)}
  end

  defp spawned(n) do
    receive do
      {:trace, _pid, :spawned, _parent, _mfa} -> spawned(n + 1)
      {:trace, _pid, _event, _term} -> spawned(n)
      {:trace, _pid, _event, _term, _more} -> spawned(n)
    after
      0 -> n
    end
  end
end
