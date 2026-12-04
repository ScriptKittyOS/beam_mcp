# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Connectome.SurfaceCacheTest do
  @moduledoc """
  The declared graph `BeamMCP.Connectome.Surface` keeps between reads (G-193), held to the five
  things the gap asked of it: two reads with no code change run one build; a read that arrives
  while a build runs is answered at once, by name, never queued; the key follows the code (a
  beam rebuilt on disk is a new key) and the catalog's answer; the state it keeps is stated and
  bounded; and a telemetry span says what each read did.

  Every case starts with the cache empty: the terms are the package's, and a case that left
  one would decide whether the next one builds.
  """
  use ExUnit.Case, async: false

  alias BeamMCP.Connectome.{Canonical, Declared, Surface}
  alias BeamMCP.Fixture.Declared, as: Fx

  @modules [Fx.Alpha, Fx.Beta, Fx.Gamma, Fx.MacroOnly, Fx.Dyn, Fx.Catalog]
  @events [
    [:beam_mcp, :connectome, :declared, :start],
    [:beam_mcp, :connectome, :declared, :stop],
    [:beam_mcp, :connectome, :declared, :exception]
  ]

  # A catalog whose `capabilities/0` the case steers through a persistent term of its own: it
  # counts its calls, and on the call the case names it tells the case and waits, or raises.
  defmodule Steered do
    @moduledoc false
    @behaviour BeamMCP.Catalog

    @impl true
    def capabilities do
      case :persistent_term.get(__MODULE__, nil) do
        %{counter: counter, on: on, action: action} ->
          :counters.add(counter, 1, 1)
          if :counters.get(counter, 1) == on, do: act(action)

        _ ->
          :ok
      end

      %{
        tools: [],
        resources: [%BeamMCP.ResourceSpec{uri: "r://steered", name: "steered"}],
        prompts: []
      }
    end

    defp act({:hold, pid, ms}) do
      send(pid, {:building, self()})
      Process.sleep(ms)
    end

    defp act(:raise), do: raise("steered")

    @impl true
    def get_prompt(_name, _args), do: {:error, :none}

    @impl true
    def read_resource(uri), do: {:ok, [%{uri: uri, text: "steered"}]}
  end

  setup do
    clear()
    test = self()
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(id, @events, &__MODULE__.forward/4, test)

    on_exit(fn ->
      :telemetry.detach(id)
      :persistent_term.erase(Steered)
      clear()
    end)

    :ok
  end

  @doc false
  def forward(event, measurements, metadata, pid),
    do: send(pid, {:event, List.last(event), measurements, metadata})

  # ---- (1) two reads with no code change run one build ---------------------------------------

  test "two reads with no code change run one build, and answer the same bytes" do
    opts = declared("one-build")

    assert {:ok, [first]} = Surface.read("connectome://declared", declared: opts)
    assert_receive {:event, :stop, %{modules: 6}, %{hit: false, outcome: :ok}}

    assert {:ok, [second]} = Surface.read("connectome://declared", declared: opts)
    assert_receive {:event, :stop, %{modules: 6}, %{hit: true, outcome: :ok}}

    assert first == second
    {:ok, %Declared.Result{graph: graph}} = Declared.build(opts)
    assert second.text == Canonical.to_json!(graph)
  end

  test "the bytes are kept under the algorithm that built them; another algorithm encodes its own" do
    opts = declared("algorithms")
    {:ok, graph} = with({:ok, r} <- Declared.build(opts), do: {:ok, r.graph})

    assert {:ok, %{sha256: _, bytes: sha256}} =
             Surface.call(%{graph: "declared"}, declared: opts)

    assert_receive {:event, :stop, _, %{hit: false}}
    assert sha256 == Canonical.to_json!(graph)

    for algorithm <- [:sha384, :sha512, :sha256] do
      assert {:ok, result} =
               Surface.call(%{graph: "declared"}, declared: opts, algorithm: algorithm)

      assert_receive {:event, :stop, _, %{hit: true}}
      {:ok, bytes} = Canonical.encode(graph, algorithm: algorithm)
      {:ok, hash} = Canonical.hash(graph, algorithm: algorithm)
      assert result.bytes == bytes
      assert result[algorithm] == Base.encode16(hash, case: :lower)
    end
  end

  test "the diff and the tool read the kept graph too" do
    opts = declared("diff-and-tool")
    {:ok, _} = Surface.read("connectome://declared", declared: opts)
    assert_receive {:event, :stop, _, %{hit: false}}

    {:ok, _} = Surface.call(%{graph: "declared"}, declared: opts)
    assert_receive {:event, :stop, _, %{hit: true}}
  end

  # ---- (2) a read while a build runs is answered at once, by name -----------------------------

  test "a read that arrives while a build runs is refused at once by name, never queued" do
    opts = declared("building", catalog: Steered)
    # A read calls capabilities/0 twice to make its key, and a build twice more: the third
    # call is inside the first read's build, under the lock.
    steer(on: 3, action: {:hold, self(), 1_500})

    first = Task.async(fn -> Surface.read("connectome://declared", declared: opts) end)
    assert_receive {:building, _pid}, 5_000

    {micros, answer} =
      :timer.tc(fn -> Surface.read("connectome://declared", declared: opts) end)

    assert answer == {:error, :connectome_building}
    assert micros < 500_000, "the refusal took #{div(micros, 1000)} ms: it waited"

    assert {:ok, [_]} = Task.await(first, 10_000)
    # And once the build is kept, the same read is a hit.
    assert {:ok, [_]} = Surface.read("connectome://declared", declared: opts)

    outcomes = drain_stops()
    assert {false, :building} in outcomes
    assert {false, :ok} in outcomes
    assert {true, :ok} in outcomes
  end

  test "a build whose process dies leaves the lock behind for no one" do
    opts = declared("killed", catalog: Steered)
    steer(on: 3, action: {:hold, self(), 60_000})

    {pid, ref} = spawn_monitor(fn -> Surface.read("connectome://declared", declared: opts) end)
    assert_receive {:building, ^pid}, 5_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    :persistent_term.erase(Steered)

    assert {:ok, [_]} =
             eventually(fn -> Surface.read("connectome://declared", declared: opts) end)
  end

  # ---- (3) the key follows the code and the catalog -------------------------------------------

  test "a beam rebuilt on disk is a new key: the next read builds and answers the new graph" do
    dir = BeamMCP.TestTmp.dir!("surface-cache-code")
    path = String.to_charlist(dir)
    true = :code.add_patha(path)
    n = System.unique_integer([:positive])
    a = Module.concat(__MODULE__, "HotA#{n}")
    b = Module.concat(__MODULE__, "HotB#{n}")

    on_exit(fn ->
      :code.del_path(path)
      for m <- [a, b], do: :code.purge(m) && :code.delete(m)
      File.rm_rf!(dir)
    end)

    # Beams a build can read: with debug info, which this suite's compiler options leave out.
    write = fn body ->
      options = Code.compiler_options()
      Code.compiler_options(ignore_module_conflict: true, debug_info: true)

      try do
        for {m, binary} <- Code.compile_string(body),
            do: File.write!(Path.join(dir, "#{m}.beam"), binary)
      after
        Code.compiler_options(Map.take(options, [:ignore_module_conflict, :debug_info]))
      end
    end

    write.("""
    defmodule #{inspect(b)}, do: def(b, do: :b)
    defmodule #{inspect(a)}, do: def(a, do: #{inspect(b)}.b())
    """)

    opts = [server: "hot", modules: [a, b]]
    {:ok, [calling]} = Surface.read("connectome://declared", declared: opts)
    assert_receive {:event, :stop, _, %{hit: false}}
    # The beams were found and read: the graph holds the call from a to b.
    assert [_edge] =
             Jason.decode!(calling.text)["edges"] |> Enum.filter(&(&1["kind"] == "invoke"))

    {:ok, [^calling]} = Surface.read("connectome://declared", declared: opts)
    assert_receive {:event, :stop, _, %{hit: true}}

    write.("defmodule #{inspect(a)}, do: def(a, do: :a)")

    {:ok, [quiet]} = Surface.read("connectome://declared", declared: opts)
    assert_receive {:event, :stop, _, %{hit: false}}
    refute quiet.text == calling.text
    {:ok, %Declared.Result{graph: graph}} = Declared.build(opts)
    assert quiet.text == Canonical.to_json!(graph)
  end

  test "a catalog that answers differently is a new key" do
    opts = declared("catalog", catalog: Steered)
    {:ok, [before]} = Surface.read("connectome://declared", declared: opts)
    assert_receive {:event, :stop, _, %{hit: false}}

    # The same catalog module, now answering with one more resource.
    defmodule Grown do
      @moduledoc false
      @behaviour BeamMCP.Catalog
      @impl true
      def capabilities,
        do: %{
          tools: [],
          resources: [
            %BeamMCP.ResourceSpec{uri: "r://steered", name: "steered"},
            %BeamMCP.ResourceSpec{uri: "r://grown", name: "grown"}
          ],
          prompts: []
        }

      @impl true
      def get_prompt(_name, _args), do: {:error, :none}
      @impl true
      def read_resource(uri), do: {:ok, [%{uri: uri, text: "grown"}]}
    end

    {:ok, [grown]} =
      Surface.read("connectome://declared", declared: Keyword.put(opts, :catalog, Grown))

    assert_receive {:event, :stop, _, %{hit: false}}
    refute grown.text == before.text
  end

  # ---- (4) the state it keeps, stated and bounded --------------------------------------------

  test "the one state the package keeps is the cache: its registry and one term per option set" do
    assert package_terms() == []

    {:ok, _} = Surface.read("connectome://declared", declared: declared("state"))
    after_one = package_terms()

    assert [{Surface, :declared_slots}, {Surface, :declared, [_ | _]}] =
             Enum.map(after_one, &elem(&1, 0)) |> Enum.sort_by(&tuple_size/1)

    {:ok, _} = Surface.read("connectome://declared", declared: declared("state"))
    assert package_terms() == after_one
  end

  test "a ninth option set is not kept: it builds on every read, and nothing grows" do
    for i <- 1..8,
        do: {:ok, _} = Surface.read("connectome://declared", declared: declared("s#{i}"))

    kept = package_terms()
    assert length(kept) == 9
    drain_stops()

    for _ <- 1..2,
        do: {:ok, _} = Surface.read("connectome://declared", declared: declared("ninth"))

    assert drain_stops() == [{false, :ok}, {false, :ok}]
    assert package_terms() == kept
  end

  # ---- (5) the telemetry span -----------------------------------------------------------------

  test "the span: start, then stop with duration, modules, hit and outcome; a refusal is :error" do
    opts = declared("span")
    {:ok, _} = Surface.read("connectome://declared", declared: opts)

    assert_receive {:event, :start, %{system_time: _, monotonic_time: _},
                    %{server_name: "span", telemetry_span_context: ref}}

    assert_receive {:event, :stop, %{duration: d, modules: 6},
                    %{server_name: "span", telemetry_span_context: ^ref, hit: false, outcome: :ok}}

    assert is_integer(d) and d > 0

    assert {:error, {:unknown_key, :nope}} =
             Surface.read("connectome://declared", declared: Keyword.put(opts, :nope, 1))

    assert_receive {:event, :stop, measured, %{hit: false, outcome: :error}}
    refute Map.has_key?(measured, :modules)
  end

  test "a build that raises is an :exception event whose stacktrace carries no arguments" do
    opts = declared("raises", catalog: Steered)
    # Call 3 is the build's contract check, which turns a raise into a refusal; call 4 is the
    # build's own read of the catalog.
    steer(on: 4, action: :raise)

    assert_raise RuntimeError, "steered", fn ->
      Surface.read("connectome://declared", declared: opts)
    end

    assert_receive {:event, :exception, %{duration: _}, %{kind: :error, stacktrace: stacktrace}}

    for frame <- stacktrace, do: assert(is_integer(elem(frame, 2)))

    # The lock went with the raise: the next read builds.
    :persistent_term.erase(Steered)
    assert {:ok, [_]} = Surface.read("connectome://declared", declared: opts)
  end

  # ---- helpers --------------------------------------------------------------------------------

  defp declared(server, extra \\ []),
    do: Keyword.merge([server: server, catalog: Fx.Catalog, modules: @modules], extra)

  defp steer(on: on, action: action) do
    :persistent_term.put(Steered, %{counter: :counters.new(1, []), on: on, action: action})
  end

  defp drain_stops(acc \\ []) do
    receive do
      {:event, :stop, _, %{hit: hit, outcome: outcome}} -> drain_stops([{hit, outcome} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp eventually(fun, tries \\ 50) do
    case fun.() do
      {:error, :connectome_building} when tries > 0 ->
        Process.sleep(20)
        eventually(fun, tries - 1)

      other ->
        other
    end
  end

  defp package_terms do
    :persistent_term.get()
    |> Enum.filter(fn {key, _} -> is_tuple(key) and elem(key, 0) == Surface end)
    |> Enum.sort()
  end

  defp clear do
    for {key, _} <- package_terms(), do: :persistent_term.erase(key)
  end
end
