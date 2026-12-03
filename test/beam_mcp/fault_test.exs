# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.FaultTest do
  @moduledoc """
  What this package writes to a log about a fault in the host's code: one line, bounded, that
  says what the fault is and not the data it happened on.

  Until 1.0.2 a fault was written with `Exception.format/3`. The stacktrace had its arguments
  removed; the reason did not. A tool that raised with its argument in the message let a
  client put line breaks and its own text into the host's log, and on stdio into standard
  error, which an MCP client application often shows to its own model. An exit out of
  `GenServer.call(pid, {:check, conn})` in `authorize/1` wrote the call's arguments, the
  `Authorization` header among them.

  Not async: stdio is driven through the group leader, and the log is captured.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test, only: [conn: 3]

  alias BeamMCP.Boundary
  alias BeamMCP.Fault
  alias BeamMCP.Transport.HTTP
  alias BeamMCP.Transport.Stdio

  @secret "SECRET-hunter2"
  @meta %{
    "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }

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
            description: "Echo.",
            input_schema: %{
              "type" => "object",
              "properties" => %{"text" => %{"type" => "string"}},
              "additionalProperties" => false
            }
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  defp frames, do: [{__MODULE__, :here, 2, [file: ~c"test/fault_test.exs", line: 7]}]

  defp one_line?(text),
    do: not String.contains?(text, ["\n", "\r", "\u2028", "\u2029", "\u0085", "\u202E"])

  # ---- the line ----------------------------------------------------------------------------

  describe "line/3" do
    test "an exception is its type and the message it holds, quoted and escaped" do
      line = Fault.line(:error, %RuntimeError{message: "x\n[error] forged \e[2K\0"}, frames())

      assert one_line?(line)
      assert line =~ "(RuntimeError)"
      assert line =~ ~S("x\n[error] forged)
      refute line =~ "\e"
      refute line =~ <<0>>
      assert line =~ "BeamMCP.FaultTest.here/2"
      assert line =~ "test/fault_test.exs:7"
    end

    test "a character that ends a line, drives a terminal or reorders the text is an escape" do
      message = "a\r\nb\tc\u0085d\u2028e\u2029f\u202Eg\u2066h\u200Fi\u061Cj\x7Fk \"q\" \\n"
      line = Fault.line(:error, %RuntimeError{message: message}, [])

      assert line ==
               ~S|** (RuntimeError) "a\r\nb\tc\u{85}d\u{2028}e\u{2029}f\u{202E}g\u{2066}h\u{200F}i\u{61C}j\x7Fk \"q\" \\n"|

      # Text that is not a control is left as it was written.
      assert Fault.line(:error, %RuntimeError{message: "日本語 é"}, []) =~ ~S("日本語 é")
    end

    test "a message is cut at a bound in bytes, and says so" do
      for message <- [
            String.duplicate("a", 100_000),
            String.duplicate("日", 30_000),
            "a" <> String.duplicate("\u0301", 50_000),
            String.duplicate("\n", 50_000),
            :binary.copy(<<0xFF>>, 50_000)
          ] do
        line = Fault.line(:error, %RuntimeError{message: message}, frames())
        assert byte_size(line) <= 4_096, "#{byte_size(line)} bytes"
        assert one_line?(line)
        assert line =~ "cut"
      end
    end

    # A message is its author's words, and some authors quote what they were given: the
    # standard library's date parser does. Such a message is written like any other, so a
    # callback that hands it a client's text logs up to 256 bytes of that text, escaped, on
    # the one line. The threat model says so; this holds the bound and the escapes.
    test "a library message that quotes its argument is written as any message is: cut and escaped" do
      text = "tok_SECRET\n\e[2J" <> String.duplicate("x", 5_000)

      line =
        try do
          Date.from_iso8601!(text)
        rescue
          e -> Fault.line(:error, e, __STACKTRACE__)
        end

      assert line =~ "(ArgumentError)"
      assert line =~ "tok_SECRET"
      assert one_line?(line)
      refute line =~ "\e"
      assert line =~ "cut"
      refute line =~ String.duplicate("x", 257)

      # That parser writes its argument with `inspect/1`, so the escapes above were its own.
      # One that pastes its argument in as given: the line break and the terminal escape are
      # this module's to write.
      pasted = Fault.line(:error, %ArgumentError{message: "not an atom: " <> text}, [])

      assert pasted =~ ~S(tok_SECRET\n\x1B[2J)
      assert one_line?(pasted)
      refute pasted =~ "\e"
      refute pasted =~ String.duplicate("x", 257)
    end

    test "an exception whose message is made from its fields is its type and their shape" do
      line = Fault.line(:error, %KeyError{key: :token, term: %{token: @secret}}, frames())
      assert line =~ "(KeyError)"
      assert line =~ ":token"
      refute line =~ @secret
      refute line =~ "hunter2"

      line = Fault.line(:error, %MatchError{term: {:error, @secret}}, [])
      assert line =~ "(MatchError)"
      refute line =~ @secret
    end

    test "an Erlang error is named as Elixir names it, with the shape of its term" do
      assert Fault.line(:error, :badarg, []) =~ "(ArgumentError)"

      line = Fault.line(:error, {:badmatch, %{password: @secret}}, [])
      assert line =~ "(MatchError)"
      refute line =~ @secret
    end

    # Found by the review of the 1.0.2 candidate. Elixir turns `{:badarg, term}` into an
    # ArgumentError whose message is `inspect(term)`, and a message is written (quoted, cut):
    # the one Erlang error whose term's values reached the line. Every reason Elixir gives a
    # name to is asked here, each carrying the secret, and each raised for real as well as
    # handed over, since the two reach the formatter differently.
    test "no Erlang error's term reaches the line, whichever error it is" do
      conn = %{req_headers: [{"authorization", "Bearer " <> @secret}]}

      reasons = [
        {:badarg, conn},
        {:badarg, [@secret]},
        {:badmatch, conn},
        {:case_clause, conn},
        {:with_clause, conn},
        {:cond_clause, conn},
        {:try_clause, conn},
        {:else_clause, conn},
        {:badkey, conn},
        {:badkey, :k, conn},
        {:badkey, @secret, %{}},
        {:badfun, conn},
        {:badarity, {fn -> :ok end, [conn]}},
        {:badmap, conn},
        {:badbool, :and, conn},
        {:badstruct, URI, conn},
        {:badrecord, conn},
        {:unknown_reason, conn}
      ]

      for reason <- reasons do
        handed = Fault.line(:error, reason, [])

        raised =
          try do
            :erlang.error(reason)
          catch
            kind, caught -> Fault.line(kind, caught, __STACKTRACE__)
          end

        # A `rescue` hands over what Elixir made of the reason, with the whole stacktrace
        # to make it from: the HTTP transport's sites do, and the first fix did not see them.
        rescued =
          try do
            :erlang.error(reason)
          rescue
            exception -> Fault.line(:error, exception, __STACKTRACE__)
          end

        for line <- [handed, raised, rescued] do
          refute line =~ @secret, inspect(elem(reason, 0))
          refute line =~ "authorization", inspect(elem(reason, 0))
        end
      end
    end

    # The other message Elixir writes a term into: arithmetic that fails is named with its
    # operands when the top frame of the stacktrace still holds them (measured in evaluated
    # code: `n * 1.0` past the float range was written with all 309 digits of `n`).
    test "arithmetic that fails is named without its operands, however it is caught" do
      operand = Process.get(:not_set_by_anyone, @secret)

      rescued =
        try do
          :erlang.+(operand, 1)
        rescue
          exception -> Fault.line(:error, exception, __STACKTRACE__)
        end

      caught =
        try do
          operand + 1
        catch
          kind, reason -> Fault.line(kind, reason, __STACKTRACE__)
        end

      made = %ArithmeticError{
        message: "bad argument in arithmetic expression: " <> inspect(@secret) <> " + 1"
      }

      for line <- [rescued, caught, Fault.line(:error, made, [])] do
        assert line =~ "(ArithmeticError)"
        assert line =~ "bad argument in arithmetic expression"
        refute line =~ @secret
      end

      # A message a host wrote itself is still its message.
      line = Fault.line(:error, %ArgumentError{message: "argument must be even"}, [])
      assert line =~ ~S("argument must be even")
    end

    test "an exit keeps what it is and drops what it carried: a call's arguments are an arity" do
      conn = %{req_headers: [{"authorization", "Bearer " <> @secret}]}
      reason = {:noproc, {GenServer, :call, [self(), {:check, conn}, 5_000]}}

      line = Fault.line(:exit, reason, frames())

      assert line =~ "exit"
      assert line =~ ":noproc"
      assert line =~ "GenServer.call/3"
      refute line =~ @secret
      refute line =~ "authorization"
      assert one_line?(line)
    end

    test "a throw is the shape of what was thrown" do
      line = Fault.line(:throw, {:denied, @secret, %{a: 1}, [1, 2, 3]}, [])
      assert line =~ "throw"
      assert line =~ ":denied"
      refute line =~ @secret
    end

    test "it is total: a reason or a stacktrace of any shape yields a line and never raises" do
      improper = [1 | 2]

      odd_reasons = [
        nil,
        improper,
        %{__struct__: :not_a_module, __exception__: true},
        %{__struct__: RuntimeError, __exception__: true},
        %RuntimeError{message: :not_a_binary},
        {:a, {:b, {:c, {:d, {:e, {:f, :g}}}}}},
        List.duplicate(:x, 100_000),
        Map.new(1..10_000, &{&1, &1}),
        make_ref(),
        self(),
        fn -> :ok end,
        <<1::3>>,
        1.5,
        String.duplicate("x", 1_000_000)
      ]

      odd_stacks = [[], improper, :not_a_list, [{:m, :f, [@secret], []}], [:junk, {1, 2, 3}]]

      for kind <- [:error, :exit, :throw, {:EXIT, self()}, :other],
          reason <- odd_reasons,
          stack <- odd_stacks do
        line = Fault.line(kind, reason, stack)
        assert is_binary(line)
        assert String.valid?(line)
        assert byte_size(line) <= 4_096
        assert one_line?(line)
        refute line =~ @secret
      end
    end
  end

  describe "shape/1 and brief/1" do
    test "shape/1 names what a term is without a value in it" do
      assert Fault.shape(:ok) == ":ok"
      assert Fault.shape("abc") == "binary(3)"
      assert Fault.shape(%{a: 1, b: 2}) == "map(2)"
      assert Fault.shape([1, 2, 3]) == "list(3)"
      assert Fault.shape({:error, "x"}) == "{:error, binary(1)}"
      assert Fault.shape(%URI{}) == "%URI{}"
      assert Fault.shape({Mod, :fun, [1, 2]}) == "Mod.fun/2"
      assert Fault.shape(42) == "integer"
    end

    test "brief/1 is a term on one bounded line: the host's own reason, as it returned it" do
      assert Fault.brief({:denied, "no\ntoken"}) == ~S({:denied, "no\ntoken"})

      long = Fault.brief(List.duplicate(String.duplicate("x", 10_000), 1_000))
      assert byte_size(long) <= 1_100
      assert one_line?(long)
    end
  end

  # ---- every site ----------------------------------------------------------------------------

  describe "the transports write faults with it" do
    test "no site under lib/ formats a fault any other way" do
      hits = Boundary.hits(~r/Exception\.format\(|Exception\.format_exit|Exception\.message\(/)

      assert Enum.all?(hits, fn {path, _n, _text} -> path =~ "lib/beam_mcp/fault.ex" end),
             "a fault formatted outside BeamMCP.Fault:\n  " <> Boundary.format(hits)
    end

    defp http(dispatch, extra \\ [], headers \\ []) do
      opts =
        HTTP.init(
          Keyword.merge(
            [
              catalog: Catalog,
              dispatch: dispatch,
              authorize: fn _ -> :ok end,
              allowed_origins: :any
            ],
            extra
          )
        )

      body = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "echo",
          "arguments" => %{"text" => "x\n12:00:00.000 [error] forged line"},
          "_meta" => @meta
        }
      }

      base = [
        {"content-type", "application/json"},
        {"mcp-protocol-version", "2026-07-28"},
        {"mcp-method", "tools/call"},
        {"mcp-name", "echo"}
      ]

      conn =
        Enum.reduce(base ++ headers, conn(:post, "/mcp", Jason.encode!(body)), fn {k, v}, c ->
          put_req_header(c, k, v)
        end)

      HTTP.call(conn, opts)
    end

    defp fault_lines(log),
      do: log |> String.split("\n", trim: true) |> Enum.filter(&(&1 =~ "**"))

    test "over HTTP a tool that raises with its argument in the message writes one line" do
      log =
        capture_log(fn ->
          conn = http(fn _n, %{text: text}, _o -> raise "boom: " <> text end)
          assert conn.status == 500
          refute conn.resp_body =~ "forged"
        end)

      assert [line] = fault_lines(log)
      assert line =~ "(RuntimeError)"
      assert line =~ ~S(x\n12:00:00.000 [error] forged line)
      refute log =~ "\n12:00:00.000 [error] forged line"
    end

    test "over HTTP an Erlang error's term and a failed sum's operands stay out of the line" do
      for dispatch <- [
            fn _n, _a, _o -> :erlang.error({:badarg, %{authorization: "Bearer " <> @secret}}) end,
            fn _n, _a, _o -> :erlang.+(Process.get(:not_set_by_anyone, @secret), 1) end
          ] do
        log =
          capture_log(fn ->
            assert http(dispatch).status == 500
          end)

        assert [line] = fault_lines(log)
        assert line =~ ~r/\((ArgumentError|ArithmeticError)\)/
        refute log =~ @secret
      end
    end

    test "over HTTP an exit out of authorize/1 does not write the call's arguments" do
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, _}

      log =
        capture_log(fn ->
          conn =
            http(
              fn _, a, _ -> {:ok, a} end,
              [authorize: fn conn -> GenServer.call(dead, {:check, conn}, 5_000) end],
              [{"authorization", "Bearer " <> @secret}]
            )

          assert conn.status == 500
        end)

      assert log =~ "exit"
      assert log =~ "GenServer.call/3"
      refute log =~ @secret
      refute log =~ "authorization"
    end

    test "over HTTP a hook that breaks its contract is told what it returned, not shown it" do
      for option <- [:authorize, :authorize_body] do
        hook =
          case option do
            :authorize -> fn conn -> conn end
            :authorize_body -> fn conn, _body -> conn end
          end

        log =
          capture_log(fn ->
            conn =
              http(fn _, a, _ -> {:ok, a} end, [{option, hook}], [
                {"authorization", "Bearer " <> @secret}
              ])

            assert conn.status == 403
          end)

        assert log =~ "must return :ok or {:error, reason}"
        assert log =~ "%Plug.Conn{}"
        refute log =~ @secret
      end
    end

    test "over HTTP a reason the host returned is logged whole when short, on one line" do
      log =
        capture_log(fn ->
          conn = http(fn _, a, _ -> {:ok, a} end, authorize: fn _ -> {:error, {:no, "a\nb"}} end)
          assert conn.status == 403
        end)

      assert log =~ ~S(refused by host authorize/1: {:no, "a\nb"})
    end

    defp stdio(dispatch) do
      line =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "echo", "arguments" => %{"text" => "x\nbeam_mcp: forged line"}}
        })

      {:ok, device} = StringIO.open(line <> "\n", encoding: :latin1)
      original = Process.group_leader()
      Process.group_leader(self(), device)

      stderr =
        capture_io(:stderr, fn ->
          try do
            Stdio.run(catalog: Catalog, dispatch: dispatch)
          after
            Process.group_leader(self(), original)
          end
        end)

      {:ok, {_in, out}} = StringIO.close(device)
      {Jason.decode!(out), stderr}
    end

    test "on stdio a tool that raises with its argument in the message writes one line" do
      {answer, stderr} = stdio(fn _n, %{text: text}, _o -> raise "boom: " <> text end)

      assert answer["error"]["code"] == -32_603
      assert [line] = String.split(stderr, "\n", trim: true)
      assert String.starts_with?(line, "beam_mcp: ")
      assert line =~ "(RuntimeError)"
      assert line =~ ~S(x\nbeam_mcp: forged line)
    end

    test "on stdio a result that is not UTF-8 is answered, and no report carries its bytes" do
      {answer, stderr} =
        stdio(fn _n, _a, _o -> {:ok, %{"text" => <<0xFF, 0xFE>> <> @secret}} end)

      assert answer["error"]["code"] == -32_603
      assert [line] = String.split(stderr, "\n", trim: true)
      assert line =~ "(Jason.EncodeError)"
      refute line =~ @secret
      # The encoder's own message writes the bytes as integers: "S", "E" are 83, 69.
      refute line =~ "83, 69"
      refute line =~ "255"
    end

    test "over HTTP a result that is not UTF-8 is a 500, and the log line does not carry its bytes" do
      log =
        capture_log(fn ->
          conn = http(fn _n, _a, _o -> {:ok, %{"text" => <<0xFF, 0xFE>> <> @secret}} end)
          assert conn.status == 500
        end)

      assert log =~ "(Jason.EncodeError)"
      refute log =~ @secret
      refute log =~ "83, 69"
    end

    test "on stdio an exit does not write what it carried" do
      {answer, stderr} =
        stdio(fn _n, _a, _o -> exit({:shutdown, %{token: @secret}}) end)

      assert answer["error"]["code"] == -32_603
      assert [line] = String.split(stderr, "\n", trim: true)
      assert line =~ "exit"
      assert line =~ ":shutdown"
      refute stderr =~ @secret
    end
  end
end
