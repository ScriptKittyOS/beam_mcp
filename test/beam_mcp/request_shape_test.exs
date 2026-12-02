# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.RequestShapeTest do
  @moduledoc """
  Three things about a request's shape, held on the core, on stdio and over HTTP: what its
  `id` may be, what a protocol version may be, and that a request is answered.

  MCP's request id is a string or an integer: "Requests MUST include a string or integer ID",
  "unlike base JSON-RPC, the ID MUST NOT be `null`", and `RequestId` is
  `["string", "integer"]` in the schema of both revisions. Until 1.0.2 this package served a
  request whatever its id was. A `tools/call` with `"id": null`, or with an object for an id,
  ran the tool and was answered with that id. A hop in front that reads a null id as a
  notification, as JSON-RPC readers do, does not expect a tool to run.

  The same release found a message with an id that got no answer at all (`exit` carrying an
  id: 202 and an empty body over HTTP), and a protocol version of `null` answered `-32022`
  with `"requested": null`, where the schema says `requested` is a string.

  Not async: stdio is driven through the group leader.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test, only: [conn: 3]

  alias BeamMCP.Server
  alias BeamMCP.Transport.HTTP
  alias BeamMCP.Transport.Stdio

  @modern "2026-07-28"
  @legacy "2025-11-25"
  @vkey "io.modelcontextprotocol/protocolVersion"
  @ckey "io.modelcontextprotocol/clientCapabilities"
  @meta %{@vkey => @modern, @ckey => %{}}

  @invalid_id "Invalid Request: id must be a string or an integer"

  defmodule Catalog do
    @behaviour BeamMCP.Catalog
    @impl true
    def capabilities do
      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :echo,
            command_class: :observe,
            mode: :read_only,
            description: "Echo."
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  # A server module that answers nothing: every message gets `{state, nil}`.
  defmodule Silent do
    def new(_opts), do: %{}
    def handle_message(state, _message), do: {state, nil}
    def shutdown?(_state), do: false
  end

  # A module above the core that counts every message before it hands it on, to a core whose
  # dispatch raises. `seen` is its own method, answered without the core.
  defmodule Counting do
    def new(opts) do
      core = Server.new(Keyword.put(opts, :dispatch, fn _name, _args, _opts -> raise "boom" end))
      %{seen: 0, core: core}
    end

    def handle_message(%{seen: seen} = state, %{"method" => "seen", "id" => id}),
      do: {state, %{"jsonrpc" => "2.0", "id" => id, "result" => %{"seen" => seen}}}

    def handle_message(state, message) do
      counted = %{state | seen: state.seen + 1}
      {core, response} = Server.handle_message(counted.core, message)
      {%{counted | core: core}, response}
    end

    def shutdown?(state), do: Server.shutdown?(state.core)
  end

  # The same, catching the fault itself: the count it made before the fault is kept.
  defmodule Keeping do
    def new(opts), do: Counting.new(opts)

    def handle_message(state, %{"method" => "seen"} = message),
      do: Counting.handle_message(state, message)

    def handle_message(state, message) do
      Counting.handle_message(state, message)
    catch
      _kind, _reason ->
        error = %{"code" => -32_603, "message" => "Internal error"}

        {%{state | seen: state.seen + 1},
         %{"jsonrpc" => "2.0", "id" => message["id"], "error" => error}}
    end

    def shutdown?(state), do: Counting.shutdown?(state)
  end

  defp core_opts do
    parent = self()

    [
      catalog: Catalog,
      dispatch: fn name, args, _opts ->
        send(parent, {:dispatched, name})
        {:ok, args}
      end
    ]
  end

  defp state, do: Server.new(core_opts())

  # ---- the three carriers ------------------------------------------------------------------

  defp http(json, extra_headers \\ [], extra_opts \\ []) when is_binary(json) do
    opts =
      HTTP.init(core_opts() ++ [authorize: fn _ -> :ok end, allowed_origins: :any] ++ extra_opts)

    headers = [{"content-type", "application/json"}, {"mcp-protocol-version", @modern}]

    conn =
      Enum.reduce(headers ++ extra_headers, conn(:post, "/mcp", json), fn {k, v}, c ->
        put_req_header(c, k, v)
      end)

    conn = HTTP.call(conn, opts)
    {conn.status, if(conn.resp_body == "", do: nil, else: Jason.decode!(conn.resp_body))}
  end

  defp stdio(lines, extra_opts \\ []) do
    {:ok, device} = StringIO.open(Enum.map_join(lines, &(&1 <> "\n")), encoding: :latin1)
    original = Process.group_leader()
    Process.group_leader(self(), device)

    log =
      capture_io(:stderr, fn ->
        try do
          Stdio.run(core_opts() ++ extra_opts)
        after
          Process.group_leader(self(), original)
        end
      end)

    {:ok, {_input, output}} = StringIO.close(device)
    {output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1), log}
  end

  # The id is written into the line as JSON text, so `1.0` reaches the reader as `1.0`.
  defp call_json(id_json, meta \\ @meta) do
    params = Jason.encode!(%{"name" => "echo", "arguments" => %{}, "_meta" => meta})
    ~s({"jsonrpc":"2.0","id":#{id_json},"method":"tools/call","params":#{params}})
  end

  @call_headers [{"mcp-method", "tools/call"}, {"mcp-name", "echo"}]

  # What is not an id, as JSON text: null, the two booleans, numbers written with a fraction
  # or an exponent (whole ones too), objects and arrays.
  @not_ids ~w(null true false 1.5 -0.5 1.0 1e2 1E0 {} {"a":1} [] [1] ["x"])

  # What is: integers of any size and sign, and strings of any content.
  @ids [
    "0",
    "1",
    "-1",
    "9007199254740993",
    "123456789012345678901234567890",
    ~s(""),
    ~s("a"),
    ~s("1.5"),
    ~s("null"),
    ~s("café 日"),
    ~s("#{String.duplicate("x", 4_000)}")
  ]

  describe "an id is a string or an integer" do
    test "the core refuses any other id, answers with a null id, and serves nothing" do
      for id_json <- @not_ids, meta <- [@meta, %{@vkey => @legacy}, :none] do
        message = id_json |> call_json() |> Jason.decode!()

        message =
          case meta do
            :none -> update_in(message["params"], &Map.delete(&1, "_meta"))
            meta -> put_in(message["params"]["_meta"], meta)
          end

        assert {_state, response} = Server.handle_message(state(), message)

        assert response == %{
                 "jsonrpc" => "2.0",
                 "id" => nil,
                 "error" => %{"code" => -32_600, "message" => @invalid_id}
               },
               "id #{id_json}: #{inspect(response)}"

        refute_received {:dispatched, _}
      end
    end

    test "the rule comes before every method: nothing is done for a message it refuses" do
      for method <- ["initialize", "shutdown", "exit", "notifications/initialized", "nope"],
          id <- [nil, %{}, 1.5] do
        before = state()

        assert {after_it, %{"id" => nil, "error" => %{"code" => -32_600}}} =
                 Server.handle_message(before, %{
                   "jsonrpc" => "2.0",
                   "id" => id,
                   "method" => method
                 })

        assert after_it == before, "#{method} with id #{inspect(id)} changed the state"
        refute Server.shutdown?(after_it)
      end

      # A `_meta` in the wrong place is refused by name, but not ahead of the id it would
      # be answered with.
      assert {_, %{"id" => nil, "error" => %{"message" => @invalid_id}}} =
               Server.handle_message(state(), %{
                 "jsonrpc" => "2.0",
                 "id" => nil,
                 "method" => "tools/list",
                 "_meta" => @meta
               })
    end

    test "the core serves every string and every integer, and answers with the id as sent" do
      for id_json <- @ids do
        message = id_json |> call_json() |> Jason.decode!()
        assert {_state, response} = Server.handle_message(state(), message)
        assert response["id"] === message["id"]
        assert is_map(response["result"]), "id #{id_json}: #{inspect(response)}"
        assert_received {:dispatched, :echo}
      end
    end

    test "on stdio the refusal is one answer, nothing runs, and the next line is served" do
      for id_json <- @not_ids do
        ping = ~s({"jsonrpc":"2.0","id":7,"method":"ping"})
        {answers, _log} = stdio([call_json(id_json), ping])

        assert [
                 %{"id" => nil, "error" => %{"code" => -32_600, "message" => @invalid_id}},
                 %{"id" => 7, "result" => %{}}
               ] = answers

        refute_received {:dispatched, _}
      end
    end

    test "on stdio every string and every integer is served" do
      for id_json <- @ids do
        {[answer], _log} = stdio([call_json(id_json)])
        assert Jason.encode!(answer["id"]) == Jason.encode!(Jason.decode!(id_json))
        assert is_map(answer["result"])
        assert_received {:dispatched, :echo}
      end
    end

    test "over HTTP the refusal is 400 with a null id, ahead of the headers, and nothing runs" do
      for id_json <- @not_ids do
        assert {400, %{"id" => nil, "error" => %{"code" => -32_600, "message" => @invalid_id}}} =
                 http(call_json(id_json), @call_headers)

        # With no Mcp-Method and no Mcp-Name: the refusal names the id, not a header, and
        # does not hand the non-id back in a header refusal.
        assert {400, %{"id" => nil, "error" => %{"message" => @invalid_id}}} =
                 http(call_json(id_json))

        refute_received {:dispatched, _}
      end
    end

    test "over HTTP every string and every integer is served" do
      for id_json <- @ids do
        assert {200, %{"result" => %{}} = answer} = http(call_json(id_json), @call_headers)
        assert Jason.encode!(answer["id"]) == Jason.encode!(Jason.decode!(id_json))
        assert_received {:dispatched, :echo}
      end
    end

    test "a message with no id at all is still a notification: not answered, not refused" do
      notification = %{"jsonrpc" => "2.0", "method" => "notifications/cancelled"}
      assert {_state, nil} = Server.handle_message(state(), notification)
      assert {[], _log} = stdio([Jason.encode!(notification)])
      assert {202, nil} = http(Jason.encode!(notification))
    end
  end

  # ---- a request is answered ---------------------------------------------------------------

  # Every method the core names in a clause head, read from its source, so a clause added
  # later is in the population without being listed here.
  defp core_methods do
    {:ok, ast} = "lib/beam_mcp/server.ex" |> File.read!() |> Code.string_to_quoted()

    {_ast, methods} =
      Macro.prewalk(ast, [], fn
        {:def, _, [head | _]} = node, acc -> {node, methods_in(head) ++ acc}
        node, acc -> {node, acc}
      end)

    Enum.uniq(methods)
  end

  defp methods_in(head) do
    {_head, found} =
      Macro.prewalk(head, [], fn
        {"method", method} = node, acc when is_binary(method) -> {node, [method | acc]}
        node, acc -> {node, acc}
      end)

    found
  end

  defp shapes(method) do
    base = %{"jsonrpc" => "2.0", "id" => 41, "method" => method}

    [
      base,
      Map.put(base, "params", %{}),
      Map.put(base, "params", %{"_meta" => @meta}),
      Map.put(base, "params", %{"_meta" => %{@vkey => @legacy}})
    ]
  end

  describe "a message that carries an id and a method is answered" do
    test "the population is read from the core's source and holds the methods it serves" do
      methods = core_methods()

      for known <- ~w(initialize notifications/initialized ping tools/list tools/call
                       resources/read prompts/get server/discover shutdown exit) do
        assert known in methods, "#{known} not found among #{inspect(methods)}"
      end
    end

    test "by the core, for every method it names and for one it does not, in every shape" do
      for method <- ["no/such/method", "notifications/cancelled", "" | core_methods()],
          message <- shapes(method) do
        assert {_state, response} = Server.handle_message(state(), message)

        assert is_map(response) and response["id"] == 41,
               "#{inspect(message)} was answered #{inspect(response)}"
      end
    end

    test "exit and notifications/initialized are notifications: with an id they are not methods" do
      for method <- ["exit", "notifications/initialized"] do
        before = state()

        assert {after_it, %{"id" => 5, "error" => %{"code" => -32_601}}} =
                 Server.handle_message(before, %{
                   "jsonrpc" => "2.0",
                   "id" => 5,
                   "method" => method
                 })

        assert after_it == before
      end

      # The controls: as notifications they do what they did.
      assert {ended, nil} =
               Server.handle_message(state(), %{"jsonrpc" => "2.0", "method" => "exit"})

      assert Server.shutdown?(ended)

      assert {%{initialized?: true}, nil} =
               Server.handle_message(state(), %{
                 "jsonrpc" => "2.0",
                 "method" => "notifications/initialized"
               })
    end

    test "over HTTP, for every method and shape: a body, never an empty 202" do
      for method <- ["no/such/method", "notifications/cancelled" | core_methods()],
          message <- shapes(method) do
        assert {status, %{"id" => 41} = answer} =
                 http(Jason.encode!(message), [{"mcp-method", method}])

        assert status != 202
        assert is_map(answer["result"]) or is_map(answer["error"])
      end
    end

    test "on stdio, for every method and shape: one line each" do
      for method <- ["no/such/method", "notifications/cancelled" | core_methods()],
          message <- shapes(method) do
        assert {[%{"id" => 41}], _log} = stdio([Jason.encode!(message)])
      end
    end

    test "a server module that returns no answer to a request is answered for: -32603, logged" do
      request = %{
        "jsonrpc" => "2.0",
        "id" => "r1",
        "method" => "tools/list",
        "params" => %{"_meta" => @meta}
      }

      {answer, log} =
        ExUnit.CaptureLog.with_log(fn ->
          http(Jason.encode!(request), [{"mcp-method", "tools/list"}], server: Silent)
        end)

      assert {500,
              %{"id" => "r1", "error" => %{"code" => -32_603, "message" => "Internal error"}}} =
               answer

      assert log =~ "handle_message/2 returned no response to a request"

      {answers, stderr} =
        stdio([Jason.encode!(request), Jason.encode!(%{request | "id" => 2})], server: Silent)

      assert [
               %{"id" => "r1", "error" => %{"code" => -32_603}},
               %{"id" => 2, "error" => %{"code" => -32_603}}
             ] = answers

      assert stderr =~ "handle_message/2 returned no response to a request"
    end

    test "what is not a request may go unanswered: a notification, and a client's own response" do
      notification = %{"jsonrpc" => "2.0", "method" => "notifications/cancelled"}
      response = %{"jsonrpc" => "2.0", "id" => 9, "result" => %{}}

      for message <- [notification, response] do
        assert {[], ""} = stdio([Jason.encode!(message)], server: Silent)
      end

      # Over HTTP a message with an id and no method is refused for its headers before any
      # server module sees it, so the notification is the case there.
      assert {202, nil} = http(Jason.encode!(notification), [], server: Silent)
    end
  end

  # ---- a protocol version is a string --------------------------------------------------------

  @not_versions [nil, 5, 1.5, true, [], ["2026-07-28"], %{}]

  describe "a module above the core: what it keeps, and what it is handed" do
    @seen ~s({"jsonrpc":"2.0","id":"n","method":"seen"})
    @ping ~s({"jsonrpc":"2.0","id":3,"method":"ping"})

    test "on stdio a fault leaves the state from before the message; a module that catches the fault keeps its own" do
      lines = [
        call_json("1", %{@vkey => @legacy}),
        call_json("2", %{@vkey => @legacy}),
        @ping,
        @seen
      ]

      {answers, log} = stdio(lines, server: Counting)

      assert [%{"error" => %{"code" => -32_603}}, %{"error" => %{"code" => -32_603}}, pong, seen] =
               answers

      assert pong["result"] == %{}
      # Three messages reached the module and it counted each; the two that faulted are not
      # in the state the loop kept.
      assert seen["result"] == %{"seen" => 1}
      assert length(String.split(log, "\n", trim: true)) == 2

      {answers, log} = stdio(lines, server: Keeping)
      assert List.last(answers)["result"] == %{"seen" => 3}
      assert log == ""
    end

    test "what the module answers itself is held to its own checks, not the core's" do
      bare = ~s({"id":"n","method":"seen","_meta":{}})
      bare_ping = ~s({"id":4,"method":"ping","_meta":{}})

      {[own, cores], _log} = stdio([bare, bare_ping], server: Counting)
      assert own["result"] == %{"seen" => 0}
      assert cores["error"]["code"] == -32_600
    end

    test "a batch and a message whose id is not an id never reach the module" do
      {answers, _log} =
        stdio(["[" <> @seen <> "]", ~s({"jsonrpc":"2.0","id":null,"method":"seen"}), @seen],
          server: Counting
        )

      assert [%{"error" => %{"code" => -32_600}}, %{"error" => %{"code" => -32_600}}, served] =
               answers

      assert served["result"] == %{"seen" => 0}

      assert {400, %{"error" => %{"code" => -32_600}}} =
               http("[" <> @seen <> "]", [], server: Counting)
    end
  end

  describe "a protocol version is a string" do
    test "in params._meta: the core refuses another type as invalid params, not as a version" do
      for version <- @not_versions do
        message = call_json("1", %{@vkey => version, @ckey => %{}}) |> Jason.decode!()
        assert {_state, response} = Server.handle_message(state(), message)

        assert %{"id" => 1, "error" => %{"code" => -32_602, "message" => text}} = response
        assert text =~ "#{@vkey} must be a string"
        refute Map.has_key?(response["error"], "data")
        refute_received {:dispatched, _}
      end
    end

    test "in initialize: the same, where it was answered -32022 naming a non-string" do
      for version <- @not_versions do
        message = %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize",
          "params" => %{"protocolVersion" => version, "capabilities" => %{}}
        }

        before = state()
        assert {after_it, response} = Server.handle_message(before, message)
        assert %{"id" => 1, "error" => %{"code" => -32_602, "message" => text}} = response
        assert text =~ "protocolVersion must be a string"
        assert after_it == before
      end
    end

    test "a string the server does not serve is still -32022, and requested is that string" do
      message = call_json("1", %{@vkey => "1999-01-01", @ckey => %{}}) |> Jason.decode!()
      assert {_state, %{"error" => error}} = Server.handle_message(state(), message)
      assert error["code"] == -32_022
      assert error["data"]["requested"] == "1999-01-01"

      init = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "1999-01-01"}
      }

      assert {_state,
              %{"error" => %{"code" => -32_022, "data" => %{"requested" => "1999-01-01"}}}} =
               Server.handle_message(state(), init)
    end

    test "over HTTP: 400 and invalid params, before the header is compared" do
      for version <- @not_versions do
        json = call_json("1", %{@vkey => version, @ckey => %{}})
        assert {400, %{"id" => 1, "error" => error}} = http(json, @call_headers)
        assert error["code"] == -32_602, "version #{inspect(version)}: #{inspect(error)}"
        assert error["message"] =~ "#{@vkey} must be a string"
        refute_received {:dispatched, _}
      end
    end
  end
end
