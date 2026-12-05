# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.ThreatModelTest do
  @moduledoc """
  The wire bounds `docs/threat-model.md` states as refusals, driven with bytes, and the page's
  citations held to the tree.

  Two bounds are this package's own on every transport: a body over 1 MiB, and JSON nesting
  past `BeamMCP.JSON.max_depth/0`. The first was pinned before this page existed
  (`test/beam_mcp/transport/http_test.exs` "a body over the cap is refused with 413 and the
  connection closes"; `test/beam_mcp/transport/stdio_test.exs` "a line beyond the frame bound
  is refused rather than buffered"). The second is pinned here, red first: before it, a 1 MiB
  body nested 524 288 levels deep was decoded in full -- 79-96 ms and a 38 MiB heap for one
  request, ~36x the body -- and refused only afterwards by shape. The size cap bounded the
  depth; it did not bound the cost. Now the depth is read before a byte is decoded, in one
  place both transports call.

  The page cites tests by path and name for every refusal it claims; that census is the same
  one `docs/will-not-implement.md` is held by.
  """
  use ExUnit.Case, async: true

  import Plug.Test
  import Plug.Conn

  alias BeamMCP.Transport.{HTTP, Stdio}

  @root Path.expand("../..", __DIR__)
  @page "docs/threat-model.md"
  @hdr "mcp-protocol-version"
  @modern "2026-07-28"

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
            input_schema: %{"type" => "object"}
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  defp opts do
    HTTP.init(
      catalog: Catalog,
      dispatch: fn _n, a, _o -> {:ok, a} end,
      authorize: fn _conn -> :ok end,
      allowed_origins: :any
    )
  end

  defp post(body, method) do
    :post
    |> conn("/mcp", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header(@hdr, @modern)
    |> put_req_header("mcp-method", method)
    |> put_req_header("mcp-name", "echo")
    |> HTTP.call(opts())
  end

  # A tools/call whose arguments nest `depth` levels below the message's own three
  # (message > params > arguments).
  defp nested_call(depth) do
    nest = String.duplicate("[", depth) <> String.duplicate("]", depth)

    ~s({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo",) <>
      ~s("arguments":{"k":#{nest}},"_meta":{"io.modelcontextprotocol/protocolVersion":"#{@modern}",) <>
      ~s("io.modelcontextprotocol/clientCapabilities":{}}}})
  end

  describe "JSON nesting is bounded before the decoder runs" do
    test "over HTTP a body nested past the bound is refused by name, -32600 and 400, with the connection kept" do
      max = BeamMCP.JSON.max_depth()
      conn = post(nested_call(max), "tools/call")
      assert conn.status == 400
      %{"error" => %{"code" => -32_600, "message" => message}} = Jason.decode!(conn.resp_body)
      assert message =~ "nests deeper than #{max} levels"
      # The body was read in full (it is under the size cap), so there is nothing to drain.
      assert get_resp_header(conn, "connection") == []
    end

    test "over HTTP a body nested exactly to the bound is not refused for its depth" do
      max = BeamMCP.JSON.max_depth()
      # message > params > arguments > "k" is three levels of object before the arrays.
      conn = post(nested_call(max - 3), "tools/call")
      refute conn.resp_body =~ "nests deeper"
      assert conn.status == 200
    end

    test "the worst body under the size cap is refused with a heap that never held the nest" do
      max = BeamMCP.JSON.max_depth()
      body = String.duplicate("[", 524_288) <> String.duplicate("]", 524_288)
      assert byte_size(body) == 1_048_576
      parent = self()

      spawn_link(fn ->
        conn = post(body, "tools/call")
        {:total_heap_size, words} = Process.info(self(), :total_heap_size)
        send(parent, {:done, conn.status, conn.resp_body, words * 8})
      end)

      assert_receive {:done, 400, resp, heap_bytes}, 30_000
      assert resp =~ "nests deeper than #{max} levels"
      # Decoding this body read a 38 MiB heap (measured before the bound); the scan reads the
      # bytes and builds nothing, so the process's heap stays under a few MiB.
      assert heap_bytes < 8 * 1_048_576,
             "the handling process's heap reached #{div(heap_bytes, 1_048_576)} MiB"
    end

    # From 1.0.2 a line the decoder refuses part-way ends the reading: what it held past the
    # refusal went unread here, and a reader in front may have read it as something.
    test "over stdio a line nested past the bound is refused by name, and nothing after it is read" do
      max = BeamMCP.JSON.max_depth()
      deep = String.duplicate("[", max + 1) <> String.duplicate("]", max + 1)
      ping = ~s({"jsonrpc":"2.0","id":2,"method":"ping"})
      [only] = drive_stdio(deep <> "\n" <> ping <> "\n") |> lines()
      assert %{"error" => %{"code" => -32_600, "message" => message}, "id" => nil} = only
      assert message == "Request body nests deeper than #{max} levels; reading stops here"
    end

    test "brackets inside a string are text, escaped quotes do not end the string, and siblings do not add up" do
      max = BeamMCP.JSON.max_depth()
      # Two hundred brackets inside a string value: depth one.
      inside = ~s({"k":"#{String.duplicate("[", max * 3)}"})
      assert {:ok, %{"k" => _}} = BeamMCP.JSON.decode(inside)
      # An escaped quote inside the string, then brackets: still inside the string.
      escaped = ~s({"k":"a\\"#{String.duplicate("[", max * 3)}"})
      assert {:ok, %{"k" => _}} = BeamMCP.JSON.decode(escaped)
      # A backslash before a bracket inside a string, as JSON allows only for a few escapes:
      # the decoder refuses it, and that is the decoder's answer, not a nesting refusal (its
      # shape is unspecified, so only what it is not is asserted).
      assert {:error, reason} =
               BeamMCP.JSON.decode(~s({"k":"\\[#{String.duplicate("[", max * 3)}"}))

      refute match?({:nesting, _, _}, reason)
      refute match?({:duplicate_key, _}, reason)

      # Many siblings at depth two: the closing bracket counts back down.
      siblings = "[" <> Enum.map_join(1..(max * 3), ",", fn _ -> "[]" end) <> "]"
      assert {:ok, list} = BeamMCP.JSON.decode(siblings)
      assert length(list) == max * 3
      # Exactly the bound, then one past it, on bare arrays.
      assert {:ok, _} =
               BeamMCP.JSON.decode(String.duplicate("[", max) <> String.duplicate("]", max))

      assert {:error, {:nesting, depth, ^max}} =
               BeamMCP.JSON.decode(
                 String.duplicate("[", max + 1) <> String.duplicate("]", max + 1)
               )

      assert depth == max + 1
      # Objects count the same as arrays.
      assert {:error, {:nesting, _, ^max}} =
               BeamMCP.JSON.decode(
                 String.duplicate(~s({"a":), max + 1) <> "1" <> String.duplicate("}", max + 1)
               )
    end

    test "the bound is one number, read from one place, and it is the number the page states" do
      max = BeamMCP.JSON.max_depth()
      assert is_integer(max) and max > 0
      assert page() =~ "nests deeper than #{max} levels"
      assert page() =~ "past **#{max} levels**"
    end

    test "the number is sixty-four, pinned by bytes and not by the constant it pins" do
      # A review lane moved @max_depth to 8 and the suite stayed green: every other test here
      # is written relative to max_depth/0. This one is not.
      assert {:ok, _} =
               BeamMCP.JSON.decode(String.duplicate("[", 64) <> String.duplicate("]", 64))

      assert {:error, {:nesting, 65, 64}} =
               BeamMCP.JSON.decode(String.duplicate("[", 65) <> String.duplicate("]", 65))
    end
  end

  describe "duplicate keys are refused, not resolved" do
    # Jason keeps the first of two equal keys; most other parsers keep the last. A hop in front
    # of this server that routes on the last "name" while this server executes the first is
    # the two-sources-of-truth the header check exists to close, reopened inside the body.
    @dup ~s({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"strict","name":"echo",) <>
           ~s("arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"#{@modern}",) <>
           ~s("io.modelcontextprotocol/clientCapabilities":{}}}})

    test "over HTTP a body with a repeated key is -32600 and 400, naming the key" do
      conn = post(@dup, "tools/call")
      assert conn.status == 400
      %{"error" => %{"code" => -32_600, "message" => message}} = Jason.decode!(conn.resp_body)
      assert message =~ ~s(duplicate key "name")
    end

    # The refusal names the key through inspect/1, whose printable limit counts characters, not
    # bytes. Each key below is long in bytes and, for the first three, short in graphemes: the
    # shapes that walked through a bound which counted graphemes in the schema's refusals.
    test "a repeated key of any length draws a refusal under 64 KB, measured in bytes" do
      keys = [
        "k" <> String.duplicate(<<0x0301::utf8>>, 200_000),
        String.duplicate(<<0x1F468::utf8, 0x200D::utf8>>, 60_000),
        String.duplicate(<<0x1100::utf8>>, 130_000),
        String.duplicate("k", 400_000),
        # U+0001, written as JSON writes it: six bytes in the body, one in the key, and
        # inspect/1 prints it escaped.
        String.duplicate("\\u0001", 80_000)
      ]

      for key <- keys do
        body = ~s({"jsonrpc":"2.0","id":1,"method":"ping","params":{"#{key}":1,"#{key}":2}})
        conn = post(body, "ping")
        assert conn.status == 400
        assert %{"error" => %{"code" => -32_600}} = Jason.decode!(conn.resp_body)
        assert byte_size(conn.resp_body) < 65_536
      end
    end

    test "over stdio a line with a repeated key is -32600 naming the key, and nothing after it is read" do
      ping = ~s({"jsonrpc":"2.0","id":2,"method":"ping"})
      [only] = drive_stdio(@dup <> "\n" <> ping <> "\n") |> lines()
      assert %{"error" => %{"code" => -32_600, "message" => message}, "id" => nil} = only
      assert message =~ ~s(duplicate key "name")
      assert String.ends_with?(message, "; reading stops here")
    end

    test "the decoder names the first repeated key at any depth, and admits equal keys in different objects" do
      assert {:error, {:duplicate_key, "a"}} = BeamMCP.JSON.decode(~s({"x":{"a":1,"b":2,"a":3}}))

      assert {:ok, %{"x" => %{"a" => 1}, "y" => %{"a" => 2}}} =
               BeamMCP.JSON.decode(~s({"x":{"a":1},"y":{"a":2}}))

      assert {:ok, [%{"a" => 1}, %{"a" => 2}]} = BeamMCP.JSON.decode(~s([{"a":1},{"a":2}]))
      # Inside an array element, at any depth of arrays: a mutant that handed lists back as
      # decoded admitted this one.
      assert {:error, {:duplicate_key, "a"}} = BeamMCP.JSON.decode(~s({"x":[1,[{"a":1,"a":2}]]}))
      # A key is compared after unescaping, as every decoder compares it: "\u0061" is "a".
      # That is why the repeat is found in the decoded objects and not in the bytes.
      assert {:error, {:duplicate_key, "a"}} = BeamMCP.JSON.decode(~s({"a":1,"\\u0061":2}))
    end
  end

  describe "a body at the size cap is held once while it is read" do
    # Until 1.0.2 the reader asked Jason for ordered objects and walked them into maps: every
    # container twice, and a list cell and a slice for each escape in a string. A 1 MiB body
    # of empty objects needed a 93 MiB heap to decode and one string of escapes 70 MiB
    # (measured on 1.0.1). The reader is OTP's `:json` now. Each test decodes in a process
    # whose heap is capped, and the process dies if it grows past the cap.
    @cap 1_048_576

    test "one string of escapes costs its own size, not a cell for every escape" do
      body = ~s(") <> String.duplicate("\\n", div(@cap - 2, 2)) <> ~s(")
      assert byte_size(body) == @cap
      # Measured: under 2 MiB. 1.0.1 needed 70 MiB.
      assert decoded_within?(body, 16)
    end

    test "a body of empty objects, and one of objects holding one, are not built twice" do
      # Measured: 22 MiB and 40 MiB. 1.0.1 needed 93 MiB for each.
      assert decoded_within?(full_of(~s({})), 48)
      assert decoded_within?(full_of(~s({"":{}})), 64)
    end

    test "no shape that fills the cap needs a heap past 64 MiB" do
      # The figure docs/threat-model.md states. The costliest shape measured is the shortest
      # string: 262,143 one-byte strings, 49 MiB on OTP 28 and 29 (78 MiB on 1.0.1). What is
      # left is what the terms themselves cost: a list cell and a value for four bytes of body.
      shapes = [
        ~s({}),
        ~s([]),
        ~s(0),
        ~s(0.5),
        ~s(""),
        ~s("a"),
        ~S("\n"),
        ~S("A"),
        ~s({"k":0}),
        ~s({"k":"v"}),
        ~S({"k":"\n"}),
        ~s({"a":0,"b":0}),
        ~s([0]),
        ~s([[]]),
        ~s([""]),
        ~s({"":{}}),
        ~s(null),
        ~s(-1),
        ~s(1e1)
      ]

      for shape <- shapes do
        assert decoded_within?(full_of(shape), 64), "#{shape}, repeated to the cap, passed 64 MiB"
      end
    end

    # A body that repeats a key is read a second time, to name the key and to answer "not
    # JSON" first if it is not. The first read's terms are garbage by then, so the heap is
    # the larger of two reads and not their sum. Measured on the 1.0.2 candidate, OTP 28: 52
    # MiB where the same body without the repeat needed 48, and 49 MiB where it needed 30;
    # 38 ms for 21 and 120 ms for 34. The repeat is put last, so the first read is whole.
    test "a body that repeats a key is read twice, and inside the same heap" do
      strings = "[" <> Enum.join(List.duplicate(~s("a"), 262_100), ",") <> "]"
      keys = Enum.map_join(1..120_000, ",", &~s("#{Integer.to_string(&1, 36)}":0))

      for inner <- [~s("a":) <> strings, keys] do
        body = "{" <> inner <> ~s(,"-":0,"-":0})
        assert byte_size(body) <= @cap and byte_size(body) > @cap - 65_536
        assert {:error, {:duplicate_key, "-"}} = BeamMCP.JSON.decode(body)

        assert answered_within?(body, 64),
               "a repeated key at the end of a full body passed 64 MiB"
      end
    end

    test "the repeated-key rule holds in the reader that holds a body once" do
      # A repeat among many keys, in the last object of a large body: found, and named.
      many = Enum.map_join(1..50_000, ",", &~s("k#{&1}":#{&1}))
      assert {:ok, map} = BeamMCP.JSON.decode("{" <> many <> "}")
      assert map_size(map) == 50_000
      assert {:error, {:duplicate_key, "k7"}} = BeamMCP.JSON.decode("{" <> many <> ~s(,"k7":0}))

      assert {:error, {:duplicate_key, "z"}} =
               BeamMCP.JSON.decode("[{" <> many <> ~s(},{"z":1,"z":2}]))
    end

    test "the key named is the first repeat in the order of the body's bytes" do
      dup = &{:error, {:duplicate_key, &1}}
      # A pair's own key comes before anything inside its value.
      assert dup.("b") == BeamMCP.JSON.decode(~s({"b":1,"b":{"a":1,"a":2}}))
      # A repeat that ends inside an earlier value comes before the outer one that ends later.
      assert dup.("a") == BeamMCP.JSON.decode(~s({"b":{"a":1,"a":2},"b":3}))
      assert dup.("z") == BeamMCP.JSON.decode(~s({"a":1,"b":{"z":1,"z":2},"a":2}))
      assert dup.("z") == BeamMCP.JSON.decode(~s({"a":[{"z":1,"z":2}],"a":2}))
      # An earlier item before a later one.
      assert dup.("x") == BeamMCP.JSON.decode(~s([{"x":1,"x":2},{"y":1,"y":2}]))
      # The empty key is a key.
      assert dup.("") == BeamMCP.JSON.decode(~s({"":1,"":2}))
    end

    test "a body that is not JSON is not JSON, whatever key it repeats" do
      for body <- [
            ~s({"a":1,"a":2),
            ~s({"a":1,"a":2} x),
            ~s([{"a":1,"a":2},nul]),
            ~s({"a":1,"a":2}{"b":1})
          ] do
        assert {:error, reason} = BeamMCP.JSON.decode(body)
        refute match?({:duplicate_key, _}, reason), body
      end
    end

    test "after the one value only JSON whitespace is admitted" do
      assert {:ok, %{"a" => 1}} = BeamMCP.JSON.decode(~s({"a":1}) <> " \n\t\r")
      assert {:ok, %{"a" => 1}} = BeamMCP.JSON.decode(" \n\t\r" <> ~s({"a":1}))

      for tail <- ["x", "{}", ",", "\v", "\f", <<0>>, <<0xC2, 0xA0>>, "\uFEFF", "//"] do
        assert {:error, _} = BeamMCP.JSON.decode(~s({"a":1}) <> tail), inspect(tail)
        assert {:error, _} = BeamMCP.JSON.decode(~s({"a":1} ) <> tail), inspect(tail)
      end
    end

    test "what the reader admits and what it refuses, value by value" do
      # Each line was answered the same way by 1.0.1's reader (Jason); the two were also run
      # against each other on generated bodies before the reader changed.
      admitted = [
        {~s(-0), 0},
        {~s(1E5), 1.0e5},
        {~s([1e5, 1.0, 1]), [1.0e5, 1.0, 1]},
        {~s(123456789012345678901234567890), 123_456_789_012_345_678_901_234_567_890},
        {~S("😀"), "😀"},
        {~S("\u0000"), <<0>>},
        {~S("\/"), "/"},
        {~s({"a":null}), %{"a" => nil}},
        {~s([true,false,null]), [true, false, nil]},
        {~s({"a":{},"b":[]}), %{"a" => %{}, "b" => []}}
      ]

      for {body, value} <- admitted, do: assert({:ok, value} === BeamMCP.JSON.decode(body))
      assert {:ok, zero} = BeamMCP.JSON.decode("-0.0")
      assert <<1::1, 0::63>> == <<zero::float>>

      refused = [
        "",
        " ",
        ~s(nul),
        ~s([1,]),
        ~s({"a":1,}),
        ~s([01]),
        ~s([1.]),
        ~s([.5]),
        ~s([+1]),
        ~s([NaN]),
        ~s(1e999),
        ~s({'a':1}),
        ~s({a:1}),
        "\uFEFF{}",
        # A lone surrogate, either half, and a raw control byte in a string.
        ~S("\ud800"),
        ~S("\udc00x"),
        ~S("\x41"),
        <<?", 1, ?">>,
        # Bytes that are not UTF-8: a stray byte, an overlong form, an encoded surrogate.
        <<?", 0xFF, ?">>,
        <<?", 0xC0, 0x80, ?">>,
        <<?", 0xED, 0xA0, 0x80, ?">>
      ]

      for body <- refused do
        assert {:error, reason} = BeamMCP.JSON.decode(body), inspect(body)
        refute match?({:nesting, _, _}, reason)
        refute match?({:duplicate_key, _}, reason)
        refute match?({:number_too_long, _}, reason)
      end
    end

    # The shape, repeated in one array until one more would pass the cap.
    defp full_of(item) do
      count = div(@cap - 2, byte_size(item) + 1)
      body = "[" <> (item |> List.duplicate(count) |> Enum.join(",")) <> "]"
      true = byte_size(body) <= @cap and byte_size(body) > @cap - 16
      body
    end

    # Whether the body decodes in a process whose heap may not pass `mib` MiB. The body is
    # one binary held outside the heap and the value is not sent back, so the heap measured
    # is the reader's own.
    defp decoded_within?(body, mib), do: within?(body, mib, &match?({:ok, _}, &1))

    # The same for a body the reader refuses: it answered, and was not killed for its heap.
    defp answered_within?(body, mib), do: within?(body, mib, &match?({:error, _}, &1))

    defp within?(body, mib, expected?) do
      parent = self()
      words = div(mib * 1_048_576, :erlang.system_info(:wordsize))

      {pid, ref} =
        :erlang.spawn_opt(
          fn -> send(parent, {:decoded, self(), expected?.(BeamMCP.JSON.decode(body))}) end,
          [:monitor, max_heap_size: %{size: words, kill: true, error_logger: false}]
        )

      receive do
        {:DOWN, ^ref, :process, ^pid, :killed} ->
          false

        {:decoded, ^pid, decoded?} ->
          Process.demonitor(ref, [:flush])
          decoded?
      after
        60_000 -> flunk("no answer in 60 s")
      end
    end
  end

  describe "a number longer than 1,024 characters is refused before the decoder runs" do
    # Jason 1.4.0 decodes an integer of any length, and a million digits to an integer and back
    # to text is quadratic. From 1.4.1 Jason refuses past 1,024, as a parse error and by a
    # setting a host can raise. The bound here is the walk's own and names itself.
    test "the jason requirement does not admit 1.4.0" do
      {:jason, requirement} =
        Enum.find_value(BeamMCP.MixProject.project()[:deps], fn
          {:jason, requirement} -> {:jason, requirement}
          {:jason, requirement, _opts} -> {:jason, requirement}
          _ -> nil
        end)

      refute Version.match?("1.4.0", requirement)
      assert Version.match?("1.4.1", requirement)
      assert Version.match?("1.4.5", requirement)
    end

    test "1,024 digits are decoded, 1,025 are refused by name, and the sign counts" do
      nines = &String.duplicate("9", &1)
      body = &~s({"jsonrpc":"2.0","id":#{&1},"method":"tools/list"})

      assert {:ok, %{"id" => id}} = BeamMCP.JSON.decode(body.(nines.(1_024)))
      assert is_integer(id)
      assert {:error, {:number_too_long, 1_024}} = BeamMCP.JSON.decode(body.(nines.(1_025)))

      # Jason counts the sign in its own limit; so does the walk, so no number is left for
      # the decoder to refuse as "not valid JSON".
      assert {:ok, %{"id" => _}} = BeamMCP.JSON.decode(body.("-" <> nines.(1_023)))

      assert {:error, {:number_too_long, 1_024}} =
               BeamMCP.JSON.decode(body.("-" <> nines.(1_024)))
    end

    test "a run in a fraction or an exponent counts; digits inside a string do not" do
      nines = &String.duplicate("9", &1)
      too_long = {:error, {:number_too_long, 1_024}}

      assert too_long == BeamMCP.JSON.decode("[0." <> nines.(1_025) <> "]")
      assert too_long == BeamMCP.JSON.decode("[1e" <> nines.(1_025) <> "]")
      assert too_long == BeamMCP.JSON.decode("[1e-" <> nines.(1_024) <> "]")
      # The last value of the body, with nothing after it.
      assert too_long == BeamMCP.JSON.decode(nines.(1_025))
      # A run under the bound on each side of the point is two runs, not one of their sum.
      assert {:ok, [_, _]} =
               BeamMCP.JSON.decode("[0." <> nines.(1_000) <> ",123." <> nines.(1_000) <> "]")

      assert {:ok, %{"s" => _}} = BeamMCP.JSON.decode(~s({"s":"#{nines.(5_000)}"}))
      # An escaped quote does not end the string, so the digits after it are still text.
      assert {:ok, %{"s" => _}} = BeamMCP.JSON.decode(~s({"s":"a\\"#{nines.(5_000)}"}))
      assert {:ok, %{"s" => _}} = BeamMCP.JSON.decode(~s({"s":"-#{nines.(5_000)}"}))
    end

    test "a million digits are refused at the cost of the first 1,025" do
      cost = fn digits ->
        body = "[" <> String.duplicate("9", digits) <> "]"
        {:reductions, before} = Process.info(self(), :reductions)
        assert {:error, {:number_too_long, 1_024}} = BeamMCP.JSON.decode(body)
        {:reductions, after_} = Process.info(self(), :reductions)
        after_ - before
      end

      {small, large} = {cost.(2_000), cost.(1_000_000)}

      assert large < 2 * small + 1_000,
             "1,000,000 digits cost #{large} reductions, 2,000 cost #{small}"
    end

    @long_number ~s({"jsonrpc":"2.0","id":#{String.duplicate("9", 1_025)},"method":"ping"})

    test "over HTTP it is -32600 and 400, naming the bound, not a parse error" do
      conn = post(@long_number, "ping")
      assert conn.status == 400
      %{"error" => %{"code" => -32_600, "message" => message}} = Jason.decode!(conn.resp_body)
      assert message == "Request body carries a number longer than 1024 characters"
    end

    test "over stdio it is -32600 naming the bound, and nothing after it is read" do
      ping = ~s({"jsonrpc":"2.0","id":2,"method":"ping"})
      [only] = drive_stdio(@long_number <> "\n" <> ping <> "\n") |> lines()
      assert %{"error" => %{"code" => -32_600, "message" => message}, "id" => nil} = only

      assert message ==
               "Request body carries a number longer than 1024 characters; reading stops here"
    end
  end

  describe "the stdio loop under a hostile line or a host fault" do
    test "a host dispatch that raises, throws or exits is answered -32603 with the id, and the loop keeps going" do
      faults = [fn -> raise "boom SECRET=1" end, fn -> throw(:x) end, fn -> exit(:y) end]

      for fault <- faults do
        call =
          ~s({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"echo","arguments":{}}})

        ping = ~s({"jsonrpc":"2.0","id":8,"method":"ping"})

        [first, second] =
          drive_stdio(call <> "\n" <> ping <> "\n", fn _n, _a, _o -> fault.() end) |> lines()

        assert %{"id" => 7, "error" => %{"code" => -32_603, "message" => message}} = first
        refute message =~ "SECRET"
        refute inspect(first) =~ "SECRET"
        assert second["id"] == 8
      end
    end

    test "a line that is JSON but not an object is -32600 naming the type, never silence" do
      for {line, type} <- [
            {~s("x"), "a string"},
            {"42", "a number"},
            {"null", "null"},
            {"true", "a scalar"}
          ] do
        ping = ~s({"jsonrpc":"2.0","id":2,"method":"ping"})
        [first, second] = drive_stdio(line <> "\n" <> ping <> "\n") |> lines()
        assert %{"error" => %{"code" => -32_600, "message" => message}} = first
        assert message == "Expected a JSON object, got #{type}"
        assert second["id"] == 2
      end
    end

    test "a parse error carries no inspected term and none of the client's bytes" do
      [first] = drive_stdio("{not json SECRET=2\n") |> lines()

      assert %{
               "error" =>
                 %{
                   "code" => -32_700,
                   "message" => "Parse error: body is not valid JSON; reading stops here"
                 } = err
             } = first

      refute Map.has_key?(err, "data")
      refute inspect(first) =~ "SECRET"
    end

    # What a line held past the bound went unread, so from 1.0.2 it is the last thing read.
    test "a line past the frame bound is refused once, and nothing after it is read" do
      long = String.duplicate("x", 1_048_577) <> " SECRET=3"
      ping = ~s({"jsonrpc":"2.0","id":2,"method":"ping"})
      [only] = drive_stdio(long <> "\n" <> ping <> "\n") |> lines()

      assert %{
               "error" => %{
                 "code" => -32_600,
                 "message" => "Request line exceeds 1048576 bytes; reading stops here"
               },
               "id" => nil
             } = only

      refute inspect(only) =~ "SECRET"
    end
  end

  describe "the page and the tree" do
    test "every test the page cites exists, by path and by name" do
      cited = BeamMCP.Boundary.citations(page())

      assert length(cited) >= 6,
             "the page cites #{length(cited)} tests; it names a refusal per vector"

      assert BeamMCP.Boundary.citation_defects(page(), @root) == []
    end

    test "every REFUSED or BOUNDED row of the wire table cites at least one test, read row by row" do
      # A consumer-parse-back lane found a row whose citations the reader returned as none: the
      # prose column carried escaped quotes, and the pairing of quotes shifted across the
      # backtick path. A row that vanishes from the population is caught here, per row.
      rows =
        page()
        |> String.split("\n")
        |> Enum.filter(&wire_row?/1)

      assert length(rows) >= 10

      for row <- rows do
        [_, vector | _] = String.split(row, "|")

        assert BeamMCP.Boundary.citations(row) != [],
               "the row #{String.trim(vector)} cites no test the reader can see"
      end
    end

    test "the reader sees a citation beside escaped quotes in the prose, and asks ExUnit which cited tests are live" do
      row =
        ~s(| **x** | REFUSED | says `"name"` and \\"quoted\\" | ) <>
          ~s(`test/beam_mcp/threat_model_test.exs` "a name" "another" | none |)

      assert BeamMCP.Boundary.citations(row) ==
               [{"test/beam_mcp/threat_model_test.exs", ["a name", "another"]}]

      # Liveness is ExUnit's answer, read from the module's own test list and tags -- not a
      # text reader's: a review lane found five skip spellings a text reader called live and
      # ExUnit skipped, and a describetag is block-wide. The fixture modules register nothing
      # with the runner.
      dir =
        BeamMCP.TestTmp.dir!("beam_mcp_citation")

      File.mkdir_p!(Path.join(dir, "test"))

      File.write!(Path.join(dir, "test/a_test.exs"), """
      defmodule BeamMCP.CitationFixtureA do
        use ExUnit.Case, register: false

        # test "commented out" do
        @tag :skip
        test "skipped" do
        end

        @tag :skip
        @tag :other
        test "skipped then tagged" do
        end

        @tag skip: true
        test "skipped by keyword" do
        end

        @tag skip: "why"
        test "skipped with a reason" do
        end

        @tag :skip

        test "skipped across a blank line" do
        end

        @tag :skip
        # a comment inside the attribute run
        test "skipped past a comment" do
        end

        @tag skip: false
        test "not skipped after all" do
        end

        describe "a block" do
          @describetag :skip
          test "skipped by describetag" do
          end

          setup do
            :ok
          end

          test "skipped by describetag, later in the block" do
          end
        end

        test "live" do
        end
      end
      """)

      File.write!(Path.join(dir, "test/b_test.exs"), """
      defmodule BeamMCP.CitationFixtureB do
        use ExUnit.Case, register: false
        @moduletag :skip

        test "skipped by moduletag" do
        end
      end
      """)

      page =
        ~s(`test/a_test.exs` "commented out" "skipped" "skipped then tagged" "skipped by keyword" ) <>
          ~s("skipped with a reason" "skipped across a blank line" "skipped past a comment" ) <>
          ~s("not skipped after all" "skipped by describetag" ) <>
          ~s("skipped by describetag, later in the block" "live"; ) <>
          ~s(`test/b_test.exs` "skipped by moduletag")

      assert BeamMCP.Boundary.citation_defects(page, dir) == [
               ~s(test/a_test.exs names no live test "commented out"),
               ~s(test/a_test.exs names no live test "skipped"),
               ~s(test/a_test.exs names no live test "skipped then tagged"),
               ~s(test/a_test.exs names no live test "skipped by keyword"),
               ~s(test/a_test.exs names no live test "skipped with a reason"),
               ~s(test/a_test.exs names no live test "skipped across a blank line"),
               ~s(test/a_test.exs names no live test "skipped past a comment"),
               ~s(test/a_test.exs names no live test "skipped by describetag"),
               ~s(test/a_test.exs names no live test "skipped by describetag, later in the block"),
               ~s(test/b_test.exs names no live test "skipped by moduletag")
             ]

      File.rm_rf!(dir)
    end
  end

  describe "a quantum adversary" do
    test "each row of the section cites a live test, and the assurance case and provenance point to it" do
      [_, section] = String.split(page(), "## A quantum adversary\n", parts: 2)
      [section | _] = String.split(section, "\n## ", parts: 2)

      rows =
        section
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, "| "))
        |> Enum.drop(1)

      assert Enum.map(rows, fn row -> row |> String.split("|") |> Enum.at(1) |> String.trim() end) ==
               [
                 "The HTTP transport's traffic",
                 "The server's identity in that handshake",
                 "A release of this package",
                 "A connectome signature a host makes",
                 "The canonical digest"
               ]

      for row <- rows do
        assert [_ | _] = cited = BeamMCP.Boundary.citations(row), "a row cites no test: #{row}"
        assert Enum.all?(cited, fn {_path, names} -> names != [] end)
        assert BeamMCP.Boundary.citation_defects(row, @root) == []
      end

      for doc <- ["docs/assurance-case.md", "docs/provenance.md"] do
        assert @root |> Path.join(doc) |> File.read!() =~ ~s("A quantum adversary"), doc
      end
    end
  end

  describe "the stdio frame bounds at their edges" do
    test "a line of exactly 1 MiB is admitted, one byte more is refused, and the message says exceeds" do
      pad = fn n ->
        ~s({"jsonrpc":"2.0","id":2,"method":"ping","pad":") <> String.duplicate("x", n) <> ~s("})
      end

      base = byte_size(pad.(0))
      exact = pad.(1_048_576 - base)
      assert byte_size(exact) == 1_048_576
      [only] = drive_stdio(exact <> "\n") |> lines()
      assert only["id"] == 2
      [refused] = drive_stdio(pad.(1_048_577 - base) <> "\n") |> lines()

      assert refused["error"]["message"] ==
               "Request line exceeds 1048576 bytes; reading stops here"
    end

    test "a header line of a legacy Content-Length block is bounded like any line, and refused by name past it" do
      long_header = "X-Lane: " <> String.duplicate("h", 4 * 1_048_576)
      ping = ~s({"jsonrpc":"2.0","id":2,"method":"ping"})

      input =
        "Content-Length: #{byte_size(ping)}\r\n#{long_header}\r\n\r\n" <> ping <> ping <> "\n"

      [first, second] = drive_stdio(input) |> lines()
      assert first["error"]["message"] == "Request line exceeds 1048576 bytes"
      assert second["id"] == 2
    end

    test "reading a line costs the loop about the line's bytes, not sixty times them" do
      # The reader once accumulated one-byte binaries in a list: ~40 B of heap per byte of
      # line, 46-67 MiB LIVE for a 1 MiB line (a review lane's measurement). A line is now
      # built as one off-heap binary. Measured while the line is being read, by a sampler --
      # what the loop retains after the read is nothing either way, so that is not the pin.
      pad = fn n ->
        ~s({"jsonrpc":"2.0","id":2,"method":"ping","pad":") <> String.duplicate("x", n) <> ~s("})
      end

      line = pad.(1_048_576 - byte_size(pad.(0)))
      parent = self()

      reader =
        spawn_link(fn ->
          receive do
            :go -> send(parent, {:done, drive_stdio(line <> "\n")})
          end
        end)

      sampler =
        spawn_link(fn ->
          send(reader, :go)
          send(parent, {:max_heap, sample_max_heap(reader, 0)})
        end)

      assert_receive {:done, output}, 60_000
      assert [%{"id" => 2}] = lines(output)
      assert_receive {:max_heap, max_bytes}, 5_000
      _ = sampler

      # 0 MiB sampled after the fix; the list design read 58, and a whole-line downcase in
      # the Content-Length check -- the sampler's first find -- 40.
      assert max_bytes < 8 * 1_048_576,
             "the loop's heap reached #{div(max_bytes, 1_048_576)} MiB while reading a 1 MiB line"
    end

    test "a size refusal is -32600 on stdio as it is over HTTP, so one vector has one code" do
      long = String.duplicate("x", 1_048_577)
      [first] = drive_stdio(long <> "\n") |> lines()
      assert first["error"]["code"] == -32_600
      input = "Content-Length: 1048577\r\n\r\n" <> String.duplicate("a", 1_048_577)
      [frame] = drive_stdio(input) |> lines()
      assert frame["error"]["code"] == -32_600
    end

    test "a legacy Content-Length frame over the cap is refused by name and its declared body is drained, never read as the next frames" do
      smuggled = ~s({"jsonrpc":"2.0","id":99,"method":"ping","smuggled":true})
      body = smuggled <> "\n" <> String.duplicate("a", 1_100_000) <> "\n"
      ping = ~s({"jsonrpc":"2.0","id":2,"method":"ping"})
      input = "Content-Length: #{byte_size(body)}\r\n\r\n" <> body <> ping <> "\n"
      [first, second] = drive_stdio(input) |> lines()
      assert first["error"]["message"] == "Request frame exceeds 1048576 bytes"
      assert second["id"] == 2
    end
  end

  defp page do
    path = Path.join(@root, @page)
    assert File.exists?(path), "#{@page} is not in the tree"
    File.read!(path)
  end

  # A row of the wire table whose posture column says REFUSED or BOUNDED (the trust table's
  # rows start the same way; their second column is not a posture).
  defp wire_row?(line) do
    case String.split(line, "|") do
      ["", " **" <> _, posture | _] -> posture =~ "REFUSED" or posture =~ "BOUNDED"
      _ -> false
    end
  end

  # The largest total_heap_size seen on `pid` while it lives, sampled every millisecond.
  defp sample_max_heap(pid, max) do
    case Process.info(pid, :total_heap_size) do
      {:total_heap_size, words} ->
        Process.sleep(1)
        sample_max_heap(pid, max(max, words * 8))

      nil ->
        max
    end
  end

  defp lines(output), do: output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

  # The stdio loop over a StringIO, as stdio_test does: the group leader is what
  # `IO.binread(:stdio, _)` resolves to.
  defp drive_stdio(input, dispatch \\ fn _n, a, _o -> {:ok, a} end) do
    {:ok, device} = StringIO.open(input, encoding: :latin1)
    original = Process.group_leader()
    Process.group_leader(self(), device)

    try do
      Stdio.run(catalog: Catalog, dispatch: dispatch)
    after
      Process.group_leader(self(), original)
    end

    {:ok, {_input, output}} = StringIO.close(device)
    output
  end
end
