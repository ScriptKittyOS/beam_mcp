# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.CBOMTest do
  # docs/cbom.cdx.json, the provisional cryptographic bill of materials, held to the code: the
  # digests the package computes are exactly `Canonical.algorithms/0`, and the TLS algorithms it
  # lists as host-configured are exactly the ones test/beam_mcp/transport/pq_tls_test.exs
  # measures. A change on either side without the other fails here.
  use ExUnit.Case, async: true

  alias BeamMCP.Connectome.Canonical

  @path Path.expand("../../docs/cbom.cdx.json", __DIR__)
  @bom @path |> File.read!() |> Jason.decode!()

  defp property(component, name) do
    Enum.find_value(component["properties"] || [], fn
      %{"name" => ^name, "value" => value} -> value
      _ -> nil
    end)
  end

  defp scoped(prefix) do
    Enum.filter(@bom["components"], &String.starts_with?(property(&1, "beam_mcp:scope"), prefix))
  end

  test "a CycloneDX 1.6 document, every component a cryptographic asset with its scope" do
    assert %{"bomFormat" => "CycloneDX", "specVersion" => "1.6"} = @bom
    assert @bom["metadata"]["component"]["name"] == "beam_mcp"

    for c <- @bom["components"] do
      assert c["type"] == "cryptographic-asset", inspect(c["name"])

      assert property(c, "beam_mcp:scope") =~ ~r/\A(package|host-configured): /,
             inspect(c["name"])
    end
  end

  test "the package's own cryptography is the canonical digest, exactly Canonical.algorithms/0" do
    names = %{"SHA-256" => :sha256, "SHA-384" => :sha384, "SHA-512" => :sha512}
    package = scoped("package")

    assert Enum.map(package, &Map.fetch!(names, &1["name"])) == Canonical.algorithms()

    assert Enum.all?(
             package,
             &(&1["cryptoProperties"]["algorithmProperties"]["primitive"] == "hash")
           )
  end

  test "the host-configured TLS algorithms are the ones the post-quantum TLS tests measure" do
    host = scoped("host-configured")

    assert host
           |> Enum.map(&property(&1, "beam_mcp:tls-group"))
           |> Enum.reject(&is_nil/1)
           |> Enum.sort() ==
             ["mlkem1024", "secp384r1mlkem1024", "x25519mlkem768"]

    assert host |> Enum.map(&property(&1, "beam_mcp:tls-signature")) |> Enum.reject(&is_nil/1) ==
             ["mldsa87"]
  end

  test "it ships in the package, beside the pages that link it" do
    assert "docs/cbom.cdx.json" in Mix.Project.config()[:package][:files]
  end
end
