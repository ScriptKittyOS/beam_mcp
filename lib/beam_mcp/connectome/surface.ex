# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Connectome.Surface do
  @moduledoc """
  The connectome on the wire: three read-only resources and one `:observe` tool a host may put
  in its catalog, each answering the canonical bytes of a graph and nothing else.

  Nothing here is served unless the host lists it: `resources/0` are three `BeamMCP.ResourceSpec`
  for the host's `resources:` list, and the host's `c:BeamMCP.Catalog.read_resource/1`
  delegates to `read/2`. A host that exposes tools only writes the one tool itself -- the
  package holds no tool, by the will-not-implement page's entry 11, so the spec below is the
  host's to copy -- and its dispatch delegates to `call/2`. The package claims no capability
  for any of it: there is no topology or reachability primitive in either revision it serves,
  and it invents none; a graph is a resource like any other resource.

      %BeamMCP.ToolSpec{
        name: :connectome,
        command_class: :observe,
        mode: :read_only,
        description: "Read a connectome graph as canonical JSON.",
        input_schema: %{
          "type" => "object",
          "properties" => %{"graph" => %{"type" => "string", "enum" => ["declared", "observed", "diff"]}},
          "required" => ["graph"],
          "additionalProperties" => false
        }
      }

  ## The bytes are the file export's

  `connectome://declared` and `connectome://observed` answer exactly what
  `BeamMCP.Connectome.Canonical.encode/2` writes for the graph (`docs/connectome-canonical.md`);
  `connectome://diff` answers exactly `BeamMCP.Connectome.Diff.encode/2` of the record
  (`docs/connectome-diff.md`) -- under the same `algorithm:`, since the option is a member of
  the bytes: a file written with `BeamMCP.Connectome.Canonical.to_json/2` under `:sha384` matches a resource served under
  `:sha384`, and neither matches the default's. A consumer who has the file has the resource, byte for byte, and
  the hash rule the canonical page defines verifies either. The tool answers the same bytes as the value of
  `bytes` in its structured content, with their hash beside them under the algorithm's name
  (`sha256` unless the host's `algorithm:` option says `:sha384` or `:sha512`), so a client verifies
  without re-encoding; the tool result's text content is the server's rendering of that map,
  as for every tool, and is not the bytes.

  ## What the host supplies

      def read_resource("connectome://" <> _ = uri) do
        BeamMCP.Connectome.Surface.read(uri,
          declared: [server: "my-app", apps: [:my_app], catalog: __MODULE__],
          observed: MyApp.Collector,
          window: %{"started_at" => started, "ended_at" => ended}
        )
      end

  `declared:` is `BeamMCP.Connectome.Declared.build/1`'s option list; `observed:` the
  collector's name (`BeamMCP.Connectome.Observed`); `window:` the consumer's map the diff
  record carries verbatim; `algorithm:` the digest the bytes name and the hash is computed
  with, `:sha256` when absent, `:sha384` or `:sha512` by choice, anything else refused by
  `ArgumentError` before a graph is built. Each is read only when its graph asks for it, and
  a missing one is refused by name. Every sign the package writes is `:unset`
  (`docs/connectome.md`).

  ## What a read costs, and the one graph it keeps

  A declared build reads every beam in its scope and holds their call graph while it runs:
  one build of this package's own 61 modules took 119 ms, one of a 629-module scope 1.2 s
  (`docs/threat-model.md` has the figures). From 1.1.0 `read/2` and `call/2` keep the declared
  graph they built, with its bytes and hash, and answer later reads from it:

    * **A kept graph answers when nothing it was built from has changed.** Before each read the
      package collects what a build would read: the options, the scope's modules, what the
      build takes from the catalog (so `c:BeamMCP.Catalog.capabilities/0` is called on every
      read, as a build calls it, even when a kept graph answers), and each module's beam as `:code.get_object_code/1` finds it,
      by the SHA-256 of its bytes. A beam rebuilt on disk, a code path that finds another,
      an application whose `.app` names other modules or a catalog that answers differently
      is a build. That look cost 20 ms on a 648-module scope where the build cost 1.4 s.
    * **One build at a time per option set, and no queue.** A read that finds nothing kept
      builds under a lock on its option set, taken without waiting; a read that arrives while
      that build runs is answered at once with `{:error, :connectome_building}`, never queued
      behind it. The lock is this node's `:global` lock, and it is released when the build
      returns, raises or its process dies. 64 reads at once of a cold 648-module scope: one
      build and 63 refusals, 2.1 s; of a warm one: 64 answers, 0.7 s.
    * **What is kept, and where.** One persistent term per option set, keyed
      `{BeamMCP.Connectome.Surface, :declared, options}`, holding the graph, the bytes and hash
      under the algorithm of the read that built it (another algorithm encodes its own), and
      what it was built from; and one more, `{BeamMCP.Connectome.Surface, :declared_slots}`,
      naming the option sets. At most eight option sets are kept: a ninth builds on every
      read and keeps nothing, so a host that varies its options per request builds per
      request and the package's memory does not grow with it. A kept graph is replaced when
      its inputs change, and replacing a persistent term makes the VM scan every process for
      references to the old one: a read pays that after code changes, not per read. The
      package never erases them; a host that wants the memory back erases those keys.
    * **What a host sees.** Every declared read emits
      `[:beam_mcp, :connectome, :declared, :start | :stop | :exception]`: `:stop` carries
      `duration`, the scope's `modules` and, in its metadata, `hit` and the `outcome`
      (`:ok`, `:building` or `:error`); the table is on `docs/connectome-observed.md`.

  This is the package's one state between requests. Its contents follow from the host's own
  options and code, never from a client's request: a request chooses which of the host's
  graphs it reads, not what is kept. A surface that builds still belongs behind the HTTP
  transport's `:authorize` hook, admitting only clients allowed to see the host's call graph:
  the first read after start or after a code change is a build, and it costs what the table
  says. `connectome://observed` is not kept; it is the collector's snapshot.

  A build that is interrupted leaves nothing behind. Its `:xref` server is watched by a
  process that ends it if the caller dies first, so a client that goes away mid-read costs
  the work done so far and no more (until 1.0.2 it left the server, and the scope's call
  graph, for the life of the VM).

  ## Read-only, by construction and by test

  `read/2` and `call/2` build a graph or take the kept one, encode it and return; they write
  nothing but the kept declared graph above -- not to the collector's table, not to any other
  persistent term, not to the disk. A test compares the package's state before and after,
  term for term, and holds it equal but for those keys. Two things a
  declared build does outside that state, both gone or harmless when it returns: it starts
  an `:xref` server and stops it before returning (from 1.0.2 also when its caller is
  killed mid-build), and for an application in scope that is not loaded it loads the
  application's specification (`Application.load/1`, which starts nothing), because the
  module list is read from it. One consequence
  a host should expect: the *tool's* call is a dispatch like any other, and a running
  collector records every dispatch, so after the first `tools/call` of the tool the observed
  graph carries the tool's own edge (the resource path is not a dispatch and adds nothing);
  a host whose `declared:` names its own catalog has that edge declared too, so it lands as
  a matched edge, not as drift; and since an observed edge's weight is a call count, every
  call of the tool, whichever graph it asks for, raises its own edge's weight by one in the
  observed graph's weight sidecar -- the canonical bytes of the observed graph and of the
  diff record carry no weight and are unchanged after the first call, which is what the
  `idempotentHint` a `:read_only` tool carries promises of them. Pagination of a large
  graph's bytes and subscriptions on
  `connectome://observed` are out of this module (the server sends no notifications: the
  capability is advertised with `subscribe: false`).
  """

  alias BeamMCP.Connectome.{Canonical, Declared, Diff, Observed}
  alias BeamMCP.{ResourceSpec, Stacktrace}

  @graphs ["declared", "observed", "diff"]

  # The cache: one persistent term per option set a host reads with, at most @slots of them,
  # and one more naming which slots exist. Past @slots a read builds and keeps nothing.
  @slots 8
  @registry {__MODULE__, :declared_slots}

  @doc "The three resources, sorted by uri as the list is served."
  @spec resources() :: [ResourceSpec.t()]
  def resources do
    [
      %ResourceSpec{
        uri: "connectome://declared",
        name: "connectome-declared",
        title: "Declared connectome",
        description:
          "The declared connectome as canonical JSON, byte-identical to the file export " <>
            "(docs/connectome-canonical.md).",
        mime_type: "application/json"
      },
      %ResourceSpec{
        uri: "connectome://diff",
        name: "connectome-diff",
        title: "Connectome diff",
        description:
          "The diff record between the declared and the observed connectome over the " <>
            "consumer's window, as canonical JSON (docs/connectome-diff.md).",
        mime_type: "application/json"
      },
      %ResourceSpec{
        uri: "connectome://observed",
        name: "connectome-observed",
        title: "Observed connectome",
        description:
          "The observed connectome as canonical JSON, byte-identical to the file export " <>
            "(docs/connectome-observed.md).",
        mime_type: "application/json"
      }
    ]
  end

  @doc """
  Reads one resource: the contents list a catalog's `c:BeamMCP.Catalog.read_resource/1`
  answers with, or a refusal by name.
  """
  @spec read(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def read("connectome://" <> graph = uri, opts) when graph in @graphs and is_list(opts) do
    with {:ok, {bytes, _hash}} <- bytes(graph, opts, algorithm(opts)),
         do: {:ok, [%{uri: uri, text: bytes, mime_type: "application/json"}]}
  end

  def read(uri, opts) when is_binary(uri) and is_list(opts), do: {:error, {:unknown_uri, uri}}

  @doc """
  The tool's call, for the host's dispatch: the graph's name, its bytes verbatim and their
  hash in lower-case hex under the algorithm's name (`sha256`, or `sha384`/`sha512` when the
  host's `algorithm:` option chose one -- the bytes name the same) -- the hash the canonical
  page defines, computed by the same functions -- or a refusal by name. Takes the arguments
  as the server hands them to a dispatch (keyed by the declared name, `:graph`).
  """
  @spec call(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def call(%{graph: graph}, opts) when graph in @graphs and is_list(opts) do
    # The algorithm is read from the options once, here, and threaded to the bytes: the key
    # the hex sits under and the member the bytes carry cannot come from two reads.
    algorithm = algorithm(opts)

    with {:ok, {bytes, hash}} <- bytes(graph, opts, algorithm) do
      hex = Base.encode16(hash, case: :lower)
      {:ok, %{algorithm => hex, graph: graph, bytes: bytes}}
    end
  end

  def call(%{graph: other}, _opts), do: {:error, {:unknown_graph, other}}
  def call(_args, _opts), do: {:error, {:missing, :graph}}

  # The bytes and their hash, both from the canonical module: the surface computes neither.
  # A kept graph is kept with its bytes and hash under the algorithm of the read that built
  # it; a read under another algorithm encodes them, as every read did before 1.1.0.
  defp bytes("declared", opts, algorithm) do
    case declared(opts, algorithm) do
      {:ok, _graph, {^algorithm, bytes, hash}} -> {:ok, {bytes, hash}}
      {:ok, graph, _other} -> graph_bytes(graph, algorithm)
      {:error, _} = refused -> refused
    end
  end

  defp bytes("observed", opts, algorithm) do
    with {:ok, graph} <- observed(opts), do: graph_bytes(graph, algorithm)
  end

  defp bytes("diff", opts, algorithm) do
    with {:ok, window} <- fetch(opts, :window),
         {:ok, declared, _encoded} <- declared(opts, algorithm),
         {:ok, observed} <- observed(opts),
         {:ok, diff} <- Diff.run(declared, observed, window: window),
         {:ok, bytes} <- Diff.encode(diff, algorithm: algorithm),
         {:ok, hash} <- Diff.hash(diff, algorithm: algorithm),
         do: {:ok, {bytes, hash}}
  end

  defp graph_bytes(graph, algorithm) do
    with {:ok, bytes} <- Canonical.encode(graph, algorithm: algorithm),
         {:ok, hash} <- Canonical.hash(graph, algorithm: algorithm),
         do: {:ok, {bytes, hash}}
  end

  # The host's choice of digest, validated where the canonical module validates it: the
  # bytes name it, and the result keys the hex by the same name.
  defp algorithm(opts), do: Canonical.algorithm!(Keyword.take(opts, [:algorithm]))

  defp declared(opts, algorithm) do
    with {:ok, build} <- fetch(opts, :declared),
         do: span(build, fn -> cached(build, algorithm) end)
  end

  # A kept graph is served when what a build would read is what it was built from:
  # `Declared.inputs/1`'s term, kept beside the graph and compared. The slot is the option
  # list itself. A read that finds nothing kept builds under a lock on its
  # slot, taken without waiting: a read that arrives while that build runs is answered at once,
  # `{:error, :connectome_building}`, and never queued behind it. The lock is the node's
  # `:global` lock, held by the building process, and released when it returns or dies.
  defp cached(build, algorithm) do
    with {:ok, inputs} <- Declared.inputs(build) do
      key = inputs
      slot = {__MODULE__, :declared, build}
      modules = length(elem(inputs, 1))

      case kept(slot, key) do
        {:ok, _graph, _encoded} = hit -> {hit, %{hit: true, modules: modules}}
        :error -> {locked(slot, key, build, algorithm), %{hit: false, modules: modules}}
      end
    end
  end

  defp locked(slot, key, build, algorithm) do
    lock = {slot, self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        # Another process may have kept it between this one's look and its lock.
        with :error <- kept(slot, key),
             {:ok, %Declared.Result{graph: graph}} <- Declared.build(build),
             {:ok, {bytes, hash}} <- graph_bytes(graph, algorithm) do
          encoded = {algorithm, bytes, hash}
          keep(slot, key, {graph, encoded})
          {:ok, graph, encoded}
        end
      after
        :global.del_lock(lock, [node()])
      end
    else
      {:error, :connectome_building}
    end
  end

  defp kept(slot, key) do
    case :persistent_term.get(slot, nil) do
      {^key, {graph, encoded}} -> {:ok, graph, encoded}
      _ -> :error
    end
  end

  # A new key for a slot replaces its graph; replacing a persistent term makes the VM scan
  # every process for references to the old one, which a read pays after code changes, not per
  # read. A ninth option set is not kept, so a host that varies its options per request builds
  # per request, as before 1.1.0, and does not grow this package's memory.
  defp keep(slot, key, value) do
    registered =
      :global.trans(
        {@registry, self()},
        fn ->
          slots = :persistent_term.get(@registry, [])

          cond do
            slot in slots ->
              true

            length(slots) < @slots ->
              :persistent_term.put(@registry, [slot | slots])
              true

            true ->
              false
          end
        end,
        [node()]
      )

    if registered, do: :persistent_term.put(slot, {key, value})
  end

  # `[:beam_mcp, :connectome, :declared, :start | :stop | :exception]` around every declared
  # read, in the shape of the dispatch events: `:stop` says whether a kept graph answered
  # (`hit`), how many modules the scope holds (`modules`) and the outcome; `:exception`'s
  # stacktrace carries arities, never argument lists.
  defp span(build, fun) do
    server = Keyword.get(build, :server)
    meta = %{server_name: if(is_binary(server), do: server), telemetry_span_context: make_ref()}
    start = System.monotonic_time()

    :telemetry.execute(
      [:beam_mcp, :connectome, :declared, :start],
      %{system_time: System.system_time(), monotonic_time: start},
      meta
    )

    try do
      {result, measured} =
        case fun.() do
          {result, %{hit: _} = measured} -> {result, measured}
          {:error, _} = refused -> {refused, %{hit: false}}
        end

      %{hit: hit} = measured
      stop = System.monotonic_time()

      :telemetry.execute(
        [:beam_mcp, :connectome, :declared, :stop],
        Map.merge(
          %{duration: stop - start, monotonic_time: stop},
          Map.take(measured, [:modules])
        ),
        Map.merge(meta, %{hit: hit, outcome: outcome(result)})
      )

      result
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        stop = System.monotonic_time()

        :telemetry.execute(
          [:beam_mcp, :connectome, :declared, :exception],
          %{duration: stop - start, monotonic_time: stop},
          Map.merge(meta, %{
            kind: kind,
            reason: reason,
            stacktrace: Stacktrace.arities(stacktrace)
          })
        )

        :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp outcome({:ok, _graph, _encoded}), do: :ok
  defp outcome({:error, :connectome_building}), do: :building
  defp outcome({:error, _}), do: :error

  defp observed(opts) do
    with {:ok, name} <- fetch(opts, :observed), do: Observed.snapshot(name)
  end

  defp fetch(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing, key}}
    end
  end
end
