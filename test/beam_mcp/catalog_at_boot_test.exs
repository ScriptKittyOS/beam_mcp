# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.CatalogAtBootTest do
  # `{BeamMCP.Catalog, catalog: M}` in a supervision tree: the startup check an HTTP host
  # otherwise lacks (its transport checks only the export, and a catalog the server refuses is
  # answered 500 on every request).
  use ExUnit.Case, async: true

  alias BeamMCP.Transport.HTTP

  def tool!(name, pattern) do
    %BeamMCP.ToolSpec{
      name: name,
      command_class: :observe,
      mode: :read_only,
      description: "Looks up.",
      input_schema: %{
        "type" => "object",
        "properties" => %{"id" => %{"type" => "string", "pattern" => pattern}}
      }
    }
  end

  defmodule Good do
    @behaviour BeamMCP.Catalog
    def capabilities,
      do: %{
        tools: [BeamMCP.CatalogAtBootTest.tool!(:lookup, "^[a-z]+$")],
        resources: [],
        prompts: []
      }
  end

  # A pattern the default reading refuses (an atomic group) and :pcre reads.
  defmodule Atomic do
    @behaviour BeamMCP.Catalog
    def capabilities,
      do: %{
        tools: [BeamMCP.CatalogAtBootTest.tool!(:lookup, "^(?>[a-z]+)$")],
        resources: [],
        prompts: []
      }
  end

  # Two tools with one name: the 1.0.2 row of UPGRADING.md.
  defmodule Twice do
    @behaviour BeamMCP.Catalog
    def capabilities do
      t = BeamMCP.CatalogAtBootTest.tool!(:lookup, "^[a-z]+$")
      %{tools: [t, t], resources: [], prompts: []}
    end
  end

  # A child after the check, to show whether the tree got past it.
  defmodule After do
    def child_spec(test), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [test]}}

    def start_link(test) do
      send(test, :after_started)
      :ignore
    end
  end

  defp start_tree(children) do
    Process.flag(:trap_exit, true)
    Supervisor.start_link(children, strategy: :one_for_one)
  end

  test "a catalog validate/2 accepts starts nothing, and the tree goes on" do
    assert {:ok, sup} = start_tree([{BeamMCP.Catalog, catalog: Good}, {After, self()}])
    assert_received :after_started

    # A temporary child that answers :ignore is not kept: the tree holds nothing of the check.
    assert [{After, :undefined, :worker, _}] = Supervisor.which_children(sup)

    Supervisor.stop(sup)
  end

  test "a catalog validate/2 refuses fails the tree's start, with the reason, before the next child" do
    for {catalog, said} <- [
          {Atomic, "an atomic group"},
          {Twice, "lookup"}
        ] do
      assert {:error, {:shutdown, {:failed_to_start_child, {BeamMCP.Catalog, ^catalog}, error}}} =
               start_tree([{BeamMCP.Catalog, catalog: catalog}, {After, self()}])

      assert {:invalid_catalog, ^catalog, reason} = error
      assert {:error, ^reason} = BeamMCP.Catalog.validate(catalog)
      assert reason =~ said
      refute_received :after_started
    end
  end

  test "the check reads patterns in the dialect it is given" do
    assert {:ok, sup} =
             start_tree([{BeamMCP.Catalog, catalog: Atomic, pattern_dialect: :pcre}])

    Supervisor.stop(sup)
  end

  test "the child spec refuses what it cannot check, when it is built" do
    for opts <- [
          [],
          [catalog: nil],
          [catalog: true],
          [catalog: "Good"],
          [catalog: Good, pattern_dialect: :perl],
          [catalog: Good, dispatch: &Function.identity/1]
        ] do
      assert_raise ArgumentError, fn -> BeamMCP.Catalog.child_spec(opts) end
    end

    assert %{id: {BeamMCP.Catalog, Good}, restart: :temporary} =
             BeamMCP.Catalog.child_spec(catalog: Good)
  end

  test "an HTTP host with the check does not come up on a catalog the transport would answer 500" do
    # The transport alone starts on this catalog: its init checks only the export.
    http = [
      catalog: Atomic,
      dispatch: fn _, args, _ -> {:ok, args} end,
      authorize: fn _ -> :ok end,
      allowed_origins: :any
    ]

    assert %{} = HTTP.init(http)

    assert {:error, {:shutdown, {:failed_to_start_child, {BeamMCP.Catalog, Atomic}, _}}} =
             start_tree([
               {BeamMCP.Catalog, catalog: Atomic},
               {Bandit, plug: {HTTP, http}, port: 0, ip: {127, 0, 0, 1}}
             ])
  end
end
