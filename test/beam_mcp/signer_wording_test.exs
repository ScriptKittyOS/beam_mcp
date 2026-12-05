# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.SignerWordingTest do
  # How this package's pages speak of the signers in `beam_mcp_signer`. From 1.1.0 they lead
  # with ML-DSA-87 and ECDSA P-384; Ed25519 is kept there for hosts that already sign with it
  # and is not recommended for new use, since the CNSA 2.0 suite lists no EdDSA. No page calls
  # any signer "the reference implementation", and none claims that a signature or a handshake
  # is safe against a quantum adversary or complies with a suite: what is measured is stated
  # instead (docs/crypto-posture.md, the README's "Post-quantum TLS, measured").
  use ExUnit.Case, async: true

  @self "test/beam_mcp/signer_wording_test.exs"

  defp tracked(prefixes) do
    {out, 0} = System.cmd("git", ["ls-files", "-z", "--" | prefixes])
    String.split(out, <<0>>, trim: true)
  end

  # A sentence may wrap: each file is read as one line.
  defp flat(file), do: file |> File.read!() |> String.replace(~r/\s+/, " ")

  test "no page or module doc calls a signer the reference implementation" do
    hits =
      for f <- tracked(["docs", "lib", "README.md"]), flat(f) =~ "reference implementation", do: f

    assert hits == []
  end

  test "the pages that name the Ed25519 signer say it is not recommended for new use" do
    for f <- [
          "docs/crypto-posture.md",
          "docs/connectome.md",
          "docs/connectome-canonical.md",
          "lib/beam_mcp/signer.ex"
        ] do
      assert flat(f) =~ "not recommended for new use", f
    end

    posture = flat("docs/crypto-posture.md")
    assert posture =~ "the CNSA 2.0 algorithm suite lists ML-DSA-87 for signatures"
    assert posture =~ "and lists no EdDSA"
  end

  test "no tracked file claims quantum safety or compliance with a suite" do
    claim =
      ~r/quantum[- ](safe|proof|resistant|secure)|CNSA (2\.0 )?[- ]?compliant|compliant with CNSA/i

    hits =
      for f <- tracked([]),
          f != @self,
          File.regular?(f),
          String.valid?(text = File.read!(f)),
          text |> String.replace(~r/\s+/, " ") |> String.match?(claim),
          do: f

    assert hits == []
  end
end
