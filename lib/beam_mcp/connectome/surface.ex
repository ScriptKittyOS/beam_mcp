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

  ## What a read costs, and building once

  `read/2` and `call/2` build what they are asked for on every call, and keep nothing. A
  declared build reads every beam in its scope and holds their call graph while it runs: one
  read of this package's own 61 modules took 119 ms, one of a 629-module scope 1.2 s, and 64
  reads of that scope at once took 16 s and 3.8 GiB at their peak (measured through a
  listener; the table is on `docs/threat-model.md`). Nothing in this module bounds how many
  run at once. A small request buys that work, so the surface belongs behind the HTTP
  transport's `:authorize` hook, admitting only clients allowed to see the host's call graph,
  and a host with more than a few such clients should not build per read.

  The declared graph changes only when code is loaded. So build it once, when the
  application starts, and serve what was kept:

      # Once, at start (and again after a hot code load, if the host does those).
      declared = [server: "my-app", apps: [:my_app], catalog: MyApp.Catalog]
      {:ok, [contents]} = BeamMCP.Connectome.Surface.read("connectome://declared", declared: declared)
      {:ok, %BeamMCP.Connectome.Declared.Result{graph: graph}} = BeamMCP.Connectome.Declared.build(declared)
      :persistent_term.put({MyApp, :connectome}, %{contents: contents, graph: graph})

      # Per read: no build.
      def read_resource("connectome://declared"),
        do: {:ok, [:persistent_term.get({MyApp, :connectome}).contents]}

      def read_resource("connectome://diff" = uri) do
        %{graph: declared} = :persistent_term.get({MyApp, :connectome})

        with {:ok, observed} <- BeamMCP.Connectome.Observed.snapshot(MyApp.Collector),
             {:ok, diff} <- BeamMCP.Connectome.Diff.run(declared, observed, window: window()),
             {:ok, bytes} <- BeamMCP.Connectome.Diff.encode(diff),
             do: {:ok, [%{uri: uri, text: bytes, mime_type: "application/json"}]}
      end

  The kept contents are the bytes `read/2` answers, and the diff from the kept graph is byte
  for byte the diff `read/2` builds afresh; a test holds both. The store is the host's: this
  package keeps no state between requests. `connectome://observed` needs no build; it is the
  collector's snapshot.

  A build that is interrupted leaves nothing behind. Its `:xref` server is watched by a
  process that ends it if the caller dies first, so a client that goes away mid-read costs
  the work done so far and no more (until 1.0.2 it left the server, and the scope's call
  graph, for the life of the VM).

  ## Read-only, by construction and by test

  `read/2` and `call/2` build a graph, encode it and return; they write nothing -- not to the
  collector's table, not to any persistent term, not to the disk. A test compares
  the package's state before and after, term for term, and holds it equal. Two things a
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
  alias BeamMCP.ResourceSpec

  @graphs ["declared", "observed", "diff"]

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
  defp bytes("declared", opts, algorithm) do
    with {:ok, graph} <- declared(opts), do: graph_bytes(graph, algorithm)
  end

  defp bytes("observed", opts, algorithm) do
    with {:ok, graph} <- observed(opts), do: graph_bytes(graph, algorithm)
  end

  defp bytes("diff", opts, algorithm) do
    with {:ok, window} <- fetch(opts, :window),
         {:ok, declared} <- declared(opts),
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

  defp declared(opts) do
    with {:ok, build} <- fetch(opts, :declared),
         {:ok, %Declared.Result{graph: graph}} <- Declared.build(build),
         do: {:ok, graph}
  end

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
