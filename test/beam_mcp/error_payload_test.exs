# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.ErrorPayloadTest do
  @moduledoc """
  An error crossing the wire carries JSON, not Elixir.

  A client has no reason to know what language the server is written in, and no way to parse
  its term syntax. `inspect/1` output in a response is both unusable and a disclosure of
  implementation detail across the boundary this package exists to keep clean.
  """
  use ExUnit.Case, async: true

  alias BeamMCP.Server

  defmodule Catalog do
    @behaviour BeamMCP.Catalog

    @impl true
    def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

    defp all_tools do
      [
        %BeamMCP.ToolSpec{
          name: :widget,
          command_class: :observe,
          mode: :read_only,
          description: "d",
          input_schema: %{
            "type" => "object",
            "properties" => %{"a" => %{"type" => "string"}},
            "required" => ["a"]
          }
        }
      ]
    end
  end

  defp call(dispatch, args) do
    Server.new(catalog: Catalog, dispatch: dispatch)
    |> Server.handle_message(%{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "widget", "arguments" => args}
    })
    |> elem(1)
  end

  defp ok_dispatch, do: fn _n, a, _o -> {:ok, a} end

  # Elixir syntax that must never appear in a wire payload: map literals, bare atoms.
  defp elixir_syntax?(text), do: text =~ ~r/%\{|(?<![\w:]):[a-z_]+\b/

  test "a validation failure carries structured fields, not an inspected map" do
    r = call(ok_dispatch(), %{})

    err = r["result"]["structuredContent"]["error"]

    assert is_map(err), "the error is a JSON object a client can read, not a stringified term"
    assert err["tool"] == "widget"
    assert err["reason"] =~ "required"
    refute elixir_syntax?(Jason.encode!(err))
  end

  test "the human-readable content carries no Elixir syntax either" do
    r = call(ok_dispatch(), %{})

    text = hd(r["result"]["content"])["text"]

    refute elixir_syntax?(text),
           "the text a user is shown must not be an inspected Elixir term: #{text}"

    assert text =~ "widget"
    assert text =~ "required"
  end

  test "a host's error term is carried as JSON, not as an inspected term" do
    r =
      call(fn _n, _a, _o -> {:error, %{code: "upstream_timeout", retry_after: 30}} end, %{
        "a" => "x"
      })

    err = r["result"]["structuredContent"]["error"]

    assert err["code"] == "upstream_timeout"
    assert err["retry_after"] == 30
    refute elixir_syntax?(Jason.encode!(err))
  end

  test "a host's plain-string error survives unchanged" do
    r = call(fn _n, _a, _o -> {:error, "upstream unavailable"} end, %{"a" => "x"})

    assert r["result"]["structuredContent"]["error"] == "upstream unavailable"
    assert hd(r["result"]["content"])["text"] == "upstream unavailable"
  end

  # The common idioms a host reaches for, which crashed the request before structs were
  # encoded by rule (Map.new/2 on a struct goes through Enumerable): `{:error, exception}` and
  # a calendar value in a result. Any other struct is its type alone, so a field a host's
  # encoder would hide is never sent.
  defmodule Hidden do
    @derive {Jason.Encoder, only: [:shown]}
    defstruct shown: "visible", secret: "HIDDEN-FIELD"
  end

  defmodule Plain do
    defstruct a: 1, b: [:x]
  end

  test "a host's exception, calendar value and struct reach the client as JSON, never a crash" do
    error = call(fn _n, _a, _o -> {:error, %RuntimeError{message: "it broke"}} end, %{"a" => "y"})
    assert error["result"]["isError"]

    assert error["result"]["structuredContent"]["error"] == %{
             "type" => "RuntimeError",
             "message" => "it broke"
           }

    at = ~U[2026-01-01 00:00:00Z]
    ok = call(fn _n, _a, _o -> {:ok, %{"at" => at, "on" => ~D[2026-01-02]}} end, %{"a" => "y"})
    refute ok["error"], inspect(ok)

    assert ok["result"]["structuredContent"] == %{
             "at" => "2026-01-01T00:00:00Z",
             "on" => "2026-01-02"
           }

    hidden = call(fn _n, _a, _o -> {:error, %Hidden{}} end, %{"a" => "y"})
    assert hidden["result"]["structuredContent"]["error"] == %{"type" => inspect(Hidden)}
    refute inspect(hidden) =~ "HIDDEN-FIELD"

    plain = call(fn _n, _a, _o -> {:error, %Plain{}} end, %{"a" => "y"})
    assert plain["result"]["structuredContent"]["error"] == %{"type" => inspect(Plain)}
  end

  test "every error result is still flagged isError" do
    assert call(ok_dispatch(), %{})["result"]["isError"]
    assert call(fn _n, _a, _o -> {:error, "x"} end, %{"a" => "y"})["result"]["isError"]
  end
end
