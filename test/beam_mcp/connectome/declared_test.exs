# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Connectome.DeclaredTest do
  use ExUnit.Case, async: true

  alias BeamMCP.Connectome.{Declared, Edge, Graph, Node}
  alias BeamMCP.Fixture.Declared, as: Fx

  @modules [Fx.Alpha, Fx.Beta, Fx.Gamma, Fx.MacroOnly, Fx.Dyn, Fx.Catalog]
  @server "fx"

  defp build(extra \\ []) do
    Declared.build(
      Keyword.merge(
        [
          server: @server,
          catalog: Fx.Catalog,
          modules: @modules,
          tool_modules: %{echo: Fx.Alpha}
        ],
        extra
      )
    )
  end

  defp ids(nodes), do: nodes |> Enum.map(& &1.id) |> Enum.sort()
  defp keys(edges), do: edges |> Enum.map(&Edge.key/1) |> Enum.sort()

  describe "the fixture app, at the :module level" do
    test "yields exactly the expected node set and edge set -- the full sets, not a subset" do
      assert {:ok, %Declared.Result{graph: %Graph{} = g}} = build()

      expected_nodes =
        [
          Node.id({:server, @server}),
          Node.id({:tool, @server, :echo}),
          Node.id({:tool, @server, :write}),
          Node.id({:resource, @server, "r://a"}),
          Node.id({:resource_template, @server, "r://t/{x}"}),
          Node.id({:prompt, @server, "greet"})
        ] ++ Enum.map(@modules, &Node.id({:module, @server, &1}))

      assert ids(g.nodes) == Enum.sort(expected_nodes)

      s = Node.id({:server, @server})
      echo = Node.id({:tool, @server, :echo})
      write = Node.id({:tool, @server, :write})
      alpha = Node.id({:module, @server, Fx.Alpha})
      beta = Node.id({:module, @server, Fx.Beta})

      assert keys(g.edges) ==
               Enum.sort([
                 {s, echo, :invoke, :declared},
                 {s, write, :invoke, :declared},
                 {echo, alpha, :invoke, :declared},
                 {alpha, beta, :invoke, :declared}
               ])

      assert Enum.all?(
               g.edges,
               &(&1.provenance == :declared and &1.sign == :unset and &1.weight == nil)
             )
    end

    test "a tool node carries command_class and mode as labels; module nodes are at :module" do
      {:ok, %{graph: g}} = build()
      echo = Enum.find(g.nodes, &(&1.id == Node.id({:tool, @server, :echo})))
      assert echo.kind == :tool and echo.level == :server
      assert echo.labels == %{command_class: :observe, mode: :read_only}
      alpha = Enum.find(g.nodes, &(&1.id == Node.id({:module, @server, Fx.Alpha})))
      assert alpha.kind == :module and alpha.level == :module
    end

    test "a compile-time-only dependency is not an edge, and an uncalled module is still a node" do
      {:ok, %{graph: g}} = build()
      macro = Node.id({:module, @server, Fx.MacroOnly})
      gamma = Node.id({:module, @server, Fx.Gamma})
      refute Enum.any?(g.edges, &(&1.to == macro or &1.from == macro))
      assert Enum.any?(g.nodes, &(&1.id == gamma))
      refute Enum.any?(g.edges, &(&1.to == gamma or &1.from == gamma))
    end

    test "two consecutive builds are equal, and so is a build from shuffled inputs" do
      {:ok, a} = build()
      {:ok, b} = build()
      assert a == b

      for _ <- 1..10 do
        {:ok, c} = build(modules: Enum.shuffle(@modules))
        assert c == a
      end
    end
  end

  describe "the completeness bound" do
    test "every dynamic-dispatch site is enumerated by its caller, never summarised to a count" do
      {:ok, %{bound: %Declared.Bound{} = bound}} = build()

      assert Enum.map(bound.unresolved_calls, &elem(&1, 0)) ==
               Enum.sort([{Fx.Dyn, :apply_to, 2}, {Fx.Dyn, :call, 2}, {Fx.Dyn, :fun, 2}])

      # The three shapes, as xref reports them: a dynamic module call and a fun call are
      # $M_EXPR calls; apply/3 with a variable argument list is a $M_EXPR call of arity -1,
      # which is xref's spelling of "arity unknown". Measured, not assumed: a first draft
      # looked for a resolved call to :erlang.apply/3 and there is none.
      assert {{Fx.Dyn, :apply_to, 2}, {:"$M_EXPR", :run, -1}} in bound.unresolved_calls
      assert {{Fx.Dyn, :call, 2}, {:"$M_EXPR", :run, 1}} in bound.unresolved_calls
      assert {{Fx.Dyn, :fun, 2}, {:"$M_EXPR", :"$F_EXPR", 1}} in bound.unresolved_calls

      assert bound.allowlisted_calls == []
    end

    test "an allowlisted site moves from unresolved to allowlisted, by name" do
      {:ok, %{bound: bound}} = build(dynamic_allowlist: [{Fx.Dyn, :fun, 2}])

      assert Enum.map(bound.unresolved_calls, &elem(&1, 0)) == [
               {Fx.Dyn, :apply_to, 2},
               {Fx.Dyn, :call, 2}
             ]

      assert Enum.map(bound.allowlisted_calls, &elem(&1, 0)) == [{Fx.Dyn, :fun, 2}]
    end

    test "a resource template is a node of its own kind, named by its uri template; nothing is unreadable" do
      {:ok, %{graph: g, bound: bound}} = build()

      # The specification identifies a template by its `uriTemplate`, as it identifies a
      # resource by its `uri`: two key spaces (a resource and a template are two lists on the
      # wire), so a template is its own kind and never collides with a resource whose uri is
      # the same string. Until this kind existed, the fixture's template was the one entry a
      # valid catalog could carry that the builder enumerated as unreadable (G-056).
      assert bound.unreadable_catalog_entries == []
      assert [template] = Enum.filter(g.nodes, &(&1.kind == :resource_template))
      assert template.id == Node.id({:resource_template, @server, "r://t/{x}"})
      assert template.level == :server
      assert length(Enum.filter(g.nodes, &(&1.kind == :resource))) == 1
    end

    test "callees outside the scope are neither nodes nor edges, and are enumerated by module" do
      {:ok, %{graph: g, bound: bound}} =
        build(modules: [Fx.Alpha, Fx.Beta, Fx.Gamma, Fx.Dyn, Fx.Catalog, Fx.Outward])

      assert :calendar in bound.external_callees
      refute Enum.any?(g.nodes, &(&1.id == Node.id({:module, @server, :calendar})))
      assert bound.external_callees == Enum.sort(bound.external_callees)
      # A dynamic target is not a callee outside the scope; it is an unresolved site.
      refute :"$M_EXPR" in bound.external_callees
    end

    test "a call a macro body makes at expansion time is an expansion call, not a runtime edge or callee" do
      # xref attributes such calls to the `MACRO-name` function. They run in the compiler, not
      # in the system, so they are neither :invoke edges nor callees outside the scope; they
      # are enumerated by their macro, because a reader of the bound must be able to see them.
      {:ok, %{graph: g, bound: bound}} = build()
      refute :elixir_quote in bound.external_callees

      # The fixture's own expansion call is exact. What `quote` itself compiles to is the
      # compiler's business and differs by Elixir version -- none on 1.17;
      # `:elixir_quote.shallow_validate_ast/1` on 1.18; `:elixir_quote.unquote/1` and
      # `:elixir_quote.validate_quote/1` on 1.20 (measured on the CI floor and head legs and
      # locally) -- so those calls are asserted by what they are, the quote machinery
      # (`:elixir_quote`, no other module) attributed to the macro, and not by a name that moves
      # every minor. Any other module called from the macro body is the fixture's, and exact.
      {compiler_calls, fixture_calls} =
        Enum.split_with(bound.macro_expansion_calls, &match?({_, {:elixir_quote, _, _}}, &1))

      assert fixture_calls == [{{Fx.MacroOnly, :"MACRO-twice", 2}, {Fx.MacroHelper, :note, 1}}]
      assert Enum.all?(compiler_calls, &match?({{Fx.MacroOnly, :"MACRO-twice", 2}, _}, &1))
      assert bound.macro_expansion_calls == Enum.sort(bound.macro_expansion_calls)

      # An in-scope module called only from a macro body: an expansion call, and no edge.
      helper = Node.id({:module, @server, Fx.MacroHelper})
      {:ok, %{graph: g2, bound: bound2}} = build(modules: @modules ++ [Fx.MacroHelper])
      refute Enum.any?(g2.edges, &(&1.to == helper))

      assert Enum.any?(
               bound2.macro_expansion_calls,
               &match?({{Fx.MacroOnly, :"MACRO-twice", 2}, {Fx.MacroHelper, :note, 1}}, &1)
             )

      _ = g
    end

    test "a tool with no implementing module is enumerated" do
      {:ok, %{bound: bound}} = build()
      assert bound.tools_without_module == [:write]
    end

    test "a tool whose named module is outside the scope is enumerated too, never a dangling edge" do
      {:ok, %{graph: g, bound: bound}} = build(tool_modules: %{echo: Not.In.Scope})
      assert bound.tools_without_module == [:echo, :write]
      refute Enum.any?(g.edges, &(&1.from == Node.id({:tool, @server, :echo})))
    end

    test "a module with no beam on the code path is enumerated, not invented" do
      {:ok, %{graph: g, bound: bound}} = build(modules: [Fx.Beta, Not.A.Module])
      assert bound.modules_without_beam == [Not.A.Module]
      refute Enum.any?(g.nodes, &(&1.id == Node.id({:module, @server, Not.A.Module})))
    end

    test "the sources used are named" do
      {:ok, %{bound: bound}} = build()
      assert bound.sources_used == [:catalog, :xref]
    end
  end

  describe "options" do
    test "server is required and must be a string" do
      assert {:error, {:missing, :server}} = Declared.build(modules: @modules)
      assert {:error, {:invalid, :server, :fx}} = Declared.build(server: :fx, modules: @modules)
    end

    test "modules or apps must be given; an unknown key is refused" do
      assert {:error, {:missing, :modules}} = Declared.build(server: @server)
      assert {:error, {:unknown_key, :signs}} = build(signs: %{})
    end

    test "apps: derives the module population from each .app file's modules key" do
      {:ok, %{graph: g}} = Declared.build(server: @server, apps: [:beam_mcp], level: :module)
      mods = Application.spec(:beam_mcp, :modules)

      assert Enum.sort(Enum.map(g.nodes, & &1.id)) ==
               Enum.sort([
                 Node.id({:server, @server}) | Enum.map(mods, &Node.id({:module, @server, &1}))
               ])
    end

    test "boundary reflection is refused by name until it is measured" do
      assert {:error, {:unsupported, :boundaries, :reflect}} =
               build(level: :boundary, boundaries: :reflect)
    end
  end

  describe "the :mfa level" do
    test "one node per function that calls or is called within scope, and edges between them" do
      {:ok, %{graph: g}} = build(level: :mfa, modules: [Fx.Alpha, Fx.Beta])
      alpha_run = Node.id({:module, @server, {Fx.Alpha, :run, 1}})
      beta_run = Node.id({:module, @server, {Fx.Beta, :run, 1}})
      assert Enum.any?(g.nodes, &(&1.id == alpha_run and &1.level == :mfa))
      assert {alpha_run, beta_run, :invoke, :declared} in keys(g.edges)
    end
  end

  describe "the :boundary level" do
    test "a host map collapses modules into their groups, drops self-loops, keeps the ungrouped enumerated" do
      map = %{
        Fx.Alpha => {:application, :grp},
        Fx.Beta => {:application, :grp},
        Fx.Gamma => {:boundary_module, Fx.Gamma}
      }

      {:ok, %{graph: g, bound: bound}} =
        build(
          level: :boundary,
          boundaries: map,
          modules: [Fx.Alpha, Fx.Beta, Fx.Gamma, Fx.Dyn],
          catalog: nil,
          tool_modules: %{}
        )

      grp = Node.id({:boundary, @server, :application, :grp})
      gam = Node.id({:boundary, @server, :boundary_module, Fx.Gamma})
      assert ids(Enum.filter(g.nodes, &(&1.kind == :module))) == Enum.sort([grp, gam])
      assert Enum.all?(Enum.filter(g.nodes, &(&1.kind == :module)), &(&1.level == :boundary))
      # Alpha -> Beta is inside :grp: a self-loop after collapse, and dropped.
      assert keys(g.edges) == []
      assert bound.ungrouped_modules == [Fx.Dyn]
    end

    test "a call across two groups is one edge between the groups, at the :boundary level" do
      map = %{Fx.Alpha => {:application, :one}, Fx.Beta => {:boundary_module, Fx.Beta}}

      {:ok, %{graph: g}} =
        build(
          level: :boundary,
          boundaries: map,
          modules: [Fx.Alpha, Fx.Beta],
          catalog: nil,
          tool_modules: %{}
        )

      one = Node.id({:boundary, @server, :application, :one})
      two = Node.id({:boundary, @server, :boundary_module, Fx.Beta})
      assert keys(g.edges) == [{one, two, :invoke, :declared}]
      assert Enum.all?(g.edges, &(&1.weight == nil and &1.sign == :unset))
    end

    test "a call into or out of an ungrouped module is enumerated, never an edge and never dropped" do
      # Alpha calls Beta. Beta is grouped; Alpha is not. The call cannot be an edge (one end has
      # no node at this level) and it must not vanish: the compiled code showed it.
      map = %{Fx.Beta => {:application, :grp}}

      {:ok, %{graph: g, bound: bound}} =
        build(
          level: :boundary,
          boundaries: map,
          modules: [Fx.Alpha, Fx.Beta],
          catalog: nil,
          tool_modules: %{}
        )

      assert bound.ungrouped_modules == [Fx.Alpha]
      assert bound.ungrouped_calls == [{{Fx.Alpha, :run, 1}, {Fx.Beta, :run, 1}}]
      assert keys(g.edges) == []
    end

    test "without a host map, modules group by their OTP application; those with none are enumerated" do
      {:ok, %{graph: g, bound: bound}} =
        build(level: :boundary, modules: [Fx.Alpha, Fx.Beta], catalog: nil, tool_modules: %{})

      app = Node.id({:boundary, @server, :application, :beam_mcp})
      assert Enum.any?(g.nodes, &(&1.id == app))
      assert bound.ungrouped_modules == []
    end
  end

  describe "refusals by name" do
    defmodule DoubledCatalog do
      @behaviour BeamMCP.Catalog
      @impl true
      def capabilities do
        t = %BeamMCP.ToolSpec{
          name: :echo,
          command_class: :observe,
          mode: :read_only,
          description: "x"
        }

        %{tools: [t, t], resources: [], prompts: []}
      end
    end

    # Until 1.0.2 `Catalog.validate/1` admitted a tool named twice, and the build refused it
    # one step later as a graph with a repeated node. The catalog is now refused as a catalog,
    # at the check every build makes first, with the tool named.
    test "a catalog naming one tool twice is refused as a catalog, with the tool named" do
      assert {:error, {:invalid, :catalog, message}} =
               Declared.build(server: @server, modules: [Fx.Beta], catalog: DoubledCatalog)

      assert message =~ ~s(names the tool "echo" more than once)
    end

    test "an application no .app file describes is refused by name, not built as empty" do
      assert {:error, {:unknown_app, :no_such_app_zz}} =
               Declared.build(server: @server, apps: [:no_such_app_zz])
    end

    test "a module or app list holding a non-atom is refused by name" do
      assert {:error, {:invalid, :modules, ["NotAnAtom"]}} =
               Declared.build(server: @server, modules: ["NotAnAtom"])

      assert {:error, {:invalid, :apps, ["beam_mcp"]}} =
               Declared.build(server: @server, apps: ["beam_mcp"])
    end

    defmodule PlainMapTool do
      @behaviour BeamMCP.Catalog
      @impl true
      def capabilities, do: %{tools: [%{name: :plain}], resources: [], prompts: []}
    end

    test "a catalog the package's own contract check refuses is refused here by the same reason, and never read" do
      assert {:error, {:invalid, :catalog, reason}} = build(catalog: PlainMapTool)
      assert reason =~ "ToolSpec"
      assert {:error, {:invalid, :catalog, reason2}} = build(catalog: :not_a_catalog)
      assert reason2 =~ "capabilities/0"
    end

    test "each malformed option is refused by its name" do
      assert {:error, {:invalid, :catalog, "nope"}} = build(catalog: "nope")
      assert {:error, {:invalid, :boundaries, [:x]}} = build(boundaries: [:x])

      assert {:error, {:invalid, :modules, :not_a_list}} =
               Declared.build(server: @server, modules: :not_a_list)

      assert {:error, {:invalid, :apps, :not_a_list}} =
               Declared.build(server: @server, apps: :not_a_list)

      assert {:error, {:invalid, :modules, :both_modules_and_apps}} = build(apps: [:beam_mcp])
      assert {:error, {:invalid, :level, :neuropil}} = build(level: :neuropil)
      assert {:error, {:invalid, :opts, nil}} = Declared.build(nil)
    end
  end

  describe "the tree as its own fixture" do
    test "the bound's unresolved calls are exactly what xref reports for the package" do
      mods = Application.spec(:beam_mcp, :modules)
      {:ok, %{bound: bound}} = Declared.build(server: "beam_mcp", modules: mods)

      {:ok, ref} = :xref.start([])
      :xref.set_default(ref, warnings: false, verbose: false)

      for m <- mods,
          {_, _, file} <- [:code.get_object_code(m)],
          do: {:ok, _} = :xref.add_module(ref, file)

      {:ok, uc} = :xref.q(ref, ~c"UC")
      :xref.stop(ref)

      assert bound.unresolved_calls == Enum.sort(uc)
      assert bound.external_callees == Enum.sort(Enum.uniq(bound.external_callees))
      assert length(bound.external_callees) > 1

      # The host's dispatch function is called from Server.dispatch/3, the site that emits the
      # telemetry span around it (013); before that it was validate_and_dispatch/3.
      assert {{BeamMCP.Server, :dispatch, 3}, {:"$M_EXPR", :"$F_EXPR", 3}} in bound.unresolved_calls
    end
  end
end
