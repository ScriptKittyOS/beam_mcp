# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.HTTPTest do
  @moduledoc """
  The HTTP transport, tested against the `2026-07-28` transport specification's own MUSTs.

  Each test names the requirement it pins. The spec text is archived in this slice's `logs/`
  rather than paraphrased, so a reader can check the quote against the page it came from.
  """
  use ExUnit.Case, async: true
  use Plug.Test

  alias BeamMCP.Transport.HTTP

  @modern "2026-07-28"
  @vkey "io.modelcontextprotocol/protocolVersion"
  @hdr "mcp-protocol-version"

  defmodule Catalog do
    @behaviour BeamMCP.Catalog
    @impl true
    def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

    defp all_tools do
      [
        %BeamMCP.ToolSpec{
          name: :echo,
          command_class: :observe,
          mode: :read_only,
          description: "Echo.",
          # The mirrored-parameter population comes from HERE, not from the caller's headers.
          # Four shapes on purpose, because the first implementation derived the argument key by
          # lowercasing the header suffix and every one of these breaks that:
          #   region     -> "Region"      name portion differs from the key only in case
          #   max_rows   -> "maxRows"     name portion is not the key at all
          #   nested     -> "Nested"      the value lives at a nested properties path
          #   plain      -> (none)        not annotated: no header is expected or accepted
          input_schema: %{
            "type" => "object",
            "properties" => %{
              "region" => %{"type" => "string", "x-mcp-header" => "Region"},
              "max_rows" => %{"type" => "integer", "x-mcp-header" => "maxRows"},
              "plain" => %{"type" => "string"},
              "outer" => %{
                "type" => "object",
                "properties" => %{
                  "inner" => %{"type" => "string", "x-mcp-header" => "Nested"}
                }
              }
            },
            "additionalProperties" => true
          }
        }
      ]
    end
  end

  defp opts(extra \\ []) do
    Keyword.merge(
      [
        catalog: Catalog,
        dispatch: fn _n, a, _o -> {:ok, a} end,
        authorize: fn _conn -> :ok end,
        allowed_origins: :any
      ],
      extra
    )
    |> HTTP.init()
  end

  # Standard headers are REQUIRED, so the helper supplies them from the body unless a test
  # overrides them. A test that wants to omit or corrupt one passes it explicitly.
  # What every client checked sends on every POST (the TypeScript and Python SDKs, the
  # Inspector, the conformance suite), and from 1.1.0 what a request must carry by default.
  defp std_headers(body) do
    base = [{"content-type", "application/json"}, {@hdr, @modern}]
    base = if m = body["method"], do: base ++ [{"mcp-method", m}], else: base

    case body do
      %{"method" => "tools/call", "params" => %{"name" => name}} ->
        base ++ [{"mcp-name", name}]

      _ ->
        base
    end
  end

  defp post(body, headers \\ nil, o \\ nil) do
    conn =
      :post
      |> conn("/mcp", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")

    conn =
      Enum.reduce(headers || std_headers(body), conn, fn {k, v}, c -> put_req_header(c, k, v) end)

    HTTP.call(conn, o || opts())
  end

  defp body!(conn), do: Jason.decode!(conn.resp_body)

  # A caller's "params" merge INTO the base params (the _meta must survive a tools/call's
  # name and arguments); everything else replaces.
  defp merge_params(base, extra) do
    case Map.pop(extra, "params", %{}) do
      {%{} = params, rest} ->
        base |> Map.merge(rest) |> Map.update!("params", &Map.merge(&1, params))

      # A test that sends a non-map params sends exactly that.
      {other, rest} ->
        base |> Map.merge(rest) |> Map.put("params", other)
    end
  end

  defp msg(method, extra \\ %{}) do
    merge_params(
      %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => method,
        "params" => %{
          "_meta" => %{@vkey => @modern, "io.modelcontextprotocol/clientCapabilities" => %{}}
        }
      },
      extra
    )
  end

  describe "over HTTP, _meta lives in params and its required fields are required (SEP-2575)" do
    @spec_meta %{@vkey => @modern, "io.modelcontextprotocol/clientCapabilities" => %{}}

    test "a request with params._meta is served as modern, and the transport stamps nothing" do
      conn =
        post(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/list",
          "params" => %{"_meta" => @spec_meta}
        })

      assert conn.status == 200
      assert body!(conn)["result"]["resultType"] == "complete"
    end

    test "no _meta anywhere is -32602 with 400: the transport no longer stamps one from the header" do
      conn = post(%{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"})
      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_602
      assert body!(conn)["error"]["message"] =~ "params._meta"
    end

    test "a top-level _meta is -32602 with 400, not a compatibility mode" do
      conn =
        post(%{"jsonrpc" => "2.0", "id" => 3, "method" => "tools/list", "_meta" => @spec_meta})

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_602
    end

    test "params._meta missing protocolVersion or clientCapabilities is -32602 with 400, naming the field" do
      for {drop, field} <- [
            {@vkey, "protocolVersion"},
            {"io.modelcontextprotocol/clientCapabilities", "clientCapabilities"}
          ] do
        body = %{
          "jsonrpc" => "2.0",
          "id" => 4,
          "method" => "tools/list",
          "params" => %{"_meta" => Map.delete(@spec_meta, drop)}
        }

        conn = post(body)
        assert conn.status == 400, "missing #{field}"
        assert body!(conn)["error"]["code"] == -32_602
        assert body!(conn)["error"]["message"] =~ field
      end
    end

    test "the header is matched to params._meta: a disagreement is -32020 with 400" do
      meta = Map.put(@spec_meta, @vkey, "v999.0.0")

      conn =
        post(%{
          "jsonrpc" => "2.0",
          "id" => 5,
          "method" => "server/discover",
          "params" => %{"_meta" => meta}
        })

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
    end

    test "a headerless, bare server/discover is refused over HTTP: the era probe is a stdio exception" do
      conn = post(%{"jsonrpc" => "2.0", "id" => 6, "method" => "server/discover"}, [])
      assert conn.status == 400
      assert body!(conn)["error"]["code"] in [-32_020, -32_602]
    end

    test "a notification's _meta is optional, as NotificationParams says, and a version-less one is served" do
      conn = post(%{"jsonrpc" => "2.0", "method" => "exit"}, [{@hdr, @modern}])
      assert conn.status == 202

      conn =
        post(
          %{
            "jsonrpc" => "2.0",
            "method" => "notifications/cancelled",
            "params" => %{"requestId" => 1, "_meta" => %{"example.com/trace" => "t1"}}
          },
          [{@hdr, @modern}]
        )

      assert conn.status == 202
    end

    test "a params._meta that is not an object is -32602 with 400: a body-shape fault, not a header mismatch" do
      for bad <- ["nope", 7, [1], true] do
        conn =
          post(%{
            "jsonrpc" => "2.0",
            "id" => 12,
            "method" => "tools/list",
            "params" => %{"_meta" => bad}
          })

        assert conn.status == 400, inspect(bad)
        assert body!(conn)["error"]["code"] == -32_602
      end
    end
  end

  describe "the two options the package refuses to default" do
    test "init/1 raises without :authorize, naming what the host must decide" do
      assert_raise ArgumentError, ~r/requires an :authorize option, and it has no default/, fn ->
        HTTP.init(catalog: Catalog, allowed_origins: :any)
      end
    end

    test "init/1 raises without :allowed_origins" do
      assert_raise ArgumentError, ~r/requires an :allowed_origins option/, fn ->
        HTTP.init(catalog: Catalog, authorize: fn _ -> :ok end)
      end
    end

    test "the failure is at init, not at request time" do
      # The distinction is the whole contract: a host that forgets cannot start, rather than
      # serving unauthorised requests until someone notices.
      assert_raise ArgumentError, fn -> HTTP.init(catalog: Catalog) end
    end

    test "an authorize that refuses stops the request before any message is handled" do
      me = self()

      o =
        opts(
          authorize: fn _ -> {:error, :nope} end,
          dispatch: fn n, a, _ ->
            send(me, {:dispatched, n})
            {:ok, a}
          end
        )

      conn =
        post(msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}}), nil, o)

      assert conn.status == 403
      refute_receive {:dispatched, _}, 50
    end
  end

  describe "MCP-Protocol-Version: the header that makes the stdio no-era path impossible here" do
    test "a POST without the header is rejected" do
      # "Every POST request to the MCP endpoint MUST include an MCP-Protocol-Version header."
      conn = post(msg("tools/list"), [{"mcp-method", "tools/list"}])
      assert conn.status == 400
      # -32020 covers "required headers are missing/malformed", not only mismatch.
      assert body!(conn)["error"]["code"] == -32_020
      assert body!(conn)["error"]["message"] =~ "Missing mcp-protocol-version"
    end

    test "a header disagreeing with the body's _meta is a HeaderMismatch" do
      # "If the values do not match, the server MUST reject the request with 400 Bad Request
      #  and a HeaderMismatch JSON-RPC error."
      conn = post(msg("tools/list"), [{@hdr, "2025-11-25"}, {"mcp-method", "tools/list"}])
      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
    end

    test "an unsupported version gets -32022 listing what is supported, requested echoed as the string the schema says" do
      body = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}
      conn = post(body, [{@hdr, "1900-01-01"}, {"mcp-method", "tools/list"}])
      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_022

      assert body!(conn)["error"]["data"] == %{
               "supported" => [@modern],
               "requested" => "1900-01-01"
             }
    end

    test "over HTTP, server/discover advertises only the revision HTTP serves" do
      # Dual-era is a stdio fact. A transport that refuses 2025-11-25 on every POST must not
      # list it: advertising a revision the transport will not serve is the opposite of
      # gate honesty.
      conn = post(msg("server/discover"))
      assert conn.status == 200
      r = body!(conn)["result"]
      assert r["supportedVersions"] == [@modern]
      assert r["resultType"] == "complete" and r["ttlMs"] == 0 and r["cacheScope"] == "private"
      refute Map.has_key?(r, "protocolVersions")
    end

    test "tools/call cannot reach dispatch without the header" do
      # The stdio transport's hazard asked of HTTP: on stdio the bare call executes.
      me = self()

      o =
        opts(
          dispatch: fn n, a, _ ->
            send(me, {:dispatched, n})
            {:ok, a}
          end
        )

      body = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "echo", "arguments" => %{}}
      }

      conn = post(body, [{"mcp-method", "tools/call"}, {"mcp-name", "echo"}], o)

      assert conn.status == 400
      refute_receive {:dispatched, _}, 50
    end
  end

  describe "Origin: MUST be validated to prevent DNS rebinding" do
    test "a disallowed Origin gets 403" do
      o = opts(allowed_origins: ["https://good.example"])

      conn =
        post(
          msg("tools/list"),
          [{@hdr, @modern}, {"mcp-method", "tools/list"}, {"origin", "https://evil.example"}],
          o
        )

      assert conn.status == 403
    end

    test "an allowed Origin passes" do
      o = opts(allowed_origins: ["https://good.example"])

      conn =
        post(
          msg("tools/list"),
          [{@hdr, @modern}, {"mcp-method", "tools/list"}, {"origin", "https://good.example"}],
          o
        )

      assert conn.status == 200
    end

    test "an absent Origin is not an invalid one" do
      # Non-browser clients send none; the spec conditions on the header being *present*.
      o = opts(allowed_origins: ["https://good.example"])
      conn = post(msg("tools/list"), [{@hdr, @modern}, {"mcp-method", "tools/list"}], o)
      assert conn.status == 200
    end
  end

  describe "malformed input answers, rather than crashing" do
    test "a non-POST is refused" do
      conn = HTTP.call(conn(:get, "/mcp"), opts())
      assert conn.status == 405
    end

    # The method was written into the 405. A method is the client's bytes, and one that is
    # not UTF-8 could not be encoded into the answer: 500 and an error line in the host's
    # log for each such request, before `authorize/1`.
    test "a method that is not text is refused as any other, and is not written back" do
      for method <- [<<"GE", 0xFF>>, "GET\r\nX: y", String.duplicate("A", 5_000)] do
        conn = HTTP.call(%{conn(:get, "/mcp") | method: method}, opts())
        assert conn.status == 405
        assert byte_size(conn.resp_body) < 200
        assert Jason.decode!(conn.resp_body)["error"]["message"] == "Method not allowed; use POST"
      end
    end

    test "an empty body is a parse error, not an exception" do
      conn =
        :post
        |> conn("/mcp", "")
        |> put_req_header("content-type", "application/json")
        |> put_req_header(@hdr, @modern)
        |> put_req_header("mcp-method", "tools/list")
        |> HTTP.call(opts())

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_700
    end

    test "invalid JSON is a parse error" do
      conn =
        :post
        |> conn("/mcp", "{not json")
        |> put_req_header("content-type", "application/json")
        |> put_req_header(@hdr, @modern)
        |> put_req_header("mcp-method", "tools/list")
        |> HTTP.call(opts())

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_700
    end

    test "a JSON array is refused: batching is in neither supported revision" do
      conn =
        :post
        |> conn("/mcp", "[]")
        |> put_req_header("content-type", "application/json")
        |> put_req_header(@hdr, @modern)
        |> put_req_header("mcp-method", "tools/list")
        |> HTTP.call(opts())

      assert conn.status == 400
    end
  end

  describe "a crash in the host's dispatch" do
    test "answers with a JSON-RPC internal error, not an empty 500" do
      # Measured before this was handled: a raising dispatch gave HTTP 500 with an EMPTY
      # body. The listener survived and the next request succeeded, so it was never a
      # stability problem -- it was a protocol one.
      o = opts(dispatch: fn _n, _a, _o -> raise "host dispatch exploded" end)

      conn =
        post(msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}}), nil, o)

      assert conn.status == 500
      assert body!(conn)["error"]["code"] == -32_603
    end

    test "and leaks nothing about the host to the caller" do
      # The exception still reaches the logger, where the host can see it. An HTTP caller --
      # possibly unauthenticated, since authorize/1 is the host's and may permit anyone --
      # learns only that the request failed.
      o = opts(dispatch: fn _n, _a, _o -> raise "SECRET internal detail" end)

      conn =
        post(msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}}), nil, o)

      refute conn.resp_body =~ "SECRET"
      refute conn.resp_body =~ "exploded"
      assert body!(conn)["error"]["message"] == "Internal error"
    end

    test "and the log carries the frames with arities, never the caller's arguments" do
      # Found by a review lane: the BEAM puts a call's argument list in the top frame of a
      # BIF or function_clause error, and the fault log printed the host's stacktrace
      # untouched -- a caller's bytes in the host's log, and in whatever the host ships its
      # logs to. The log keeps the diagnosis (module, function, arity, file, line) and drops
      # the arguments, the same rewrite the telemetry event carries.
      # The dispatch proves it saw the marker before it raises with it in the frame: the
      # first draft of this test sent it under a mirrored-header key and was refused with a
      # 400 before dispatch -- a vacuous marker test, the shape 013 taught.
      me = self()

      o =
        opts(
          dispatch: fn _n, a, _o ->
            send(me, {:dispatched, a})
            :erlang.binary_to_integer(a)
          end
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = post(call_body(%{"plain" => "PAYLOAD-MARKER-http"}), call_headers([]), o)
          assert conn.status == 500
          refute conn.resp_body =~ "PAYLOAD-MARKER"
        end)

      assert_received {:dispatched, %{plain: "PAYLOAD-MARKER-http"}}

      assert log =~ "binary_to_integer"
      assert log =~ "ArgumentError"
      refute log =~ "PAYLOAD-MARKER-http"
    end
  end

  describe "the standard request headers the specification requires" do
    test "Mcp-Method is required" do
      conn = post(msg("tools/list"), [{@hdr, @modern}])
      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
    end

    test "an Mcp-Method disagreeing with the body is refused before dispatch" do
      # The spec names this exact vulnerability: "a load balancer routing on the header value
      # while the MCP server executes based on the body value". A lane sent
      # `Mcp-Method: tools/list` with a `tools/call` body and got 200 with dispatch reached.
      me = self()

      o =
        opts(
          dispatch: fn n, a, _ ->
            send(me, {:dispatched, n})
            {:ok, a}
          end
        )

      body = msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}})

      conn =
        post(body, [{@hdr, @modern}, {"mcp-method", "tools/list"}, {"mcp-name", "echo"}], o)

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
      refute_receive {:dispatched, _}, 50
    end

    test "Mcp-Name is required on tools/call and must match params.name" do
      body = msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}})

      missing = post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}])
      assert missing.status == 400

      wrong =
        post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", "not_echo"}])

      assert wrong.status == 400
      assert body!(wrong)["error"]["code"] == -32_020
    end

    test "Mcp-Name is not required on methods that carry no name" do
      assert post(msg("tools/list")).status == 200
    end

    # Found by a review lane after the resources and prompts primitives landed: the routing
    # table names three methods for Mcp-Name -- tools/call (params.name), resources/read
    # (params.uri), prompts/get (params.name) -- and the check covered the first only, with a
    # comment from the day the package served only tools/call.
    test "Mcp-Name is required on resources/read (params.uri) and prompts/get (params.name), and must match" do
      read = msg("resources/read", %{"params" => %{"uri" => "r://a"}})
      assert post(read, [{@hdr, @modern}, {"mcp-method", "resources/read"}]).status == 400

      wrong =
        post(read, [{@hdr, @modern}, {"mcp-method", "resources/read"}, {"mcp-name", "r://b"}])

      assert wrong.status == 400
      assert body!(wrong)["error"]["code"] == -32_020

      right =
        post(read, [{@hdr, @modern}, {"mcp-method", "resources/read"}, {"mcp-name", "r://a"}])

      # The catalog here lists neither, so the right header reaches the core and is refused
      # there (-32602), never by the header check (-32020).
      assert body!(right)["error"]["code"] == -32_602

      get = msg("prompts/get", %{"params" => %{"name" => "greet"}})
      assert post(get, [{@hdr, @modern}, {"mcp-method", "prompts/get"}]).status == 400
      wrong = post(get, [{@hdr, @modern}, {"mcp-method", "prompts/get"}, {"mcp-name", "other"}])
      assert wrong.status == 400
      right = post(get, [{@hdr, @modern}, {"mcp-method", "prompts/get"}, {"mcp-name", "greet"}])
      # The catalog here lists neither, so the right header reaches the core and is refused
      # there (-32602), never by the header check (-32020).
      assert body!(right)["error"]["code"] == -32_602
    end
  end

  describe "an unimplemented method" do
    test "is 404, not 200" do
      # A client's transport-fallback algorithm reads the status; 200 tells it the endpoint
      # handled the request.
      conn = post(msg("nosuch/method"))
      assert conn.status == 404
      assert body!(conn)["error"]["code"] == -32_601
    end
  end

  describe "a non-map _meta" do
    test "is refused rather than crashing outside the rescue" do
      # `_meta` is any JSON value once the body is an object. `get_in/2` on a string raised
      # FunctionClauseError in Access.get/3, outside the rescue, producing the bare empty 500
      # this module exists to avoid -- one JSON scalar away from the crash path a test covers.
      for meta <- ["x", 7, [1, 2], true] do
        body = %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/list",
          "params" => %{"_meta" => meta}
        }

        conn = post(body, [{@hdr, @modern}, {"mcp-method", "tools/list"}])

        assert conn.status == 400, "a _meta of #{inspect(meta)} should be refused, not crash"
        assert body!(conn)["error"]["code"] == -32_602
      end
    end
  end

  describe "the host's dispatch failing in ways rescue alone does not catch" do
    test "throw and exit are answered, not left as an empty 500" do
      # `rescue` catches raises only. A GenServer.call timeout EXITS, which is the shape a
      # host calling a backend hits first, and a lane measured both giving HTTP 500 with no
      # body at all -- verbatim what the changelog claimed had been eliminated.
      for dispatch <- [
            fn _n, _a, _o -> throw(:thrown_secret) end,
            fn _n, _a, _o -> exit(:kaboom_secret) end
          ] do
        o = opts(dispatch: dispatch)

        conn =
          post(msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}}), nil, o)

        assert conn.status == 500
        assert body!(conn)["error"]["code"] == -32_603
        refute conn.resp_body =~ "secret"
        refute conn.resp_body =~ "thrown"
      end
    end
  end

  describe "authorization refusal tells the caller nothing about the host" do
    test "a structured refusal reason does not reach the response" do
      # A lane recovered a planted bearer token and database URL from the 403 body, because
      # the reason was interpolated with inspect/1 -- on the one branch that is by definition
      # unauthenticated, and 130 lines from a moduledoc saying the package never does this.
      o =
        opts(
          authorize: fn _ ->
            {:error, %{expected_bearer: "s3cr3t-token", db: "postgres://u:pw@10.0.0.5/prod"}}
          end
        )

      conn = post(msg("tools/list"), nil, o)

      assert conn.status == 403
      refute conn.resp_body =~ "s3cr3t"
      refute conn.resp_body =~ "postgres"
      refute conn.resp_body =~ "expected_bearer"
      assert body!(conn)["error"]["message"] == "Forbidden"
    end

    test "an authorize returning neither :ok nor {:error, _} fails closed" do
      me = self()

      o =
        opts(
          authorize: fn _ -> false end,
          dispatch: fn n, a, _ ->
            send(me, {:dispatched, n})
            {:ok, a}
          end
        )

      conn = post(msg("tools/list"), nil, o)

      assert conn.status == 403
      refute_receive {:dispatched, _}, 50
    end
  end

  describe "the body cap" do
    test "a body over the cap is refused and the connection closed" do
      big = String.duplicate("x", 1_100_000)

      conn =
        :post
        |> conn(
          "/mcp",
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "pad" => big})
        )
        |> put_req_header("content-type", "application/json")
        |> put_req_header(@hdr, @modern)
        |> put_req_header("mcp-method", "tools/list")
        |> HTTP.call(opts())

      assert conn.status == 413
      # Closing matters: a refusal that leaves an unread body misframes the next request on
      # a keep-alive connection.
      assert get_resp_header(conn, "connection") == ["close"]
    end

    test "a body under the cap is served" do
      pad = String.duplicate("x", 1000)
      body = Map.put(msg("tools/list"), "pad", pad)
      assert post(body).status == 200
    end
  end

  describe "the core is unchanged and reachable" do
    test "tools/list carries the fields 2026-07-28 requires" do
      conn = post(msg("tools/list"))
      result = body!(conn)["result"]

      assert result["ttlMs"] == 0
      assert result["cacheScope"] == "private"
      assert result["resultType"] == "complete"
    end

    test "the host chooses the cacheable values, and the default is not permissive" do
      o = opts(tools_ttl_ms: 60_000, tools_cache_scope: "public")
      result = post(msg("tools/list"), nil, o) |> body!() |> Map.fetch!("result")

      assert result["ttlMs"] == 60_000
      assert result["cacheScope"] == "public"
    end

    test "a notification gets 202 and no body" do
      conn =
        post(%{
          "jsonrpc" => "2.0",
          "method" => "notifications/initialized",
          "params" => %{"_meta" => %{@vkey => @modern}}
        })

      assert conn.status == 202
      assert conn.resp_body == ""
    end

    test "tools/call reaches dispatch when everything is in order" do
      me = self()

      o =
        opts(
          dispatch: fn n, a, _ ->
            send(me, {:dispatched, n})
            {:ok, a}
          end
        )

      conn =
        post(msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}}), nil, o)

      assert conn.status == 200
      assert_receive {:dispatched, :echo}
    end
  end

  # Plug.Test's put_req_header REPLACES, so duplicates have to be built directly. Every test
  # below sends two values for one header: the first satisfies the check, the second does not.
  # That is the attacker's shape -- a hop in front routes on one value, this server executes on
  # the other -- and it is the shape the spec's header-validation MUST exists to stop.
  defp post_dup(body, headers, o \\ nil) do
    conn =
      :post
      |> conn("/mcp", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")

    conn = %{conn | req_headers: conn.req_headers ++ headers}
    HTTP.call(conn, o || opts())
  end

  describe "every header read validates every value, not the first" do
    # One test per header the module compares with the body. The set is derived, not listed:
    # `header_values/2` is the `get_req_header` call site for all of them, and the `mcp-param-`
    # sweep is the only other read of `conn.req_headers`. (The three headers read before the
    # body, `transfer-encoding`, `content-encoding` and `content-type`, have their own checks
    # and their own tests, each over every line.) Each of these dies under its own mutant; see logs/mutation.md.

    test "Origin: a second, disallowed Origin is not ignored" do
      o = opts(allowed_origins: ["https://ok.example"])
      body = msg("tools/list")

      assert post_dup(
               body,
               std_headers(body) ++
                 [{"origin", "https://ok.example"}, {"origin", "https://evil.example"}],
               o
             ).status == 403
    end

    test "MCP-Protocol-Version: a second, unsupported version is not ignored" do
      body = msg("tools/list")

      conn =
        post_dup(body, [{@hdr, @modern}, {@hdr, "1999-01-01"}, {"mcp-method", "tools/list"}])

      assert conn.status == 400
    end

    test "Mcp-Method: a second, disagreeing method is not ignored" do
      me = self()
      o = opts(dispatch: fn n, a, _ -> send(me, {:dispatched, n}) && {:ok, a} end)
      body = msg("tools/list")

      conn =
        post_dup(
          body,
          [{@hdr, @modern}, {"mcp-method", "tools/list"}, {"mcp-method", "tools/call"}],
          o
        )

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
      refute_receive {:dispatched, _}, 50
    end

    test "Mcp-Name: a second, disagreeing name is not ignored" do
      body = msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}})

      conn =
        post_dup(body, [
          {@hdr, @modern},
          {"mcp-method", "tools/call"},
          {"mcp-name", "echo"},
          {"mcp-name", "rm_rf"}
        ])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
    end

    test "Mcp-Param-{Name}: a second, disagreeing value is not ignored" do
      body =
        msg("tools/call", %{
          "params" => %{"name" => "echo", "arguments" => %{"region" => "eu-west1"}}
        })

      conn =
        post_dup(body, [
          {@hdr, @modern},
          {"mcp-method", "tools/call"},
          {"mcp-name", "echo"},
          {"mcp-param-region", "eu-west1"},
          {"mcp-param-region", "us-west1"}
        ])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
    end
  end

  describe "Mcp-Param-{Name}, which tool_definition/1 advertises via x-mcp-header" do
    defp call_body(args) do
      msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => args}})
    end

    defp call_headers(extra) do
      [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", "echo"}] ++ extra
    end

    test "a mirrored parameter that matches the body is accepted" do
      body = call_body(%{"region" => "eu-west1"})
      assert post(body, call_headers([{"mcp-param-region", "eu-west1"}])).status == 200
    end

    test "a mirrored parameter that disagrees with the body is refused before dispatch" do
      # A schema opting a parameter into `x-mcp-header` is the host telling clients the header
      # is authoritative. Advertising that and then not comparing it is worse than never
      # advertising it: a client that trusts the advertisement gets silent divergence between
      # the value it routed on and the value that ran.
      me = self()
      o = opts(dispatch: fn n, a, _ -> send(me, {:dispatched, n, a}) && {:ok, a} end)
      body = call_body(%{"region" => "eu-west1"})

      conn = post(body, call_headers([{"mcp-param-region", "us-west1"}]), o)

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
      refute_receive {:dispatched, _, _}, 50
    end

    test "a mirrored parameter naming an argument the body does not carry is refused" do
      body = call_body(%{})
      assert post(body, call_headers([{"mcp-param-region", "us-west1"}])).status == 400
    end
  end

  describe "encoded header values" do
    test "an RFC-2047-style Base64 Mcp-Name is decoded before comparison" do
      # "Servers MUST decode an encoded Mcp-Name or Mcp-Param-{Name} value before comparing it
      # to the corresponding request body value during Server Validation." Tool names are only
      # SHOULD-constrained to header-safe characters, so a conforming client calling a
      # non-ASCII tool name has no other way to satisfy the comparison, and the spec's advised
      # recovery -- re-read tools/list and retry -- cannot help a client that was already right.
      body = call_body(%{})
      encoded = "=?base64?" <> Base.encode64("echo") <> "?="

      assert post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", encoded}]).status ==
               200
    end

    test "a Base64 value decoding to the wrong name is still refused" do
      body = call_body(%{})
      encoded = "=?base64?" <> Base.encode64("not_echo") <> "?="

      assert post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", encoded}]).status ==
               400
    end

    test "a malformed Base64 sentinel is compared literally, not crashed on" do
      body = call_body(%{})

      assert post(body, [
               {@hdr, @modern},
               {"mcp-method", "tools/call"},
               {"mcp-name", "=?base64?!!!not-base64!!!?="}
             ]).status == 400
    end
  end

  describe "Mcp-Name and Mcp-Param-* reach the host's hooks in one spelling" do
    # The transport decodes a `=?base64?...?=` value on these headers before comparing it with
    # the body, as the specification requires, and it accepts the encoded form for any value.
    # `authorize/1` runs before the body is read and has only the headers. Until 1.0.2 it was
    # handed them as sent, so a rule on the string `echo` saw `=?base64?ZWNobw==?=` for the
    # tool the server went on to run.
    defp sentinel(value), do: "=?base64?" <> Base.encode64(value) <> "?="

    # Posts with both hooks reporting what they read, and returns {status, authorize's view,
    # authorize_body's view} for the named header.
    defp seen(headers, args, header) do
      parent = self()
      tag = make_ref()

      o =
        opts(
          authorize: fn c ->
            send(parent, {tag, :authorize, get_req_header(c, header)})
            :ok
          end,
          authorize_body: fn c, _body ->
            send(parent, {tag, :authorize_body, get_req_header(c, header)})
            :ok
          end
        )

      status = post(call_body(args), headers, o).status
      assert_received {^tag, :authorize, first}

      second =
        receive do
          {^tag, :authorize_body, values} -> values
        after
          0 -> :not_called
        end

      {status, first, second}
    end

    test "a hook that denies a tool by its Mcp-Name denies the encoded spelling too" do
      parent = self()

      deny_echo =
        opts(
          authorize: fn c ->
            if get_req_header(c, "mcp-name") == ["echo"], do: {:error, :denied}, else: :ok
          end,
          dispatch: fn n, a, _o ->
            send(parent, {:dispatched, n})
            {:ok, a}
          end
        )

      for name <- ["echo", sentinel("echo")] do
        headers = [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", name}]
        assert post(call_body(%{}), headers, deny_echo).status == 403, name
      end

      refute_received {:dispatched, _}
    end

    test "both hooks read a plain value however the client spelled it" do
      for name <- ["echo", sentinel("echo")], region <- ["us-east 1", sentinel("us-east 1")] do
        headers = [
          {@hdr, @modern},
          {"mcp-method", "tools/call"},
          {"mcp-name", name},
          {"mcp-param-region", region}
        ]

        args = %{"region" => "us-east 1"}
        assert {200, ["echo"], ["echo"]} == seen(headers, args, "mcp-name")
        assert {200, ["us-east 1"], ["us-east 1"]} == seen(headers, args, "mcp-param-region")
      end
    end

    test "a value that cannot be a plain header value stays encoded, which is its one spelling" do
      # Not ASCII; a space at either end, which a hop trims; empty; a control character; and
      # a value shaped like the sentinel, which a client must encode to be read as itself.
      for value <- ["zürich", " lead", "trail ", "", "tab\there", "two\nlines", sentinel("echo")] do
        headers = call_headers([{"mcp-param-region", sentinel(value)}])
        expected = [sentinel(value)]

        assert {200, expected, expected} ==
                 seen(headers, %{"region" => value}, "mcp-param-region"),
               inspect(value)
      end
    end

    # The four that follow were found by the review of the 1.0.2 candidate: three more ways
    # the hook read one string for a value the server went on to serve under another.

    # A header sent on two equal lines was served, since every line matched the body; the
    # hook read a list of two, so the rule this module's own page gives, `== ["echo"]`, did
    # not fire. A field that is one value is sent on one line (RFC 9110, 5.3).
    test "an Mcp header on more than one line is refused before either hook runs" do
      parent = self()

      o =
        opts(
          authorize: fn _c ->
            send(parent, :hook_ran)
            :ok
          end,
          dispatch: fn n, a, _o ->
            send(parent, {:dispatched, n})
            {:ok, a}
          end
        )

      for {name, value} <- [
            {"mcp-name", "echo"},
            {"mcp-name", sentinel("echo")},
            {"mcp-method", "tools/call"},
            {@hdr, @modern},
            {"mcp-param-region", "eu"}
          ] do
        conn =
          :post
          |> conn("/mcp", Jason.encode!(call_body(%{"region" => "eu"})))
          |> put_req_header("content-type", "application/json")

        headers = call_headers([{"mcp-param-region", "eu"}]) ++ [{name, value}]
        conn = HTTP.call(%{conn | req_headers: conn.req_headers ++ headers}, o)

        assert conn.status == 400, name
        assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "more than one line", name
      end

      refute_received :hook_ran
      refute_received {:dispatched, _}
    end

    # An integer in a header has one spelling, the decimal string the specification has a
    # client write (`42`, `-7`). Until 1.0.2 `42.0` and `42.000` were served for the body's
    # 42 as well, and each was a string of its own to a hook: a rule on `["42"]` was passed
    # by `42.0`. The candidate for 1.0.2 put them in decimal before the hook ran, which took
    # the tool's schema, so the host's catalog was called for a request nobody had
    # authorized yet. Now the hook reads what was sent, and what is served is one spelling.
    test "an integer parameter has one header spelling, and no other is served" do
      parent = self()

      o =
        opts(
          dispatch: fn n, a, _o ->
            send(parent, {:dispatched, n})
            {:ok, a}
          end
        )

      for spelling <- ["42.0", "42.000", "042", "+42", "4.2e1", sentinel("42.0")] do
        headers = call_headers([{"mcp-param-maxrows", spelling}])
        conn = post(call_body(%{"max_rows" => 42}), headers, o)
        assert conn.status == 400, spelling
        assert body!(conn)["error"]["code"] == -32_020, spelling
      end

      for spelling <- ["-0", "-0.00", "0.0"] do
        headers = call_headers([{"mcp-param-maxrows", spelling}])
        assert post(call_body(%{"max_rows" => 0}), headers, o).status == 400, spelling
      end

      refute_received {:dispatched, _}

      for {sent, value} <- [{"42", 42}, {sentinel("42"), 42}, {"-7", -7}, {"0", 0}] do
        headers = call_headers([{"mcp-param-maxrows", sent}])
        read_as = Integer.to_string(value)

        assert {200, [read_as], [read_as]} ==
                 seen(headers, %{"max_rows" => value}, "mcp-param-maxrows"),
               sent
      end
    end

    # What the tool's schema says is asked of the host's catalog, and the hook is what
    # decides whether this caller may ask anything.
    test "the host's catalog is not called before the hook has answered" do
      parent = self()

      defmodule CountedCatalog do
        def capabilities do
          send(:persistent_term.get({__MODULE__, :parent}), :catalog_called)

          schema = %{
            "type" => "object",
            "properties" => %{"n" => %{"type" => "integer", "x-mcp-header" => "N"}}
          }

          %{
            tools: [
              %BeamMCP.ToolSpec{
                name: :echo,
                command_class: :observe,
                mode: :read_only,
                description: "Echo.",
                input_schema: schema
              }
            ],
            resources: [],
            prompts: []
          }
        end
      end

      :persistent_term.put({CountedCatalog, :parent}, parent)
      on_exit(fn -> :persistent_term.erase({CountedCatalog, :parent}) end)

      o = opts(catalog: CountedCatalog, authorize: fn _c -> {:error, :denied} end)

      for value <- ["1", "1.0", "-0", String.duplicate("7", 100_000) <> ".0"] do
        headers = call_headers([{"mcp-param-n", value}])
        assert post(call_body(%{"n" => 1}), headers, o).status == 403
      end

      refute_received :catalog_called
    end

    # Bytes that are not UTF-8 in an `Mcp-*` value were handed to the hook as sent and refused
    # afterwards; a hook that compared, logged or encoded them had to think about bytes that
    # are no value of the header at all.
    test "an Mcp header value that is not UTF-8 is refused before either hook runs" do
      parent = self()

      o =
        opts(
          authorize: fn _c ->
            send(parent, :hook_ran)
            :ok
          end
        )

      for name <- ["mcp-name", "mcp-method", "mcp-param-region", @hdr, "mcp-session-id"] do
        headers =
          [{name, <<"ec", 0xFF, "ho">>} | List.keydelete(call_headers([]), name, 0)] ++
            [{"content-type", "application/json"}]

        conn = conn(:post, "/mcp", Jason.encode!(call_body(%{})))
        conn = HTTP.call(%{conn | req_headers: headers}, o)

        assert conn.status == 400, name
        assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "not valid UTF-8", name
      end

      refute_received :hook_ran
    end

    # The rule read the value as sent. `=?base64?/w==?=` is ASCII as sent and is the byte
    # 0xFF once decoded, which is what the pages tell a hook to do with it: the hook was
    # handed a value that is no text, the body was read, and the request refused after
    # both, where the same byte sent raw was refused before either.
    test "an encoded Mcp header value that is not UTF-8 once decoded is refused before either hook runs" do
      parent = self()

      o =
        opts(
          authorize: fn _c ->
            send(parent, :hook_ran)
            :ok
          end
        )

      for name <- ["mcp-name", "mcp-param-region"],
          bytes <- [<<0xFF>>, <<"ec", 0xFF, "ho">>, <<0xC0, 0xAF>>, <<0xED, 0xA0, 0x80>>] do
        value = "=?base64?" <> Base.encode64(bytes) <> "?="

        headers =
          [{name, value} | List.keydelete(call_headers([]), name, 0)] ++
            [{"content-type", "application/json"}]

        conn = conn(:post, "/mcp", Jason.encode!(call_body(%{})))
        conn = HTTP.call(%{conn | req_headers: headers}, o)

        assert conn.status == 400, "#{name} #{inspect(bytes)}"
        assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "not valid UTF-8", name
        assert Jason.decode!(conn.resp_body)["id"] == nil
      end

      refute_received :hook_ran

      # Text that happens to be encoded is served as it was.
      value = "=?base64?" <> Base.encode64("zürich") <> "?="
      headers = call_headers([{"mcp-param-region", value}])
      assert post(call_body(%{"region" => "zürich"}), headers, o).status == 200
      assert_received :hook_ran
    end

    test "a string parameter that looks like a number is handed over as the string it is" do
      for value <- ["42.0", "-0", "7.00"] do
        headers = call_headers([{"mcp-param-region", value}])
        assert {200, [value], [value]} == seen(headers, %{"region" => value}, "mcp-param-region")
      end
    end

    # A value that cannot be a plain header value reached the hooks raw when the client sent
    # it raw and encoded when the client encoded it: two strings again.
    test "a value that cannot be a plain header value is handed over encoded, however it was sent" do
      for value <- ["zürich", "日本", "tab\there"] do
        expected = [sentinel(value)]

        for sent <- [value, sentinel(value)] do
          headers = call_headers([{"mcp-param-region", sent}])

          assert {200, expected, expected} ==
                   seen(headers, %{"region" => value}, "mcp-param-region"),
                 inspect(sent)
        end
      end
    end

    test "a value that does not decode is text, in text's one spelling, and no other header is decoded" do
      # Base64 with non-canonical trailing bits, and bytes that are not Base64: neither is a
      # second spelling of anything, so each is compared with the body as the text it is.
      # Text shaped like the encoding cannot be a plain header value, so the hooks read it
      # encoded, as they read it from a client that encoded it; the other two are plain.
      for {raw, read_as} <- [
            {"=?base64?ZWNobx==?=", sentinel("=?base64?ZWNobx==?=")},
            {"=?base64?!!!?=", sentinel("=?base64?!!!?=")},
            {"=?base64?ZWNobw==", sentinel("=?base64?ZWNobw==")},
            {"=?BASE64?ZWNobw==?=", "=?BASE64?ZWNobw==?="}
          ] do
        headers = [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", raw}]
        assert {400, [read_as], [read_as]} == seen(headers, %{}, "mcp-name"), raw

        # The same text as a parameter's value is served, read the same from both sendings.
        for sent <- [raw, sentinel(raw)] do
          headers = call_headers([{"mcp-param-region", sent}])

          assert {200, [read_as], [read_as]} ==
                   seen(headers, %{"region" => raw}, "mcp-param-region"),
                 sent
        end
      end

      # Mcp-Method takes no encoding: the hook reads what was sent, and the request is refused.
      encoded = sentinel("tools/call")
      headers = [{@hdr, @modern}, {"mcp-method", encoded}, {"mcp-name", "echo"}]
      assert {400, [^encoded], [^encoded]} = seen(headers, %{}, "mcp-method")
    end
  end

  describe "404 is the method-not-found case, not the -32601 code" do
    test "an unknown tool is 200 with a JSON-RPC error, not 404" do
      # The core answers -32601 for both `Method not found:` and `Unknown tool:`. Keying 404 on
      # the code sent 404 for a live endpoint answering a bad argument, and a conforming client
      # reads that as "no MCP endpoint here" and abandons the connection. One mistyped tool
      # name took down the session.
      body = call_body(%{}) |> put_in(["params", "name"], "nosuch_tool")

      conn =
        post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", "nosuch_tool"}])

      assert conn.status == 200
      assert body!(conn)["error"]["code"] == -32_601
      assert body!(conn)["error"]["message"] =~ "Unknown tool"
    end

    test "an unimplemented method is still 404" do
      assert post(msg("nosuch/method")).status == 404
    end

    test "the core's wording that 404 keys on is pinned here" do
      # The transport matches the core's `Method not found:` prefix. That coupling is real, so
      # it is asserted: a reword fails this test instead of silently turning every 404 into a
      # 200 with no test noticing.
      state = BeamMCP.Server.new(catalog: Catalog, dispatch: fn _, a, _ -> {:ok, a} end)

      {_, unimplemented} =
        BeamMCP.Server.handle_message(state, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "nosuch/method"
        })

      assert unimplemented["error"]["message"] =~ ~r/^Method not found:/

      {_, unknown_tool} =
        BeamMCP.Server.handle_message(state, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "nosuch_tool", "arguments" => %{}}
        })

      refute unknown_tool["error"]["message"] =~ ~r/^Method not found:/
    end
  end

  describe "body values that are not strings" do
    test "a non-scalar params.name is refused, not interpolated into a message" do
      # Header comparison interpolated the body value into the refusal text, so a JSON array
      # raised Protocol.UndefinedError for String.Chars -- a crash on the refusal path. It is
      # inside the rescue now, but a refusal must not need the rescue to be a refusal.
      body = msg("tools/call", %{"params" => %{"name" => ["echo"], "arguments" => %{}}})

      conn = post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", "echo"}])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020

      # And the refusal does not echo the body value back. Interpolating it was how the crash
      # got in; the value is also attacker-chosen text being reflected to an unauthenticated
      # caller, so the message names the header and says nothing about what was in it.
      refute body!(conn)["error"]["message"] =~ "echo"
    end

    test "a non-map params is refused, not reached into" do
      body = msg("tools/call", %{"params" => "not-a-map"})

      conn = post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", "echo"}])

      assert conn.status == 400
    end
  end

  describe ":catalog is checked for the behaviour, not for truthiness" do
    test "a value that is not a module exporting capabilities/0 raises at init, not at the first request" do
      for bad <- [true, "MyApp.Catalog", Enum, :not_a_module] do
        assert_raise ArgumentError, ~r/BeamMCP.Catalog behaviour/, fn ->
          HTTP.init(
            catalog: bad,
            dispatch: fn _, a, _ -> {:ok, a} end,
            authorize: fn _ -> :ok end,
            allowed_origins: :any
          )
        end
      end
    end
  end

  describe "the whole request path is inside the rescue, not just dispatch" do
    test "a host authorize/1 that raises, throws or exits is answered, not left as a bare 500" do
      # authorize/1 is the one callback reachable before authentication, and it is the one most
      # likely to touch a session store or a database -- so it is the one most likely to time
      # out. It ran outside the rescue: raise, throw and exit each produced a bodyless 500 with
      # a stacktrace and no JSON-RPC answer at all.
      crashes = [
        fn _conn -> raise "authorize exploded: bearer s3cr3t-token" end,
        fn _conn -> throw(:authorize_threw) end,
        fn _conn -> exit(:authorize_exited) end
      ]

      for crash <- crashes do
        conn = post(msg("tools/list"), nil, opts(authorize: crash))

        assert conn.status == 500
        assert body!(conn)["error"]["code"] == -32_603
        assert body!(conn)["error"]["message"] == "Internal error"
        refute conn.resp_body =~ "s3cr3t-token"
      end
    end

    test "a refusal built from a hostile header is answered, not dropped" do
      # A latin-1 byte in Mcp-Name produced no response at all: the refusal path itself raised,
      # outside every rescue, and the connection was left with nothing written on it.
      body = msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}})

      conn =
        post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", <<0xFF, 0xFE>>}])

      assert conn.state == :sent
      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
    end
  end

  describe "the Base64 sentinel is decoded for the headers that permit it, and no others" do
    test "Mcp-Method is NOT decoded" do
      # "For headers that permit the Base64 sentinel encoding (Mcp-Name and Mcp-Param-{Name}),
      # servers MUST decode encoded values." Mcp-Method is not in that set. Decoding it let
      # `Mcp-Method: =?base64?dG9vbHMvY2FsbA==?=` satisfy this server while a gateway filtering
      # on Mcp-Method saw an opaque token -- the fix for one MUST reopening the hole the other
      # MUST closes.
      body = call_body(%{})
      encoded = "=?base64?" <> Base.encode64("tools/call") <> "?="

      conn = post(body, [{@hdr, @modern}, {"mcp-method", encoded}, {"mcp-name", "echo"}])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
    end

    test "MCP-Protocol-Version is NOT decoded" do
      encoded = "=?base64?" <> Base.encode64(@modern) <> "?="
      body = msg("tools/list")

      assert post(body, [{@hdr, encoded}, {"mcp-method", "tools/list"}]).status == 400
    end

    test "a non-canonical Base64 encoding is not accepted as a second spelling" do
      # Base.decode64/1 accepts non-canonical trailing bits, so ZWNobw==, ZWNobx==, ZWNoby==
      # and ZWNobz== all decode to "echo". Four spellings of one value means a hop comparing
      # bytes and a server comparing decoded values disagree, which is the whole vulnerability.
      body = call_body(%{})

      for variant <- ["ZWNobx==", "ZWNoby==", "ZWNobz=="] do
        conn =
          post(body, [
            {@hdr, @modern},
            {"mcp-method", "tools/call"},
            {"mcp-name", "=?base64?" <> variant <> "?="}
          ])

        assert conn.status == 400, "#{variant} was accepted as a spelling of echo"
      end

      canonical = "=?base64?" <> Base.encode64("echo") <> "?="

      assert post(body, [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", canonical}]).status ==
               200
    end
  end

  describe "the mirrored-parameter population comes from the tool's schema" do
    test "a header the schema requires and the client omits is refused" do
      # The spec's fourth server-behaviour row: "Client omits header but value is in body |
      # non-conforming client | Server MUST reject the request." Deriving the population from
      # the caller's own headers made this unenforceable by construction -- the caller decided
      # what would be checked -- and it returned 200 with dispatch.
      me = self()
      o = opts(dispatch: fn n, a, _ -> send(me, {:dispatched, n, a}) && {:ok, a} end)
      body = call_body(%{"region" => "eu-west1"})

      conn = post(body, call_headers([]), o)

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
      refute_receive {:dispatched, _, _}, 50
    end

    test "the annotation's name portion is the header name, not the lowercased argument key" do
      # `max_rows` is annotated "maxRows". Deriving the argument key by lowercasing the header
      # suffix looked for an argument called `maxrows`, found nothing, and refused a conforming
      # client with no recovery available to it -- it was already correct.
      body = call_body(%{"max_rows" => 10})

      assert post(body, call_headers([{"mcp-param-maxrows", "10"}])).status == 200
    end

    test "an annotated property at a nested path is read at that path" do
      # "Nested object properties are permitted as long as every step in the chain is a
      # properties key."
      body = call_body(%{"outer" => %{"inner" => "deep"}})

      assert post(body, call_headers([{"mcp-param-nested", "deep"}])).status == 200
      assert post(body, call_headers([{"mcp-param-nested", "shallow"}])).status == 400
    end

    test "a header the schema does not name is ignored, not refused" do
      # "Intermediate servers that do not recognize an Mcp-Param-{Name} header MUST forward it
      # and otherwise ignore it." `plain` is a real argument that is NOT annotated, so no
      # header is expected for it and an unrecognized one is not this server's business.
      body = call_body(%{"plain" => "value"})

      assert post(body, call_headers([{"mcp-param-plain", "anything-at-all"}])).status == 200
      assert post(body, call_headers([{"mcp-param-unheard-of", "x"}])).status == 200
    end

    test "an argument absent from the body expects no header, and refuses one" do
      body = call_body(%{})

      assert post(body, call_headers([])).status == 200
      assert post(body, call_headers([{"mcp-param-region", "eu-west1"}])).status == 400
    end

    test "several mirrored parameters are all checked, not just the first" do
      # The loop over the annotations was pinned by nothing: every test sent exactly one header.
      body = call_body(%{"region" => "eu-west1", "max_rows" => 10})

      assert post(
               body,
               call_headers([{"mcp-param-region", "eu-west1"}, {"mcp-param-maxrows", "10"}])
             ).status == 200

      assert post(
               body,
               call_headers([{"mcp-param-region", "eu-west1"}, {"mcp-param-maxrows", "99"}])
             ).status == 400

      assert post(
               body,
               call_headers([{"mcp-param-region", "us-west1"}, {"mcp-param-maxrows", "10"}])
             ).status == 400
    end

    test "a mirrored parameter is read from arguments, never from params" do
      # `argument/2` fell back to `params`, so Mcp-Param-Region could be satisfied by a
      # `params.region` that the tool never receives: the header agreed with something, and the
      # something was not what ran.
      body =
        msg("tools/call", %{
          "params" => %{"name" => "echo", "arguments" => %{}, "region" => "eu-west1"}
        })

      assert post(body, call_headers([{"mcp-param-region", "eu-west1"}])).status == 400
    end

    test "an integer parameter's header is the integer's decimal string" do
      # Value Encoding: "integer: Convert to decimal string representation (e.g., 42, -7)".
      # The header is held to that one spelling (see "one spelling for the hooks").
      body = call_body(%{"max_rows" => 42})

      assert post(body, call_headers([{"mcp-param-maxrows", "42"}])).status == 200
      assert post(body, call_headers([{"mcp-param-maxrows", "42.0"}])).status == 400
      assert post(body, call_headers([{"mcp-param-maxrows", "43"}])).status == 400
      assert post(body, call_headers([{"mcp-param-maxrows", "forty-two"}])).status == 400
    end

    test "a refusal names the schema's header, never the caller's string" do
      body = call_body(%{"region" => "eu-west1"})
      hostile = "<script>alert(1)</script>"

      conn = post(body, call_headers([{"mcp-param-region", hostile}]))

      assert conn.status == 400
      assert body!(conn)["error"]["message"] =~ "Mcp-Param-Region"
      refute conn.resp_body =~ "script"
      refute conn.resp_body =~ "eu-west1"
    end
  end

  describe "the notification exemption is a relaxation, so it is pinned both ways" do
    test "a notification without Mcp-Method is served" do
      notification = %{
        "jsonrpc" => "2.0",
        "method" => "exit",
        "params" => %{"_meta" => %{@vkey => @modern}}
      }

      assert post(notification, [{@hdr, @modern}]).status == 202
    end

    test "a notification WITH a lying Mcp-Method is still refused" do
      # The revision leaves header requirements for notification POSTs undefined, which is a
      # reason not to REQUIRE the header -- not a reason to accept one that disagrees with the
      # body. An id-less request with a lying Mcp-Method was answered 202.
      notification = %{
        "jsonrpc" => "2.0",
        "method" => "exit",
        "params" => %{"_meta" => %{@vkey => @modern}}
      }

      conn = post(notification, [{@hdr, @modern}, {"mcp-method", "tools/call"}])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
    end
  end

  describe "the protocol-version header is one line, and a second is refused whatever it says" do
    # Until 1.0.2 every line was compared (a first-value-only read had survived a suite once),
    # and a second line naming an unsupported version was refused for the version. A header
    # on two lines is now refused for being on two lines, before `authorize/1` and before
    # either comparison, so no hop and no hook is left to pick a line.
    test "a second, unsupported version is refused on a body carrying no _meta" do
      body = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}

      conn =
        post_dup(body, [
          {@hdr, @modern},
          {@hdr, "1999-01-01"},
          {"mcp-method", "tools/list"}
        ])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020

      assert body!(conn)["error"]["message"] =~
               "mcp-protocol-version header is sent on more than one line"
    end

    test "the refusal names no version: neither line is taken for the one that was meant" do
      body = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}

      for lines <- [[@modern, "1999-01-01"], ["1999-01-01", @modern], [@modern, @modern]] do
        headers = Enum.map(lines, &{@hdr, &1}) ++ [{"mcp-method", "tools/list"}]
        conn = post_dup(body, headers)

        assert conn.status == 400
        refute Map.has_key?(body!(conn)["error"], "data")
        refute conn.resp_body =~ "1999-01-01"
      end
    end

    test "one line naming an unsupported version is refused for the version, and says which" do
      body = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}
      conn = post_dup(body, [{@hdr, "1999-01-01"}, {"mcp-method", "tools/list"}])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_022
      assert body!(conn)["error"]["data"]["requested"] == "1999-01-01"
    end
  end

  describe "an exception that carries its own HTTP status belongs to the server, not to us" do
    test "a host authorize/1's exception does not choose the HTTP status either" do
      # ROUND 5, FOUND BY TWO LANES INDEPENDENTLY. The rule was applied to dispatch/3 and the
      # comment beside it claimed "every exception, throw and exit out of the host". The
      # population was LISTED, not derived. Derived by command, host-supplied code runs at three
      # sites in the request path -- authorize/1, Catalog.fetch/2 and Server.handle_message/2
      # -- and only the third was inside the rescue that was fixed.
      #
      # authorize/1 is the branch this module's own docs call possibly unauthenticated.
      o = opts(authorize: fn _conn -> raise Plug.BadRequestError end)
      body = call_body(%{}) |> Map.put("id", 91)

      conn = post(body, call_headers([]), o)

      assert conn.status == 500
      assert body!(conn)["error"]["code"] == -32_603
    end

    test "a host catalog's exception does not choose the HTTP status either" do
      # The catalog raises ONCE, and that is the whole design of this test.
      #
      # The first version raised on every call, so `Server.handle_message/2`'s own lookup raised
      # too and produced the same 500/-32603 by a different route. It asserted only the status
      # and the code -- neither of which distinguishes the routes -- so a mutant swallowing the
      # catalog fault back to `%{}` in `mirrored_params/2` SURVIVED at 133 tests, 0 failures
      # while serving a lying mirrored header 200 and dispatched. An anchor that cannot move
      # under the mutation carries no information.
      #
      # Raising once separates them: header validation sees the fault, the core's later lookup
      # succeeds. So if the fault were swallowed, this request would be served rather than
      # refused -- which is exactly the mutant.
      defmodule FlakyCatalog do
        @behaviour BeamMCP.Catalog
        @impl true
        def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

        defp all_tools do
          case Process.put(:flaky_called, true) do
            nil ->
              raise Plug.BadRequestError

            true ->
              [
                %BeamMCP.ToolSpec{
                  name: :echo,
                  command_class: :observe,
                  mode: :read_only,
                  description: "Echo.",
                  input_schema: %{
                    "type" => "object",
                    "properties" => %{
                      "max_rows" => %{"type" => "integer", "x-mcp-header" => "maxRows"}
                    },
                    "additionalProperties" => true
                  }
                }
              ]
          end
        end
      end

      Process.delete(:flaky_called)
      o = opts(catalog: FlakyCatalog)

      # A header that LIES about the body value: 99 against a body of 42. If mirroring is
      # silently disabled by the swallowed fault, this is dispatched.
      body = call_body(%{"max_rows" => 42}) |> Map.put("id", 92)
      conn = post(body, call_headers([{"mcp-param-maxrows", "99"}]), o)

      assert conn.status == 500
      assert body!(conn)["error"]["code"] == -32_603

      # The echoed id is what proves this came from header validation and not from the core:
      # `authorize/1` faults before the body is read and answer `id: null`, and the commit that
      # returned the fault rather than throwing it did so precisely "so the id stays available".
      assert body!(conn)["id"] == 92
    end

    test "a host catalog that THROWS is answered with the id, not just rescued" do
      # host_call/1 has a `catch` as well as a `rescue`, and a mutant dropping the `catch`
      # survived the suite: the throw propagated to call/2's own catch, which answers with
      # `id: null`. Status and code were identical, so only the id moves under that mutation.
      defmodule ThrowingCatalog do
        @behaviour BeamMCP.Catalog
        @impl true
        def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

        defp all_tools do
          case Process.put(:throwing_called, true) do
            nil ->
              throw(:catalog_unavailable)

            true ->
              [
                %BeamMCP.ToolSpec{
                  name: :echo,
                  command_class: :observe,
                  mode: :read_only,
                  description: "Echo.",
                  input_schema: %{
                    "type" => "object",
                    "properties" => %{
                      "max_rows" => %{"type" => "integer", "x-mcp-header" => "maxRows"}
                    },
                    "additionalProperties" => true
                  }
                }
              ]
          end
        end
      end

      Process.delete(:throwing_called)
      body = call_body(%{"max_rows" => 42}) |> Map.put("id", 93)

      conn =
        post(
          body,
          call_headers([{"mcp-param-maxrows", "99"}]),
          opts(catalog: ThrowingCatalog)
        )

      assert conn.status == 500
      assert body!(conn)["error"]["code"] == -32_603
      assert body!(conn)["id"] == 93
    end

    test "a host authorize/1 returning a fault-shaped tuple is a contract violation, not a fault" do
      # The internal fault sentinel shares a value space with authorize/1's return, whose
      # contract is open. Tagged with the module and five wide so a host cannot collide with it
      # by accident; this pins that a host returning the OLD four-element shape is still handled
      # as "neither :ok nor {:error, _}" -- fail closed with 403, not read as an internal fault.
      o = opts(authorize: fn _conn -> {:host_fault, :error, %RuntimeError{message: "x"}, []} end)

      conn = post(call_body(%{}), call_headers([]), o)

      assert conn.status == 403
      assert body!(conn)["error"]["message"] == "Forbidden"
    end

    test "a fault-shaped tuple tagged with another module is not our sentinel either" do
      # The collision fix has two halves -- five elements AND the module tag -- and only the
      # width was pinned: relaxing both consumers to `{_mod, :host_fault, ...}` kept the suite
      # green. The tag is what makes the sentinel private, so it gets its own anchor.
      o =
        opts(
          authorize: fn _conn ->
            {SomeOtherModule, :host_fault, :error, %RuntimeError{message: "x"}, []}
          end
        )

      conn = post(call_body(%{}), call_headers([]), o)

      assert conn.status == 403
      assert body!(conn)["error"]["message"] == "Forbidden"
    end

    test "a host catalog returning a malformed spec answers with the request's id" do
      # ONE HOST BUG, ONE ENVELOPE. A host `catalog` that RAISES is answered by
      # `check_param_headers/4`'s fault branch and keeps the request's id; the same host
      # catalog returning MALFORMED DATA -- a spec-shaped map that is not a `%ToolSpec{}` --
      # used to raise `KeyError` on the `spec.input_schema` read one line later, escape to
      # `call/2`'s rescue and answer `id: null`. Measured before the fix, in
      # slice 002's record `probe-fault-ids.txt` (internal):
      #
      #   host catalog RAISES (header validation)   500  -32603  id=4242
      #   host catalog returns a malformed spec     500  -32603  id=nil
      #
      # Which envelope a host bug got was decided by which line it landed on. The id is the
      # ONLY thing that distinguishes the two routes, which is why it is what this asserts:
      # status and code are identical on both, so asserting those alone is an anchor that
      # cannot move.
      defmodule BadSpecCatalog do
        @behaviour BeamMCP.Catalog
        @impl true
        def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}
        defp all_tools, do: [%{name: :echo}]
      end

      body = call_body(%{}) |> Map.put("id", 4242)
      conn = post(body, call_headers([]), opts(catalog: BadSpecCatalog))

      assert conn.status == 500
      assert conn.resp_body != ""
      assert body!(conn)["error"]["code"] == -32_603
      assert body!(conn)["jsonrpc"] == "2.0"
      # The whole fix, in one assertion: this was `nil` before `spec.input_schema` and the
      # annotation walk moved inside `host_call/1`.
      assert body!(conn)["id"] == 4242
      # And the caller still learns nothing about the host's broken spec.
      assert body!(conn)["error"]["message"] == "Internal error"
      refute Map.has_key?(body!(conn)["error"], "data")
    end

    defmodule InvalidUtf8HeaderNameCatalog do
      @behaviour BeamMCP.Catalog
      @impl true
      def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

      defp all_tools do
        [
          %BeamMCP.ToolSpec{
            name: :echo,
            command_class: :observe,
            mode: :read_only,
            description: "Echo.",
            input_schema: %{
              "type" => "object",
              "properties" => %{
                "value" => %{"type" => "string", "x-mcp-header" => <<"X-", 0xFF, 0xFE>>}
              }
            }
          }
        ]
      end
    end

    test "an exception with no status of its own, raised in transport code, keeps the envelope" do
      # REPLACED, NOT DELETED -- the previous version of this comment said in terms that it must
      # be, and this is that replacement.
      #
      # This drives `call/2`'s rescue and `fault_response/4`'s ANSWER branch. With no cover
      # here, the mutant making `fault_response/4` ALWAYS re-raise serves a bodyless 500, which
      # is the precise failure this module exists to avoid.
      #
      # THE OLD INPUT IS GONE BECAUSE IT WAS FIXED. This test used to reach the branch through
      # invalid UTF-8 in `MCP-Protocol-Version`, echoed into `data.requested` -- an
      # unauthenticated caller turning its own 400 into a 500. `header_values/2` now refuses
      # such a value at the read, so that route is a clean 400 and can no longer anchor
      # anything. See "a header value that is not valid UTF-8 is refused, not reflected".
      #
      # THE NEW INPUT IS THE HOST'S BYTES, AND THAT IS THE POINT rather than a convenience: the
      # host declares `x-mcp-header` with invalid UTF-8, so `param_error/3` interpolates it into
      # a refusal message and `Jason.encode!` raises `Jason.EncodeError` inside `send_json/3` --
      # transport machinery, outside every inner rescue, no `:plug_status` of its own.
      #
      #   Plug.Exception.status(%Jason.EncodeError{}) == 500   <- hence the answer branch
      #
      # Unlike the old input, **500 is the correct answer here**: a schema this package cannot
      # encode is the host's bug, not the caller's, and the caller is told nothing about it.
      # So this anchor pins the branch on an input that does not also record a defect.
      #
      # A property with an unencodable annotation name is still a recorded gap -- the tool is
      # advertised and uncallable -- and it is filed in this slice's FINDINGS.md rather than
      # described here as filed.
      o = opts(catalog: InvalidUtf8HeaderNameCatalog)
      body = call_body(%{"value" => "x"}) |> Map.put("id", 4243)

      conn = post(body, call_headers([]), o)

      assert conn.status == 500
      # A body at all is half the point: the mutant that re-raises everything sends none.
      assert conn.resp_body != ""
      assert body!(conn)["error"]["code"] == -32_603
      assert body!(conn)["jsonrpc"] == "2.0"
      # The host's bytes do not reach the caller.
      refute conn.resp_body =~ "\xff"
      # `id: null` here is honest rather than desirable: `call/2`'s rescue spans the whole
      # request path and holds no decoded body to read an id from.
      assert body!(conn)["id"] == nil
    end

    # DELETED, AND THE GAP IS RECORDED RATHER THAN REFILLED WITH A STAND-IN.
    #
    # A test here used to assert that a status-carrying exception is re-raised, and it raised
    # from `authorize:` to do it. Both round-5 lanes found the same thing: `authorize/1` is the
    # HOST's, so that test pinned the very defect the tests above now fix, and a green suite
    # recorded the un-fixed half as correct. Its comment said the question was "filed, not
    # settled here"; `grep -rn -i filed` returned exactly one hit, the comment itself. Nothing
    # was filed. That is a claim of evidence that was never produced, which CONVENTIONS.md names
    # as the worst member of its family, so the test is deleted rather than reworded.
    #
    # It is still not replaced, because nothing in this suite can reach the re-raise.
    # `fault_response/4` is reached only from `call/2`'s rescue, and the only non-host code
    # under it that raises a status-carrying exception is the adapter's read path --
    # `Bandit.HTTPError` at 400 for a malformed transfer coding, `Plug.TimeoutError` at 408 for
    # a read timeout. `Plug.Test` produces neither: its `read_body/2` is a `:binary.part` of an
    # in-memory binary.
    #
    # WHAT IS AND IS NOT COVERED, measured rather than asserted -- the first version of this
    # comment named only half of what the deletion cost, and a lane measured the rest. The
    # numbers below were RE-MEASURED for slice 003 and then re-measured AGAIN, at 158 tests, on
    # the tree that actually ships. Both re-measurements were necessary: the first because the
    # fix for the lost request id moved the malformed-spec catalog off this branch and onto
    # `check_param_headers/4`'s, the second because a count belonging to the round that produced
    # it is a label rather than a measurement, which is the defect slice 002 round 7 found in a
    # table headed "on the tree that ships".
    #
    #   fault_response/4 ALWAYS re-raises   -> KILLED, 158 tests, 1 failure
    #     by "an exception with no status of its own, raised in transport code, keeps the
    #     envelope" ABOVE, which now reaches the branch through the invalid-UTF-8 reflection
    #     rather than through the malformed-spec catalog. That mutant serves a bodyless 500,
    #     which is the failure this module exists to avoid.
    #
    #   fault_response/4 NEVER re-raises    -> SURVIVES, 158 tests, 0 failures
    #     Still unpinned, and honestly so. Detecting it needs an exception with a non-500
    #     :plug_status raised by code that is NOT the host's -- which means the adapter's read
    #     path alone: Bandit.HTTPError at 400 for a malformed transfer coding, Plug.TimeoutError
    #     at 408 for a read timeout. Plug.Test produces neither; its read_body/2 is a
    #     :binary.part of an in-memory binary.
    #
    #   Both, twice, with their diffs against the pristine file:
    #     slice 003's record `mutation-round3.txt` (internal) and the per-mutant logs beside it.
    #
    # So the answer branch is pinned above and the re-raise branch is not. Closing the re-raise
    # branch needs a Bandit-backed test. Slice 003 stands one up for the `connection: close`
    # work and still does not close this, because the owner scoped the re-raise pin out of that
    # slice; it is recorded in slice 003's findings (internal) under "Open, recorded rather
    # than fixed", not described here as filed -- the last time this comment said something was
    # filed, grep found exactly one hit and it was the comment.
    #
    # SUPERSEDED, 2026-10-19 (appended; the record above stands). The re-raise branch no longer
    # exists. An adapter's exception, status-carrying or not, is handed back through
    # `adapter/1`'s tag before any rescue here sees it (the planted adapters below hold that),
    # so `fault_response/4` answers every exception that reaches it, and the "NEVER re-raises"
    # mutant has nothing left to mutate.

    test "an exception with no status of its own is still answered as -32603" do
      o = opts(dispatch: fn _, _, _ -> raise "ordinary fault" end)
      conn = post(call_body(%{}), call_headers([]), o)

      assert conn.status == 500
      assert body!(conn)["error"]["code"] == -32_603
    end

    test "a dispatch crash answers with the request's id, not nil" do
      # dispatch/3 keeps its own rescue inside call/2's precisely because it knows the id by
      # then. Nothing asserted that, so removing it would have silently downgraded every
      # dispatch-time crash to an unidentifiable error response.
      o = opts(dispatch: fn _, _, _ -> raise "ordinary fault" end)
      body = call_body(%{}) |> Map.put("id", 4242)

      conn = post(body, call_headers([]), o)

      assert body!(conn)["id"] == 4242
    end
  end

  # THE ADAPTER'S OWN EXCEPTIONS ARE THE ADAPTER'S. A planted adapter stands in for the case
  # `Plug.Test` cannot produce: its `read_body/2` is a `:binary.part` of an in-memory binary, so
  # nothing in this suite could make the adapter raise (the comment above records the cost: the
  # "fault_response NEVER re-raises" mutant survived for that reason; the branch it mutated is
  # gone, since an adapter's exception no longer reaches `fault_response/4`). Each planted adapter is
  # `Plug.Adapters.Test.Conn` with one callback replaced by a raise.
  #
  # Why it matters, measured: Bandit 1.13 raises `Bandit.HTTP2.Errors.StreamError` out of
  # `read_body` for a malformed HTTP/2 request. It carries no `:plug_status`, so `call/2`'s
  # rescue answered it 500 / -32603 and logged an error-level stacktrace, where Bandit's own
  # pipeline would have reset the stream. Who RAISED the exception decides whose answer it is,
  # not whether it carries a status.
  defmodule AdapterSignal do
    defexception message: "the adapter's own signal"
  end

  defmodule AdapterStatusSignal do
    defexception message: "the adapter's own 400", plug_status: 400
  end

  defmodule PlantedAdapter do
    @moduledoc false
    # `{raise_in, exception, inner_state}`: raise `exception` from callback `raise_in`, and
    # delegate everything else to Plug's test adapter with its own state.
    @behaviour Plug.Conn.Adapter
    alias Plug.Adapters.Test.Conn, as: T

    def wrap(%Plug.Conn{adapter: {T, state}} = conn, raise_in, exception),
      do: %{conn | adapter: {__MODULE__, {raise_in, exception, state}}}

    defp go({cb, exception, _}, cb, _fun), do: raise(exception)

    defp go({_, _, state} = s, _cb, fun) do
      case fun.(state) do
        {:ok, body, state} -> {:ok, body, put(s, state)}
        {:more, body, state} -> {:more, body, put(s, state)}
        {:ok, state} when is_map(state) -> {:ok, put(s, state)}
        other -> other
      end
    end

    defp put({cb, exception, _}, state), do: {cb, exception, state}

    @impl true
    def send_resp(s, st, h, b), do: go(s, :send_resp, &T.send_resp(&1, st, h, b))
    @impl true
    def read_req_body(s, o), do: go(s, :read_req_body, &T.read_req_body(&1, o))
    @impl true
    def send_file(s, st, h, p, o, l), do: go(s, :send_file, &T.send_file(&1, st, h, p, o, l))
    @impl true
    def send_chunked(s, st, h), do: go(s, :send_chunked, &T.send_chunked(&1, st, h))
    @impl true
    def chunk(s, b), do: go(s, :chunk, &T.chunk(&1, b))
    @impl true
    def inform(s, st, h), do: go(s, :inform, &T.inform(&1, st, h))
    @impl true
    def upgrade(s, p, o), do: go(s, :upgrade, &T.upgrade(&1, p, o))
    @impl true
    def push(s, p, h), do: go(s, :push, &T.push(&1, p, h))
    @impl true
    def get_peer_data({_, _, state}), do: T.get_peer_data(state)
    @impl true
    def get_sock_data({_, _, state}), do: T.get_sock_data(state)
    @impl true
    def get_ssl_data({_, _, state}), do: T.get_ssl_data(state)
    @impl true
    def get_http_protocol({_, _, state}), do: T.get_http_protocol(state)
  end

  describe "an exception the adapter raises goes back to the adapter as itself" do
    defp planted_post(raise_in, exception) do
      body = call_body(%{})

      conn =
        :post
        |> conn("/mcp", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")

      conn = Enum.reduce(call_headers([]), conn, fn {k, v}, c -> put_req_header(c, k, v) end)
      PlantedAdapter.wrap(conn, raise_in, exception)
    end

    # What the calling process logged while `fun` ran. `capture_log/2` hands every capture the
    # events of every process, so in an async run another module's errors land in it too (the
    # box leg of gate run 39324309977: readme_claims_test.exs's refused-schema line failed a
    # `refute log =~ "[error]"` here). This transport logs from the process that called it, which
    # in these tests is the test's own, so keeping that process's entries drops nothing it logs.
    defp own_log(fun) do
      me = "pid=#{:erlang.pid_to_list(self())} "

      [metadata: [:pid]]
      |> ExUnit.CaptureLog.capture_log(fun)
      |> String.split("\n")
      |> Enum.filter(&String.contains?(&1, me))
      |> Enum.join("\n")
    end

    # Returns the exception and stacktrace `HTTP.call/2` raised, and what it logged meanwhile.
    defp raised_by_call(conn) do
      parent = self()

      log =
        own_log(fn ->
          try do
            HTTP.call(conn, opts())
            send(parent, {:returned, :no_raise})
          rescue
            exception -> send(parent, {:raised, exception, __STACKTRACE__})
          end
        end)

      receive do
        {:raised, exception, stacktrace} -> {exception, stacktrace, log}
        {:returned, :no_raise} -> flunk("HTTP.call/2 answered instead of handing the error back")
      end
    end

    test "a read that raises with no status of its own is handed back unchanged, not answered as -32603" do
      planted = %AdapterSignal{message: "malformed, says the adapter"}
      {exception, stacktrace, log} = raised_by_call(planted_post(:read_req_body, planted))

      assert exception == planted
      # The original stacktrace, not a re-raise from inside this package: its top frame is
      # the planted adapter, where the exception was raised.
      assert {PlantedAdapter, _fun, _arity, _loc} = hd(stacktrace)
      refute log =~ "[error]", "the transport logged the adapter's error as a fault: " <> log
    end

    test "a read that raises with a status of its own is handed back too" do
      # A status-carrying exception raised by the adapter goes back through `adapter/1`'s tag
      # like any other: the adapter's pipeline answers it, not this one. (Before, such an
      # exception reached `fault_response/4`, whose re-raise branch nothing here could reach;
      # that branch no longer exists.)
      planted = %AdapterStatusSignal{}
      {exception, _stacktrace, log} = raised_by_call(planted_post(:read_req_body, planted))

      assert exception == planted
      refute log =~ "[error]"
    end

    test "a send that raises is handed back unchanged, and is not logged as a host fault" do
      # A response the adapter cannot send (on Bandit, a closed socket) is the adapter's to
      # report. Before, it surfaced through dispatch/3's host-fault branch and call/2's fault
      # branch: two error lines blaming the host's code and this one for the adapter's state.
      planted = %AdapterSignal{message: "the peer went away"}
      {exception, _stacktrace, log} = raised_by_call(planted_post(:send_resp, planted))

      assert exception == planted
      refute log =~ "[error]", "the adapter's send error was logged as a fault: " <> log
    end

    test "the host's own exceptions are still ours to answer, inside the envelope" do
      # The other side of the line: the rule is WHO raised it. A host dispatch that raises the
      # very same exception struct is a host fault, -32603 with the request's id, as before.
      o = opts(dispatch: fn _, _, _ -> raise AdapterSignal, "raised by the host" end)
      body = call_body(%{}) |> Map.put("id", 4244)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = post(body, call_headers([]), o)
          assert conn.status == 500
          assert body!(conn)["error"]["code"] == -32_603
          assert body!(conn)["id"] == 4244
        end)

      assert log =~ "raised by the host"
    end

    test "a host that throws the transport's private tag is still a host fault, and cannot choose the status" do
      # A review lane's probe: the tag that carries the adapter's exception is a constant term,
      # and a dispatch throwing it with Plug.BadRequestError got a bare adapter 400 with no
      # envelope. The host's code no longer runs anywhere a tag is passed on, so the throw is
      # just a throw out of the host: -32603 in the envelope, with the request's id.
      forged =
        {{HTTP, :adapter_raised}, %Plug.BadRequestError{}, []}

      o = opts(dispatch: fn _, _, _ -> throw(forged) end)
      body = call_body(%{}) |> Map.put("id", 4245)

      ExUnit.CaptureLog.capture_log(fn ->
        conn = post(body, call_headers([]), o)
        assert conn.status == 500
        assert body!(conn)["error"]["code"] == -32_603
        assert body!(conn)["id"] == 4245
      end)
    end

    test "a read timeout the adapter raises (status 408) is still answered by this transport, as its JSON-RPC 408" do
      # The one adapter exception this package answers itself: the whole-body deadline is its
      # contract (the drip tests hold it on a real listener over HTTP/1.1; this holds the branch
      # without a socket, so relaxing that one test cannot let the branch go unpinned).
      timeout = %Plug.TimeoutError{}
      assert Plug.Exception.status(timeout) == 408

      conn = planted_post(:read_req_body, timeout)

      log =
        own_log(fn ->
          conn = HTTP.call(conn, opts())
          assert conn.status == 408
          assert body!(conn)["error"]["code"] == -32_600
          assert body!(conn)["error"]["message"] =~ "Request body not received within"
        end)

      refute log =~ "[error]"
    end
  end

  describe ":authorize_body/2: the post-read hook, and the bytes it is handed" do
    # `authorize/1` runs before the body is read, which is what lets it refuse an
    # unauthenticated caller without buffering megabytes for them. The cost is that it cannot
    # see the body, so body-signature auth is structurally impossible through it. This hook is
    # additive and optional; `authorize/1` is untouched.

    # A raw-binary POST. `post/3` above encodes a map with `Jason.encode!`, which would destroy
    # exactly the property under test, so this helper sends bytes.
    defp post_raw(raw, headers, o) do
      conn =
        :post
        |> conn("/mcp", raw)
        |> put_req_header("content-type", "application/json")

      conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
      HTTP.call(conn, o)
    end

    # Deliberately not what `Jason.encode!` produces: padded spaces, a newline, and `params`
    # written before `id`. Any decode/re-encode round trip normalises all three, so a hook
    # receiving this unchanged proves it was handed the client's bytes.
    @odd_body ~s({"jsonrpc":"2.0" ,  "method":"tools/call",\n  "params":{"name":"echo","arguments":{}, "_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}, "id":7})

    test "the hook receives the request body byte-identically, not a re-encoding" do
      # THE POINT OF THIS TEST. A signature covers bytes. A hook handed
      # `Jason.encode!(Jason.decode!(body))` rejects every correct signature and presents as a
      # fault in the host's cryptography rather than in this transport. Demonstrated red before
      # it passed, by making the call site do exactly that -- see
      # slice 007's findings (internal) for the failure output.
      me = self()

      o =
        opts(
          authorize_body: fn _conn, body ->
            send(me, {:body_seen, body})
            :ok
          end
        )

      conn = post_raw(@odd_body, call_headers([]), o)

      assert_receive {:body_seen, seen}
      assert seen == @odd_body

      # Stated as an effect rather than trusted from the equality above: the bytes a round trip
      # would have produced are a DIFFERENT binary, so the assertion has something to fail on.
      refute seen == Jason.encode!(Jason.decode!(@odd_body))
      assert conn.status == 200
    end

    test "init/1 refuses an :authorize_body of the wrong arity" do
      # At startup, not at the first signed request. A host that mis-wires this should not
      # learn about it from a 500 in production.
      assert_raise ArgumentError, ~r/:authorize_body option must be a 2-arity function/, fn ->
        opts(authorize_body: fn _conn -> :ok end)
      end
    end

    test "absent, the hook is skipped and nothing changes" do
      assert post(call_body(%{})).status == 200
    end

    test "a passing check allows execution; a failing check refuses" do
      me = self()
      dispatched = fn n, a, _o -> send(me, {:dispatched, n}) && {:ok, a} end

      pass = opts(dispatch: dispatched, authorize_body: fn _c, _b -> :ok end)
      assert post(call_body(%{}), call_headers([]), pass).status == 200
      assert_receive {:dispatched, :echo}

      fail = opts(dispatch: dispatched, authorize_body: fn _c, _b -> {:error, :bad_signature} end)
      conn = post(call_body(%{}), call_headers([]), fail)

      assert conn.status == 403
      # The refusal is not merely a status: the tool must not have run.
      refute_receive {:dispatched, _}, 50
    end

    test "the refusal leaks nothing about why to the caller" do
      # Same rule as `authorize/1`: the reason goes to the log, never to the caller. A client
      # that can tell "no signature" from "bad signature" has been handed an oracle.
      secret = "SIGNATURE_MISMATCH_FOR_KEY_42"
      o = opts(authorize_body: fn _c, _b -> {:error, secret} end)

      conn = post(call_body(%{}), call_headers([]), o)

      assert conn.status == 403
      refute conn.resp_body =~ secret
      refute body!(conn)["error"] |> Map.has_key?("data")
      assert body!(conn)["error"]["message"] == "Forbidden"

      for {_k, v} <- conn.resp_headers do
        refute v =~ secret
      end
    end

    test "a hook that raises is a host fault, answered as 500 and told to nobody" do
      o = opts(authorize_body: fn _c, _b -> raise "hook exploded: KEY_MATERIAL" end)
      conn = post(call_body(%{}), call_headers([]), o)

      assert conn.status == 500
      assert body!(conn)["error"]["code"] == -32_603
      refute conn.resp_body =~ "KEY_MATERIAL"
    end

    test "a post-read refusal does NOT close the connection" do
      # Decision (c). The seven PRE-read refusal sites close, because the body is still on the
      # wire and the adapter would drain it. Here the body is already read: the connection is
      # clean and an ordinary response is possible. `before_body/2`'s comment pins the
      # invariant in both directions, and closing here would break it rather than honour it.
      o = opts(authorize_body: fn _c, _b -> {:error, :nope} end)
      conn = post(call_body(%{}), call_headers([]), o)

      assert conn.status == 403

      refute Enum.any?(conn.resp_headers, fn {k, v} ->
               k == "connection" and String.downcase(v) == "close"
             end)
    end
  end

  describe "a header value that is not valid UTF-8 is refused, not reflected" do
    # THE RED FOR THE THIRD DEFECT. Invalid UTF-8 in `MCP-Protocol-Version` was echoed into
    # the refusal's `data.requested`; `Jason.encode!` then raised inside `send_json/3`, outside
    # every inner rescue, and `call/2`'s rescue turned the caller's own 400 into a 500 with an
    # error-level stacktrace in the host's log. Unauthenticated and attacker-reachable.
    #
    # DERIVATION of the population, so a new echo site inherits the fix rather than needing a
    # new finding:
    #
    #   $ grep -nE '"(requested|received|name|value|detail)" =>|header_error\(|param_error\(' \
    #       lib/beam_mcp/transport/http.ex
    #
    # returned one site embedding CALLER-controlled bytes -- `"requested" => unsupported`, the
    # raw header values. Every other site interpolates a compile-time header NAME or a
    # host-authored schema property. All six header reads route through `header_values/2`, so
    # that function is where the class is closed, not the echo site.
    test "invalid UTF-8 in MCP-Protocol-Version is a 400 that reflects nothing" do
      invalid_utf8 = <<"1.0-", 0xFF, 0xFE>>
      refute String.valid?(invalid_utf8)

      body = call_body(%{}) |> Map.put("id", 4243) |> Map.delete("_meta")

      conn =
        post(body, [{@hdr, invalid_utf8}, {"mcp-method", "tools/call"}, {"mcp-name", "echo"}])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
      # The bytes are NOT reflected: that is the whole defect, not an incidental detail.
      refute conn.resp_body =~ "\xff"
      refute Map.has_key?(body!(conn)["error"], "data")
      # From 1.0.2 it is refused before the hooks and so before the body is read: no id.
      assert body!(conn)["id"] == nil
    end

    test "the refusal covers every header the transport reads, not just the version header" do
      # `header_values/2` is the one path; a second header proves the fix is not site-local.
      invalid_utf8 = <<"ec", 0xFF, "ho">>
      refute String.valid?(invalid_utf8)

      body = call_body(%{}) |> Map.put("id", 99) |> Map.delete("_meta")

      conn =
        post(body, [
          {@hdr, "2026-07-28"},
          {"mcp-method", "tools/call"},
          {"mcp-name", invalid_utf8}
        ])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
      refute conn.resp_body =~ "\xff"
    end
  end

  describe "methods the modern revision removed are not reachable over HTTP" do
    test "initialize, notifications/initialized and ping are all method-not-found" do
      # The transport stamps every request as `2026-07-28`, and that revision deleted the
      # handshake. `initialize` was nevertheless served by the legacy handler and answered
      # `protocolVersion: "2025-11-25"` with HTTP 200 -- an HTTP caller could open a handshake
      # the declared revision does not have and be told a different revision's version number,
      # while the README said `initialize` was not implemented.
      for method <- ["initialize", "ping"] do
        conn = post(msg(method))

        assert conn.status == 404, "#{method} was served"
        assert body!(conn)["error"]["code"] == -32_601
        refute conn.resp_body =~ "2025-11-25"
      end
    end

    test "the notification form of the handshake is not served either" do
      notification = %{
        "jsonrpc" => "2.0",
        "method" => "notifications/initialized",
        "params" => %{"_meta" => %{@vkey => @modern}}
      }

      conn = post(notification, [{@hdr, @modern}, {"mcp-method", "notifications/initialized"}])

      # 202, because JSON-RPC forbids answering a notification and the HTTP status is the only
      # answer available -- but it is accepted-and-discarded at the transport, never handed to
      # the core, so it cannot open a handshake the declared revision does not have.
      assert conn.status == 202
      assert conn.resp_body == ""
    end
  end

  describe "an integer body value is compared as an integer, not through a float" do
    # The spec's SHOULD -- "servers SHOULD compare the header value and the body value
    # numerically rather than as strings (e.g., `42.0` and `42` are considered equal)" -- was
    # implemented as `Float.parse(header) == body * 1.0`. Erlang integers are arbitrary
    # precision and floats are not, so that expression is neither total nor injective. Both
    # halves are pinned here. From 1.0.2 the comparison is of the integer's decimal string,
    # the spelling the specification has a client write, which is total and exact too.

    test "a body integer beyond the float range is refused, not crashed into a 500" do
      # `body * 1.0` raises ArithmeticError above ~1.8e308, which JSON expresses in 310
      # characters. Reached through a mirrored integer parameter. (Until 1.0.2 it was also
      # reached through `_meta` protocolVersion, compared before any catalog lookup; a version
      # that is not a string is now refused before it is compared with anything, below.)
      huge = String.to_integer(String.duplicate("9", 400))

      conn =
        post(call_body(%{"max_rows" => huge}), call_headers([{"mcp-param-maxrows", "1"}]))

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020

      body = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/list",
        "params" => %{"_meta" => %{@vkey => huge}}
      }

      conn = post(body, [{@hdr, "1"}, {"mcp-method", "tools/list"}])

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_602
    end

    test "a header naming a different integer above 2^53 is refused" do
      # Above 2^53 the integer-to-double map is not injective: 9007199254740993 and
      # 9007199254740992 are distinct integers and one float. Comparing through `* 1.0` makes
      # `Mcp-Param-{Name}` accept a header that names a different number than the body -- which
      # is the exact disagreement the header exists to prevent.
      me = self()
      o = opts(dispatch: fn n, a, _ -> send(me, {:dispatched, n, a}) && {:ok, a} end)
      body = call_body(%{"max_rows" => 9_007_199_254_740_993})

      conn = post(body, call_headers([{"mcp-param-maxrows", "9007199254740992"}]), o)

      assert conn.status == 400
      assert body!(conn)["error"]["code"] == -32_020
      refute_receive {:dispatched, _, _}, 50
    end

    test "the header of an integer is its decimal string, and 42.0 is not" do
      # Until 1.0.2 `42.0` and `42.000` were served for the body's 42 (the SHOULD above). A
      # value then had as many header spellings as zeros, and the hook that decides on the
      # header could not be handed one without the tool's schema. A client that follows
      # Value Encoding writes `42`.
      body = call_body(%{"max_rows" => 42})

      assert post(body, call_headers([{"mcp-param-maxrows", "42"}])).status == 200
      assert post(body, call_headers([{"mcp-param-maxrows", "42.0"}])).status == 400
      assert post(body, call_headers([{"mcp-param-maxrows", "42.000"}])).status == 400
    end

    test "a header that is not a numeric literal does not match an integer body value" do
      body = call_body(%{"max_rows" => 42})

      # `" 42"` and `"42 "` were here and are gone: measured against a real Bandit listener, an
      # HTTP/1 parser strips leading OWS, so `" 42"` cannot arrive as a distinct spelling and the
      # row pinned Plug.Test rather than the grammar. `"42 "` does survive the parser, but both
      # belong to a socket-level probe rather than to this one.
      #
      # `"042"` and `"0042"` are here because they were the hole: the comment beside the regex
      # called it JSON's grammar and JSON forbids leading zeros, while the regex admitted them.
      for header <- ["0x2A", "4_2", "", "42abc", "+42", "042", "0042", "00000000000000042"] do
        conn = post(body, call_headers([{"mcp-param-maxrows", header}]))

        assert conn.status == 400,
               "#{inspect(header)} is not a spelling of 42 and must not match it"
      end
    end
  end

  describe "an x-mcp-header annotation the specification forbids is the host's fault" do
    # "x-mcp-header MUST only be applied to parameters with primitive types (integer, string,
    # boolean)" -- quoted in this module's own comment at http.ex:439-441, beside a catch-all
    # that assumed it rather than checking it.
    #
    # A host that annotates a `number` has made an easy mistake: the spec names `integer`, and
    # JSON Schema's neighbouring type is `number`. What the transport did with it was refuse
    # every call to that tool, in both directions -- omit the header and it is "required: the
    # body carries a value to mirror", supply one and it "does not match the corresponding
    # request body value" -- so the tool is advertised in tools/list, is permanently uncallable,
    # and the 400 blames the caller for the host's schema.

    defmodule FloatAnnotationCatalog do
      @behaviour BeamMCP.Catalog
      @impl true
      def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

      defp all_tools do
        [
          %BeamMCP.ToolSpec{
            name: :echo,
            command_class: :observe,
            mode: :read_only,
            description: "Echo.",
            input_schema: %{
              "type" => "object",
              "properties" => %{"ratio" => %{"type" => "number", "x-mcp-header" => "Ratio"}}
            }
          }
        ]
      end
    end

    defmodule ObjectAnnotationCatalog do
      @behaviour BeamMCP.Catalog
      @impl true
      def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

      defp all_tools do
        [
          %BeamMCP.ToolSpec{
            name: :echo,
            command_class: :observe,
            mode: :read_only,
            description: "Echo.",
            input_schema: %{
              "type" => "object",
              "properties" => %{
                "obj" => %{
                  "type" => "object",
                  "x-mcp-header" => "Obj",
                  "properties" => %{"k" => %{"type" => "string"}}
                }
              }
            }
          }
        ]
      end
    end

    test "an annotated `number` property is answered as a host fault, not as the caller's error" do
      me = self()

      o =
        opts(
          catalog: FloatAnnotationCatalog,
          dispatch: fn n, a, _ -> send(me, {:dispatched, n, a}) && {:ok, a} end
        )

      body = call_body(%{"ratio" => 1.5})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = post(body, call_headers([{"mcp-param-ratio", "1.5"}]), o)

          assert conn.status == 500,
                 "a schema the specification forbids is the host's bug. Refusing the caller " <>
                   "with 400 tells them to fix a header they wrote correctly, and no header " <>
                   "they can write will ever satisfy it."

          assert body!(conn)["error"]["code"] == -32_603
          assert body!(conn)["error"]["message"] == "Internal error"

          # The caller learns nothing about the host's schema: not the property, not the
          # annotation name, not the value they sent.
          refute conn.resp_body =~ "ratio"
          refute conn.resp_body =~ "Ratio"
          refute conn.resp_body =~ "1.5"
        end)

      # The diagnosis goes where the party who can fix it will see it.
      assert log =~ "Ratio"
      assert log =~ "echo"

      refute_receive {:dispatched, _, _}, 50
    end

    test "the refusal does not depend on the caller sending the header" do
      # Both directions were closed before, and both must now land on the same answer: the
      # verdict is a property of the SCHEMA, so it cannot depend on what the caller sent.
      o = opts(catalog: FloatAnnotationCatalog)

      ExUnit.CaptureLog.capture_log(fn ->
        assert post(call_body(%{"ratio" => 1.5}), call_headers([]), o).status == 500
      end)
    end

    test "an annotated `object` property is the same fault" do
      o = opts(catalog: ObjectAnnotationCatalog)

      ExUnit.CaptureLog.capture_log(fn ->
        conn = post(call_body(%{"obj" => %{"k" => "v"}}), call_headers([]), o)

        assert conn.status == 500
        assert body!(conn)["error"]["code"] == -32_603
      end)
    end

    test "a property with no declared type is left alone" do
      # The scope limit, pinned so it cannot be widened by accident. A property carrying no
      # "type" cannot be judged from the schema, and judging it on the caller's VALUE instead
      # would turn a caller sending the wrong shape into a host fault -- the wrong side of the
      # boundary, and the mistake this fix exists to stop making in the other direction.
      defmodule UntypedAnnotationCatalog do
        @behaviour BeamMCP.Catalog
        @impl true
        def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

        defp all_tools do
          [
            %BeamMCP.ToolSpec{
              name: :echo,
              command_class: :observe,
              mode: :read_only,
              description: "Echo.",
              input_schema: %{
                "type" => "object",
                "properties" => %{"loose" => %{"x-mcp-header" => "Loose"}}
              }
            }
          ]
        end
      end

      o = opts(catalog: UntypedAnnotationCatalog)
      body = call_body(%{"loose" => "v"})

      assert post(body, call_headers([{"mcp-param-loose", "v"}]), o).status == 200
      assert post(body, call_headers([{"mcp-param-loose", "other"}]), o).status == 400

      # An integer sent for it has one header spelling, the decimal one, as an integer has
      # for a parameter declared `integer`.
      number = call_body(%{"loose" => 42})
      assert post(number, call_headers([{"mcp-param-loose", "42"}]), o).status == 200

      for spelling <- ["42.0", "42.00", "042", "+42"] do
        assert post(number, call_headers([{"mcp-param-loose", spelling}]), o).status == 400
      end

      zero = call_body(%{"loose" => 0})
      assert post(zero, call_headers([{"mcp-param-loose", "0"}]), o).status == 200
      assert post(zero, call_headers([{"mcp-param-loose", "-0"}]), o).status == 400
    end
  end

  describe "x-mcp-header values MUST be case-insensitively unique" do
    # Found by the round-4 security lane on slice 002, filed and not fixed then.
    # `annotations/2` accumulated into a map keyed by `String.downcase(name)`, so two properties
    # annotated `Dup` and `DUP` produced ONE entry: `Map.put` dropped a sibling and `Map.merge`
    # let a nested annotation overwrite an outer one. The lane's exploit, against a live Bandit:
    #
    #     $ curl ... -H 'Mcp-Param-Dup: B' \
    #         --data-binary '{...,"arguments":{"alpha":"A","beta":"B"}}'
    #     {"id":1,...,"structuredContent":{"alpha":"A","beta":"B"}}
    #     HTTP 200
    #
    # `beta` was mirrored and checked; `alpha` carried a value, was annotated, had no header,
    # and passed -- so the MUST at `check_param_headers` was not enforced for it. Which of the
    # two survived depended on map iteration order, so it was not predictable from reading the
    # schema.

    defmodule CollidingCatalog do
      @behaviour BeamMCP.Catalog
      @impl true
      def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

      defp all_tools do
        [
          %BeamMCP.ToolSpec{
            name: :collide,
            command_class: :observe,
            mode: :read_only,
            description: "Collide.",
            input_schema: %{
              "type" => "object",
              "properties" => %{
                "alpha" => %{"type" => "string", "x-mcp-header" => "Dup"},
                "beta" => %{"type" => "string", "x-mcp-header" => "DUP"}
              }
            }
          }
        ]
      end
    end

    defmodule NestedCollisionCatalog do
      @behaviour BeamMCP.Catalog
      @impl true
      def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

      defp all_tools do
        [
          %BeamMCP.ToolSpec{
            name: :collide,
            command_class: :observe,
            mode: :read_only,
            description: "Collide.",
            input_schema: %{
              "type" => "object",
              "properties" => %{
                "alpha" => %{"type" => "string", "x-mcp-header" => "Dup"},
                "outer" => %{
                  "type" => "object",
                  "properties" => %{
                    "inner" => %{"type" => "string", "x-mcp-header" => "dup"}
                  }
                }
              }
            }
          }
        ]
      end
    end

    defp collide_body(args) do
      msg("tools/call", %{"params" => %{"name" => "collide", "arguments" => args}})
    end

    defp collide_headers(extra) do
      [{@hdr, @modern}, {"mcp-method", "tools/call"}, {"mcp-name", "collide"}] ++ extra
    end

    test "two properties whose annotations collide are a host fault, not a caller error" do
      me = self()

      o =
        opts(
          catalog: CollidingCatalog,
          dispatch: fn n, a, _ -> send(me, {:dispatched, n, a}) && {:ok, a} end
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn =
            post(
              collide_body(%{"alpha" => "A", "beta" => "B"}),
              collide_headers([{"mcp-param-dup", "B"}]),
              o
            )

          assert conn.status == 500,
                 "one header cannot mirror two properties. Enforcing both against it refuses " <>
                   "a caller who wrote the header exactly as tools/list advertised, and " <>
                   "enforcing one of them serves a weaker contract than was advertised. The " <>
                   "definition is invalid and the host is the party who can fix it."

          assert body!(conn)["error"]["code"] == -32_603
          refute conn.resp_body =~ "Dup"
          refute conn.resp_body =~ "alpha"
        end)

      assert log =~ "Dup"
      assert log =~ "DUP"
      assert log =~ "collide"

      # The half the lane's exploit measured: neither property is served unchecked.
      refute_receive {:dispatched, _, _}, 50
    end

    test "the collision is refused however the caller writes the header, or omits it" do
      # The verdict is a property of the schema. A caller who supplies both spellings, or
      # neither, gets the same answer -- otherwise the check is being decided by the request.
      o = opts(catalog: CollidingCatalog)
      body = collide_body(%{"alpha" => "A", "beta" => "B"})

      ExUnit.CaptureLog.capture_log(fn ->
        assert post(body, collide_headers([]), o).status == 500
        assert post(body, collide_headers([{"mcp-param-dup", "A"}]), o).status == 500

        assert post(body, collide_headers([{"mcp-param-dup", "A"}, {"mcp-param-dup", "B"}]), o).status ==
                 500
      end)
    end

    test "a nested annotation colliding with an outer one is the same fault" do
      # This is the `Map.merge` half rather than the `Map.put` half: the nested walk's result
      # was merged over the accumulator, so a nested annotation silently won.
      o = opts(catalog: NestedCollisionCatalog)

      ExUnit.CaptureLog.capture_log(fn ->
        conn =
          post(
            collide_body(%{"alpha" => "A", "outer" => %{"inner" => "B"}}),
            collide_headers([{"mcp-param-dup", "B"}]),
            o
          )

        assert conn.status == 500
      end)
    end

    test "two DIFFERENT annotation names on one tool are not a collision" do
      # The control. A check that refused every tool with more than one annotated parameter
      # would pass all three tests above and break the mechanism entirely -- and the standard
      # catalog this file uses has three annotations, so this is asserted rather than assumed.
      assert post(
               call_body(%{"region" => "eu-west1"}),
               call_headers([{"mcp-param-region", "eu-west1"}])
             ).status ==
               200
    end
  end

  describe "Content-Type and Content-Encoding are read, before the body" do
    # Until 1.0.2 neither header was read: a `tools/call` sent as `text/plain`, or marked
    # `content-encoding: gzip` over plain JSON, was answered 200 and the tool ran. A hop in
    # front that inspects the bodies it is told are JSON inspected none of those. The body is
    # read as UTF-8 JSON and as nothing else, so a request that says it is something else is
    # refused with 415 before the body is read.

    # Headers as given, repeats included: `put_req_header/3` would keep one value a name.
    defp typed_post(headers, o \\ nil, body \\ nil) do
      message = msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}})
      conn = conn(:post, "/mcp", body || Jason.encode!(message))
      # The test's own Content-Type lines, or none: the standard one is taken out first.
      std = Enum.reject(std_headers(message), &match?({"content-type", _}, &1))
      conn = %{conn | req_headers: std ++ headers}
      HTTP.call(conn, o || watched())
    end

    defp watched(extra \\ []) do
      parent = self()

      opts(
        [
          dispatch: fn _n, a, _o ->
            send(parent, :dispatched)
            {:ok, a}
          end,
          authorize: fn _conn ->
            send(parent, :asked)
            :ok
          end
        ] ++ extra
      )
    end

    test "a Content-Type that is not application/json is 415, and nothing after it happens" do
      for value <- [
            "text/plain",
            "text/plain; charset=utf-8",
            "application/x-www-form-urlencoded",
            "multipart/form-data; boundary=x",
            "application/octet-stream",
            "application/json-rpc",
            "application/jsonx",
            "application/vnd.api+json",
            "xapplication/json",
            "application/json; charset=utf-16",
            "application/json; charset=iso-8859-1",
            "application/json; charset=utf-8; charset=utf-16",
            "application/json; charset=utf-16; charset=utf-8",
            "application/json; version=2",
            "application/json;",
            "application/json, text/plain",
            "application/json text/plain",
            "*/*",
            ""
          ] do
        conn = typed_post([{"content-type", value}])

        assert conn.status == 415, "#{inspect(value)} was answered #{conn.status}"
        assert %{"id" => nil, "error" => %{"code" => -32_600, "message" => text}} = body!(conn)
        assert text =~ "Content-Type"
        assert get_resp_header(conn, "accept") == ["application/json"]
        assert get_resp_header(conn, "connection") == ["close"]
        refute_received :dispatched
        refute_received :asked
      end
    end

    test "application/json is served, in the spellings that mean it and only it" do
      for value <- [
            "application/json",
            "Application/JSON",
            "application/json; charset=utf-8",
            "application/json;charset=UTF-8",
            "application/json ; charset=\"utf-8\"",
            " application/json\t"
          ] do
        conn = typed_post([{"content-type", value}])
        assert conn.status == 200, "#{inspect(value)} was answered #{conn.status}"
        assert_received :dispatched
      end
    end

    test "a request with no Content-Type is 415 by default, and nothing after it happens" do
      conn = typed_post([])
      assert get_req_header(conn, "content-type") == []
      assert conn.status == 415
      assert %{"id" => nil, "error" => %{"code" => -32_600, "message" => text}} = body!(conn)
      assert text =~ "Content-Type"
      assert get_resp_header(conn, "accept") == ["application/json"]
      assert get_resp_header(conn, "connection") == ["close"]
      refute_received :dispatched
      refute_received :asked
    end

    test "allow_missing_content_type: true serves a request with no Content-Type, and only that" do
      allowing = watched(allow_missing_content_type: true)

      conn = typed_post([], allowing)
      assert conn.status == 200
      assert_received :dispatched

      # The option admits the absence, not another media type or a second line.
      for headers <- [
            [{"content-type", "text/plain"}],
            [{"content-type", "application/json"}, {"content-type", "application/json"}]
          ] do
        assert typed_post(headers, allowing).status == 415
        refute_received :dispatched
      end

      # And the option is the Plug's: it does not reach the server's new/1.
      refute Keyword.has_key?(allowing.server_opts, :allow_missing_content_type)
    end

    test "allow_missing_content_type takes true or false, and nothing else, at init" do
      for bad <- [nil, "true", 1, :yes] do
        e = assert_raise ArgumentError, fn -> watched(allow_missing_content_type: bad) end
        assert e.message =~ ":allow_missing_content_type"
      end

      assert watched(allow_missing_content_type: false).allow_missing_content_type == false
      assert watched().allow_missing_content_type == false
    end

    test "two Content-Type lines are 415, whatever each says" do
      json = {"content-type", "application/json"}

      for lines <- [[json, json], [json, {"content-type", "text/plain"}]] do
        conn = typed_post(lines)
        assert conn.status == 415
        refute_received :dispatched
      end
    end

    test "a Content-Type that is not UTF-8 is 415, and is not written into the answer" do
      conn = typed_post([{"content-type", <<"application/json; x=", 0xFF, 0xFE>>}])
      assert conn.status == 415
      assert String.valid?(conn.resp_body)
      assert body!(conn)["error"]["code"] == -32_600
    end

    test "the refusal says nothing of what the header held" do
      conn = typed_post([{"content-type", "text/x-secret-canary"}])
      assert conn.status == 415
      refute conn.resp_body =~ "canary"
    end

    test "a Content-Encoding is 415, over a plain body and over a body it describes" do
      json = {"content-type", "application/json"}
      plain = nil
      message = msg("tools/call", %{"params" => %{"name" => "echo", "arguments" => %{}}})
      gzipped = :zlib.gzip(Jason.encode!(message))

      for value <- [
            "gzip",
            "GZIP",
            "br",
            "deflate",
            "zstd",
            "identity, gzip",
            "gzip, identity",
            "x",
            ""
          ],
          body <- [plain, gzipped] do
        conn = typed_post([json, {"content-encoding", value}], nil, body)

        assert conn.status == 415, "#{inspect(value)} was answered #{conn.status}"
        assert %{"id" => nil, "error" => %{"code" => -32_600, "message" => text}} = body!(conn)
        assert text =~ "Content-Encoding"
        assert get_resp_header(conn, "accept-encoding") == ["identity"]
        assert get_resp_header(conn, "connection") == ["close"]
        refute_received :dispatched
        refute_received :asked
      end

      # Two lines, one of them a coding.
      conn = typed_post([json, {"content-encoding", "identity"}, {"content-encoding", "gzip"}])
      assert conn.status == 415
      refute_received :dispatched
    end

    test "identity is no coding, and is served" do
      json = {"content-type", "application/json"}

      for lines <- [
            [{"content-encoding", "identity"}],
            [{"content-encoding", "Identity"}],
            [{"content-encoding", " identity "}],
            [{"content-encoding", "identity"}, {"content-encoding", "identity"}]
          ] do
        conn = typed_post([json | lines])
        assert conn.status == 200, "#{inspect(lines)} was answered #{conn.status}"
        assert_received :dispatched
      end
    end

    test "the order: a wrong method is 405 and a chunked body 411 before the type is looked at" do
      conn =
        HTTP.call(conn(:put, "/mcp", "x") |> put_req_header("content-type", "text/plain"), opts())

      assert conn.status == 405

      conn = typed_post([{"content-type", "text/plain"}, {"transfer-encoding", "chunked"}])
      assert conn.status == 411
    end
  end

  describe "the methods of a session are not methods here" do
    # `shutdown` and `exit` end a stdio loop. Over HTTP there is no loop and no session: the
    # core's state lives for one request. Until 1.0.2 `shutdown` was answered 200 with a
    # modern result all the same, and `exit` carrying an id was answered 202 with no body.

    defmodule Watch do
      # A server module that reports every message it is handed, then lets the core answer.
      def new(opts), do: BeamMCP.Server.new(opts)

      def handle_message(state, message) do
        send(:persistent_term.get({__MODULE__, :test}), {:handed, message["method"]})
        BeamMCP.Server.handle_message(state, message)
      end
    end

    setup do
      :persistent_term.put({Watch, :test}, self())
      :ok
    end

    test "shutdown and exit with an id are method-not-found, with a body" do
      for method <- ["shutdown", "exit"] do
        conn = post(msg(method), nil, opts(server: Watch))

        assert conn.status == 404, "#{method} was answered #{conn.status}"
        assert %{"id" => 1, "error" => %{"code" => -32_601}} = body!(conn)
        refute conn.resp_body =~ "resultType"
        refute_received {:handed, _}
      end
    end

    test "exit as a notification is accepted and discarded, never handed to the server" do
      for headers <- [[{@hdr, @modern}], [{@hdr, @modern}, {"mcp-method", "exit"}]] do
        conn = post(%{"jsonrpc" => "2.0", "method" => "exit"}, headers, opts(server: Watch))
        assert conn.status == 202
        assert conn.resp_body == ""
        refute_received {:handed, _}
      end
    end

    # The rule that holds the list: a method whose clause in the core changes the state it
    # is handed has nothing to change here. Read from the core's source, so a clause added
    # later is held to it.
    defp state_changing_methods do
      {:ok, ast} = "lib/beam_mcp/server.ex" |> File.read!() |> Code.string_to_quoted()

      {_ast, methods} =
        Macro.prewalk(ast, [], fn
          {:def, _, [head, [do: body]]} = node, acc ->
            if changes_state?(body), do: {node, method_of(head) ++ acc}, else: {node, acc}

          node, acc ->
            {node, acc}
        end)

      Enum.uniq(methods)
    end

    defp changes_state?(body) do
      {_body, found} =
        Macro.prewalk(body, false, fn
          {:%{}, _, [{:|, _, [{:state, _, _} | _]}]} = node, _ -> {node, true}
          node, found -> {node, found}
        end)

      found
    end

    defp method_of(head) do
      {_head, found} =
        Macro.prewalk(head, [], fn
          {"method", method} = node, acc when is_binary(method) -> {node, [method | acc]}
          node, acc -> {node, acc}
        end)

      found
    end

    test "every method whose clause in the core changes the state is refused before the server" do
      methods = state_changing_methods()

      # The census sees the four it is known to hold; an empty or short reading is a broken
      # census, not a clean one.
      assert Enum.sort(methods) ==
               ["exit", "initialize", "notifications/initialized", "shutdown"]

      for method <- methods do
        conn = post(msg(method), nil, opts(server: Watch))
        assert conn.status == 404, "#{method} was answered #{conn.status}"
        assert body!(conn)["error"]["code"] == -32_601

        notification = %{"jsonrpc" => "2.0", "method" => method}
        conn = post(notification, [{@hdr, @modern}], opts(server: Watch))
        assert conn.status == 202
        refute_received {:handed, _}
      end
    end

    test "the control: a method that is served is handed to the server" do
      conn = post(msg("tools/list"), nil, opts(server: Watch))
      assert conn.status == 200
      assert_received {:handed, "tools/list"}
    end
  end
end
