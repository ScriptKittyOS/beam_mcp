# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.ValueCountTest do
  @moduledoc """
  The values a request carries are counted in the walk that bounds its nesting, before the
  decoder builds anything, and a body past what it may carry is refused at that count. A
  request may carry `BeamMCP.JSON.max_values/0`; a `tools/call` may carry that plus what its
  tool's `inputSchema` admits in its arguments. These tests hold the count exact, the bound
  to the schema as `BeamMCP.Schema.validate/2` reads it, the refusal cheap, and both
  transports and the cursor to it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog
  import Plug.Test
  import Plug.Conn

  alias BeamMCP.Transport.{HTTP, Stdio}

  @cap 1_048_576
  @hdr "mcp-protocol-version"
  @modern "2026-07-28"
  @base 16_384

  # `xs` holds at most 20,000 numbers and nothing else is admitted, so the arguments carry at
  # most 1 + (1 + (1 + 20,000)) = 20,003 values.
  @pair_values 20_003

  defmodule Catalog do
    @behaviour BeamMCP.Catalog
    @impl true
    def capabilities do
      # Raises only when the count asks, so a server built from it still starts.
      if Process.get(:value_count_catalog_raises) && counting?(), do: raise("catalog down")

      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :vector,
            command_class: :observe,
            mode: :read_only,
            description: "Takes a vector of any length.",
            input_schema: %{
              "type" => "object",
              "properties" => %{"v" => %{"type" => "array", "items" => %{"type" => "number"}}}
            }
          },
          %BeamMCP.ToolSpec{
            name: :pair,
            command_class: :observe,
            mode: :read_only,
            description: "Takes at most 20,000 numbers.",
            input_schema: %{
              "type" => "object",
              "properties" => %{
                "xs" => %{
                  "type" => "array",
                  "items" => %{"type" => "number"},
                  "maxItems" => 20_000
                }
              },
              "additionalProperties" => false
            }
          }
        ],
        resources: [],
        prompts: []
      }
    end

    defp counting? do
      {:current_stacktrace, frames} = Process.info(self(), :current_stacktrace)
      Enum.any?(frames, &match?({BeamMCP.Catalog, :max_values, _, _}, &1))
    end
  end

  test "the base is 16,384 values" do
    assert BeamMCP.JSON.max_values() == @base
  end

  describe "the count" do
    property "is the decoded value's: each value one, each key one, for any JSON" do
      check all(value <- json_value()) do
        body = Jason.encode!(value)
        n = values(value)
        assert {:ok, _} = BeamMCP.JSON.decode(body, n)
        assert {:error, {:value_count, ^n, max, nil}} = BeamMCP.JSON.decode(body, n - 1)
        assert max == n - 1
      end
    end

    test "is the same with white space, escapes, exponents and literals in the body" do
      body = ~s( [ {"a\\"b" : -1.5e+3 , "c":[true,false,null,"x\\\\"]} , 0.0E-1 ] )
      # [ {  "a\"b" -1.5e+3  "c" [ true false null "x\\" ]  } 0.0E-1 ]
      assert {:ok, _} = BeamMCP.JSON.decode(body, 11)
      assert {:error, {:value_count, 11, 10, nil}} = BeamMCP.JSON.decode(body, 10)
    end

    test "of 16,384 or fewer never asks what the body is" do
      at = "[" <> Enum.join(List.duplicate("0", @base - 1), ",") <> "]"
      over = "[" <> Enum.join(List.duplicate("0", @base), ",") <> "]"
      ask = fn survey -> send(self(), {:asked, survey}) && 0 end

      assert {:ok, _} = BeamMCP.JSON.decode(at, ask)
      refute_received {:asked, _}

      assert {:error, {:value_count, 16_385, 0, nil}} = BeamMCP.JSON.decode(over, ask)
      assert_received {:asked, %{id: nil, method: nil, name: nil}}
    end

    test "asks with the id, the method and params.name, each only when named once with its type" do
      junk = Enum.join(List.duplicate("0", @base), ",")
      ask = fn survey -> send(self(), {:asked, survey}) && 0 end

      cases = [
        {~s({"id":"a","method":"tools/call","params":{"name":"pair","j":[#{junk}]}}),
         %{id: "a", method: "tools/call", name: "pair"}},
        {~s({"id":7,"id":8,"method":"tools/call","params":{"name":"pair","j":[#{junk}]}}),
         %{id: nil, method: "tools/call", name: "pair"}},
        {~s({"id":7,"method":"tools/call","method":"ping","params":{"name":"pair","j":[#{junk}]}}),
         %{id: 7, method: nil, name: "pair"}},
        {~s({"id":true,"method":1,"params":{"name":["pair"],"j":[#{junk}]}}),
         %{id: nil, method: nil, name: nil}},
        {~s({"id":7,"method":"tools/call","name":"pair","params":{"j":[#{junk}],"x":{"name":"pair"}}}),
         %{id: 7, method: "tools/call", name: nil}},
        {~s({"id":"\\u0061","method":"tools\\/call","params":{"name":"p\\u0061ir","j":[#{junk}]}}),
         %{id: "a", method: "tools/call", name: "pair"}}
      ]

      for {body, survey} <- cases do
        assert {:error, {:value_count, _, 0, id}} = BeamMCP.JSON.decode(body, ask)
        assert_received {:asked, ^survey}
        assert id == survey.id
      end
    end

    test "a body that is not JSON is answered as not JSON, whatever its count" do
      junk = Enum.join(List.duplicate("0", @base), ",")

      assert {:error, {:invalid_json, _}} =
               BeamMCP.JSON.decode("[" <> junk <> ",]", fn _ -> 0 end)
    end

    test "a budget that answers neither a count nor :infinity is handed back with the id" do
      junk = Enum.join(List.duplicate("0", @base), ",")
      body = ~s({"id":3,"method":"ping","params":{"j":[#{junk}]}})

      assert {:error, {:budget, {:fault, :x}, 3}} =
               BeamMCP.JSON.decode(body, fn _ -> {:fault, :x} end)
    end
  end

  describe "the cost of a refusal" do
    test "is the walk and the survey, not the decode: a body at the cap refused in 8 MiB" do
      # 262,143 one-byte strings: the shape whose decode needs the most heap (48 MiB measured).
      count = div(@cap - 2, 4)
      body = "[" <> (~s("a") |> List.duplicate(count) |> Enum.join(",")) <> "]"

      assert answered_within?(fn -> BeamMCP.JSON.decode(body, fn _ -> @base end) end, 8)
      refute answered_within?(fn -> BeamMCP.JSON.decode(body) end, 8)
    end
  end

  describe "a tool's bound" do
    test "is read from its schema as validate/2 reads it" do
      n = %{"type" => "number"}

      table = [
        {%{"type" => "object"}, :infinity},
        {%{}, :infinity},
        {%{"type" => "string"}, 1},
        {%{"type" => ["string", "null"]}, 1},
        {%{"type" => "array", "items" => n}, :infinity},
        {%{"type" => "array", "maxItems" => 3}, :infinity},
        {%{"type" => "array", "maxItems" => 0}, 1},
        {%{"type" => "array", "items" => n, "maxItems" => 3}, 4},
        {%{"type" => ["array", "string"], "items" => n, "maxItems" => 3}, 4},
        {%{
           "type" => "object",
           "properties" => %{"a" => n, "b" => n},
           "additionalProperties" => false
         }, 5},
        {%{"type" => "object", "properties" => %{"a" => n}, "maxProperties" => 2}, :infinity},
        {%{
           "type" => "object",
           "properties" => %{"a" => n},
           "additionalProperties" => n,
           "maxProperties" => 2
         }, 5},
        {%{"type" => "object", "additionalProperties" => false}, 1},
        {%{"type" => "object", "maxProperties" => 0}, 1},
        {%{
           "type" => "array",
           "items" => %{"type" => "array", "items" => n, "maxItems" => 2},
           "maxItems" => 2
         }, 7},
        # The keywords of a kind the type does not allow bound nothing: a string is one value.
        {%{"type" => "string", "maxItems" => 0}, 1},
        # With no type every kind is allowed, so an array's bound alone is not the answer.
        {%{"items" => n, "maxItems" => 3}, :infinity},
        {%{"const" => %{"a" => [1, 2]}}, 5},
        {%{"type" => "object", "enum" => [%{}, %{"a" => 1}]}, 3},
        {%{"type" => "array", "items" => n, "maxItems" => 9, "enum" => [[1]]}, 2},
        {%{"type" => "array", "items" => n, "maxItems" => 1, "enum" => [[1, 2, 3]]}, 2},
        {%{"enum" => []}, 0},
        # Malformed keywords bound nothing here; validate/2 refuses the schema itself.
        {%{"type" => "array", "items" => n, "maxItems" => -1}, :infinity},
        {%{"type" => "object", "properties" => [], "additionalProperties" => false}, :infinity},
        {:not_a_schema, :infinity}
      ]

      for {schema, expected} <- table do
        assert BeamMCP.Schema.max_values(schema) == expected, inspect(schema)
      end
    end

    property "never refuses a value its schema admits" do
      check all(
              {schema, value} <- schema_and_instance(),
              max_runs: 300
            ) do
        root = %{"type" => "object", "properties" => %{"v" => schema}, "required" => ["v"]}
        assert :ok = BeamMCP.Schema.validate(%{"v" => value}, root), inspect({schema, value})

        case BeamMCP.Schema.max_values(schema) do
          :infinity -> :ok
          max -> assert values(value) <= max, inspect({schema, value, max})
        end
      end
    end

    test "is the base plus the schema's for a tools/call, the base for anything else" do
      assert BeamMCP.Catalog.max_values(Catalog, %{method: "tools/call", name: "pair", id: 1}) ==
               @base + @pair_values

      assert BeamMCP.Catalog.max_values(Catalog, %{method: "tools/call", name: "vector", id: 1}) ==
               :infinity

      for survey <- [
            %{method: "tools/call", name: "nope", id: 1},
            %{method: "tools/call", name: nil, id: 1},
            %{method: "ping", name: "pair", id: 1},
            %{method: nil, name: nil, id: nil}
          ] do
        assert BeamMCP.Catalog.max_values(Catalog, survey) == @base, inspect(survey)
      end

      assert BeamMCP.Catalog.max_values(nil, %{method: "tools/call", name: "pair", id: 1}) ==
               @base
    end
  end

  describe "over HTTP" do
    test "a 1 MiB vector of floats goes to a tool whose schema bounds nothing" do
      count = div(@cap - 400, 4)
      floats = "0.5" |> List.duplicate(count) |> Enum.join(",")
      conn = post(call("vector", ~s({"v":[#{floats}]}), 1), "tools/call", "vector")
      assert conn.status == 200, conn.resp_body
      assert count > 250_000
    end

    test "a tool's bound admits what its schema does, and the request past it is refused with its id" do
      at = Enum.join(List.duplicate("1", 20_000), ",")
      assert post(call("pair", ~s({"xs":[#{at}]}), 1), "tools/call", "pair").status == 200

      over = Enum.join(List.duplicate("1", 40_000), ",")
      conn = post(call("pair", ~s({"xs":[#{over}]}), "r-9"), "tools/call", "pair")
      assert conn.status == 400

      assert %{"id" => "r-9", "error" => %{"code" => -32_600, "message" => message}} =
               Jason.decode!(conn.resp_body)

      assert message =~
               ~r/^Request body carries \d+ values, past the #{@base + @pair_values} it may$/
    end

    test "a method that takes no large argument, and a tool the catalog does not list, may carry the base" do
      junk = Enum.join(List.duplicate("0", @base), ",")

      ping =
        ~s({"jsonrpc":"2.0","id":4,"method":"ping","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"#{@modern}","io.modelcontextprotocol/clientCapabilities":{}},"j":[#{junk}]}})

      conn = post(ping, "ping", nil)
      assert conn.status == 400
      assert %{"id" => 4, "error" => %{"message" => message}} = Jason.decode!(conn.resp_body)
      assert message =~ "past the #{@base} it may"

      conn = post(call("nope", ~s({"j":[#{junk}]}), 5), "tools/call", "nope")
      assert conn.status == 400
      assert %{"id" => 5, "error" => %{"code" => -32_600}} = Jason.decode!(conn.resp_body)
    end

    test "a catalog that raises while the count is asked is a host fault: 500, -32603, the id" do
      over = Enum.join(List.duplicate("1", 40_000), ",")
      Process.put(:value_count_catalog_raises, true)

      log =
        capture_log(fn ->
          conn = post(call("pair", ~s({"xs":[#{over}]}), 6), "tools/call", "pair")
          send(self(), {:conn, conn})
        end)

      Process.delete(:value_count_catalog_raises)
      assert_received {:conn, conn}
      assert log =~ "RuntimeError"

      assert conn.status == 500
      assert %{"id" => 6, "error" => %{"code" => -32_603}} = Jason.decode!(conn.resp_body)
      refute conn.resp_body =~ "catalog down"
    end
  end

  describe "over stdio" do
    test "the refusal carries the id and the next line is served" do
      over = Enum.join(List.duplicate("1", 40_000), ",")
      ping = ~s({"jsonrpc":"2.0","id":8,"method":"ping"})

      [first, second] =
        drive_stdio(call("pair", ~s({"xs":[#{over}]}), 7) <> "\n" <> ping <> "\n") |> lines()

      assert %{"id" => 7, "error" => %{"code" => -32_600, "message" => message}} = first
      assert message =~ "past the #{@base + @pair_values} it may"
      assert %{"id" => 8, "result" => _} = second
    end

    test "a Content-Length frame is held to the same count" do
      over = Enum.join(List.duplicate("1", 40_000), ",")
      body = call("pair", ~s({"xs":[#{over}]}), 7)
      ping = ~s({"jsonrpc":"2.0","id":8,"method":"ping"})
      frame = "Content-Length: #{byte_size(body)}\r\n\r\n" <> body

      [first, second] = drive_stdio(frame <> ping <> "\n") |> lines()
      assert %{"id" => 7, "error" => %{"code" => -32_600}} = first
      assert second["id"] == 8
    end

    test "a catalog that raises while the count is asked is -32603 with the id, and the loop goes on" do
      over = Enum.join(List.duplicate("1", 40_000), ",")
      ping = ~s({"jsonrpc":"2.0","id":8,"method":"ping"})
      Process.put(:value_count_catalog_raises, true)

      # The fault's line goes to standard error, as every stdio host fault's does, and is not
      # captured here: the transport puts that device in latin1 mode, and in an async test a
      # capture of it takes every process's writes, the compiler's Unicode warnings among them,
      # which a latin1 device cannot write (it stopped the VM on three CI legs).
      output =
        try do
          drive_stdio(call("pair", ~s({"xs":[#{over}]}), 7) <> "\n" <> ping <> "\n")
        after
          Process.delete(:value_count_catalog_raises)
        end

      [first, second] = lines(output)
      assert %{"id" => 7, "error" => %{"code" => -32_603, "message" => "Internal error"}} = first
      assert second["id"] == 8
    end
  end

  describe "a cursor" do
    test "carries the seven values encode/2 writes, and one past them is malformed before it is built" do
      cursor = BeamMCP.Cursor.encode(:tools, "k")
      {:ok, json} = Base.url_decode64(cursor, padding: false)
      assert {:ok, _} = BeamMCP.JSON.decode(json, 7)
      assert {:error, {:value_count, 8, 7, nil}} = BeamMCP.JSON.decode(~s([1,2,3,4,5,6,7]), 7)

      assert {:error, :malformed} =
               BeamMCP.Cursor.decode(:tools, Base.url_encode64("[1,2,3,4,5,6,7]", padding: false))

      array =
        Base.url_encode64("[" <> Enum.join(List.duplicate(~s("a"), 200_000), ",") <> "]",
          padding: false
        )

      assert answered_within?(fn -> BeamMCP.Cursor.decode(:tools, array) end, 4, :malformed)
      assert {:error, :malformed} = BeamMCP.Cursor.decode(:tools, array)
    end
  end

  # -- helpers ---------------------------------------------------------------------------

  defp values(%{} = map), do: Enum.reduce(map, 1, fn {_k, v}, n -> n + 1 + values(v) end)
  defp values(list) when is_list(list), do: Enum.reduce(list, 1, fn v, n -> n + values(v) end)
  defp values(_scalar), do: 1

  # An object of up to five members whose keys are distinct by construction: each is its
  # position followed by any printable string. `map_of/3` drew its keys from strings of up to
  # four characters, which at a small generation size are nearly all "", and it raised
  # `TooManyDuplicatesError` when ten draws in a row gave no new key (CI, seed 156989).
  defp objects(inner) do
    {string(:printable, max_length: 4), inner}
    |> tuple()
    |> list_of(max_length: 5)
    |> map(fn members ->
      members
      |> Enum.with_index()
      |> Map.new(fn {{key, value}, i} -> {Integer.to_string(i) <> key, value} end)
    end)
  end

  defp json_value do
    scalar =
      one_of([
        integer(),
        float(),
        boolean(),
        constant(nil),
        string(:printable, max_length: 8),
        string(:utf8, max_length: 4)
      ])

    tree(scalar, fn inner ->
      one_of([
        list_of(inner, max_length: 5),
        objects(inner)
      ])
    end)
  end

  # A schema from the keywords that bound a count, and a value it admits.
  defp schema_and_instance do
    tree(scalar_schema_and_instance(), fn inner ->
      one_of([array_schema(inner), object_schema(inner)])
    end)
  end

  defp scalar_schema_and_instance do
    one_of([
      constant({%{"type" => "number"}, 1}),
      constant({%{"type" => ["string", "null"]}, nil}),
      constant({%{"type" => "string"}, "x"}),
      constant({%{"const" => %{"a" => [1, 2]}}, %{"a" => [1, 2]}}),
      constant({%{"enum" => [[1], %{"b" => true}]}, %{"b" => true}})
    ])
  end

  defp array_schema(inner) do
    bind(tuple({inner, integer(0..4), integer(0..4)}), fn {{sub, instance}, max, extra} ->
      length = min(max, 3)

      constant(
        {%{"type" => "array", "items" => sub, "maxItems" => max + extra},
         List.duplicate(instance, length)}
      )
    end)
  end

  defp object_schema(inner) do
    bind(
      tuple({list_of(inner, min_length: 1, max_length: 3), boolean(), integer(0..3)}),
      fn {subs, closed?, slack} ->
        properties = subs |> Enum.with_index() |> Map.new(fn {{sub, _}, i} -> {"p#{i}", sub} end)

        instance =
          subs |> Enum.with_index() |> Map.new(fn {{_, value}, i} -> {"p#{i}", value} end)

        schema =
          if closed?,
            do: %{"type" => "object", "properties" => properties, "additionalProperties" => false},
            else: %{
              "type" => "object",
              "properties" => properties,
              "additionalProperties" => %{"type" => "number"},
              "maxProperties" => map_size(properties) + slack
            }

        extra = if closed?, do: %{}, else: Map.new(1..slack//1, &{"x#{&1}", &1})
        constant({schema, Map.merge(instance, extra)})
      end
    )
  end

  defp answered_within?(fun, mib, expected \\ nil) do
    parent = self()
    words = div(mib * 1_048_576, :erlang.system_info(:wordsize))

    {pid, ref} =
      :erlang.spawn_opt(
        fn -> send(parent, {:answered, self(), fun.()}) end,
        [:monitor, max_heap_size: %{size: words, kill: true, error_logger: false}]
      )

    receive do
      {:DOWN, ^ref, :process, ^pid, :normal} ->
        receive do
          {:answered, ^pid, {:error, reason}} -> expected == nil or reason == expected
          {:answered, ^pid, _ok} -> false
        end

      {:DOWN, ^ref, :process, ^pid, _killed} ->
        false
    end
  end

  defp call(tool, arguments, id) do
    id = Jason.encode!(id)

    ~s({"jsonrpc":"2.0","id":#{id},"method":"tools/call","params":{"name":"#{tool}",) <>
      ~s("arguments":#{arguments},"_meta":{"io.modelcontextprotocol/protocolVersion":"#{@modern}",) <>
      ~s("io.modelcontextprotocol/clientCapabilities":{}}}})
  end

  defp opts do
    HTTP.init(
      catalog: Catalog,
      dispatch: fn _n, _a, _o -> {:ok, %{"ok" => true}} end,
      authorize: fn _conn -> :ok end,
      allowed_origins: :any
    )
  end

  defp post(body, method, name) do
    conn =
      :post
      |> conn("/mcp", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header(@hdr, @modern)
      |> put_req_header("mcp-method", method)

    conn = if name, do: put_req_header(conn, "mcp-name", name), else: conn
    HTTP.call(conn, opts())
  end

  defp lines(output), do: output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

  defp drive_stdio(input) do
    {:ok, device} = StringIO.open(input, encoding: :latin1)
    original = Process.group_leader()
    Process.group_leader(self(), device)

    try do
      Stdio.run(catalog: Catalog, dispatch: fn _n, _a, _o -> {:ok, %{"ok" => true}} end)
    after
      Process.group_leader(self(), original)
    end

    {:ok, {_input, output}} = StringIO.close(device)
    output
  end
end
