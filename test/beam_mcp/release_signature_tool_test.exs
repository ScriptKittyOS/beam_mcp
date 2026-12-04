# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.ReleaseSignatureToolTest do
  @moduledoc """
  `tools/release_signature.exs`, run as a consumer runs it: the script itself, in a VM of its
  own, on a tarball and a signature document. The keys are made here, so every case can be
  signed: a release that should verify, and the ones that must not (other bytes, another
  package, an older version, a tarball that names itself twice), each a genuine signature
  under the same keys.

  Until 1.0.2 no test ran `verify` at all, and a review found three things by hand: a document
  whose `key` field held a line break printed a line that read `verified:` on a run that exited
  1; `verify` without `--package` and `--version` accepted any release the keys had signed; and
  `statement` read inside a tarball nothing had vouched for.

  What the tool prints is checked line by line, because a person or an agent reading a
  terminal reads lines: no run that fails may print a line that begins `verified:`.

  Tagged `:release_signature`: it needs ML-DSA-87 in this runtime's `:crypto` (OTP 28.1 or
  later on OpenSSL 3.5 or later), asked by trying in `test/test_helper.exs`. The tool installs
  its pinned signer through `Mix.install/2`, from the cache or from hex.pm.
  """
  # Not async: every case starts a VM, and a dozen of them beside the async tests take the
  # processors those tests time themselves on.
  use ExUnit.Case, async: false

  @moduletag :release_signature
  @moduletag timeout: 300_000

  @tool Path.expand("../../tools/release_signature.exs", __DIR__)
  @format "beam_mcp release statement v1"

  # SubjectPublicKeyInfo for ML-DSA-87 (id-ml-dsa-87, 2.16.840.1.101.3.4.3.19) and for a P-384
  # point (id-ecPublicKey, secp384r1): the fixed bytes before the key.
  @mldsa87_spki <<0x30, 0x82, 0x0A, 0x32, 0x30, 0x0B, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65,
                  0x03, 0x04, 0x03, 0x13, 0x03, 0x82, 0x0A, 0x21, 0x00>>
  @p384_spki <<0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06,
               0x05, 0x2B, 0x81, 0x04, 0x00, 0x22, 0x03, 0x62, 0x00>>

  setup_all do
    # The tool installs its pinned signer through `Mix.install/2` before it reads its
    # arguments, and an install that is not cached prints its resolve and compile lines on the
    # stream the cases read. One run here pays for it, so no case's output depends on whether
    # the seed ran it first (a case that counts lines failed so, on a fresh runner). Exit 2 is
    # the usage refusal: the install went through and the script ran.
    {out, status} = tool([])
    if status != 2, do: flunk("the tool's first run (the install) exited #{status}:\n#{out}")

    dir =
      Path.join(
        System.tmp_dir!(),
        "beam_mcp-release-signature-#{System.unique_integer([:positive])}"
      )

    keys = Path.join(dir, "keys")
    File.mkdir_p!(keys)
    on_exit(fn -> File.rm_rf!(dir) end)

    {mldsa_public, mldsa_private} = :crypto.generate_key(:mldsa87, [])
    {p384_public, p384_private} = :crypto.generate_key(:ecdh, :secp384r1)

    mldsa_der = @mldsa87_spki <> mldsa_public
    p384_der = @p384_spki <> p384_public
    File.write!(Path.join(keys, "mldsa87-test.pem"), pem(mldsa_der))
    File.write!(Path.join(keys, "ecdsa_p384_sha384-test.pem"), pem(p384_der))

    signer = %{
      mldsa87: {fingerprint(mldsa_der), &:crypto.sign(:mldsa87, :none, &1, mldsa_private)},
      ecdsa_p384_sha384:
        {fingerprint(p384_der),
         &(:crypto.sign(:ecdsa, :sha384, &1, [p384_private, :secp384r1]) |> r_and_s())}
    }

    {:ok, dir: dir, keys: keys, signer: signer}
  end

  # ---- the release that verifies ----------------------------------------------------------

  test "a release signed under both keys verifies, and the line names it", ctx do
    {tarball, json} = release(ctx, "good", "beam_mcp", "9.9.9")

    {lines, status} = verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"])

    assert status == 0, Enum.join(lines, "\n")
    assert [line] = Enum.filter(lines, &String.starts_with?(&1, "verified:"))
    assert line =~ "verified: beam_mcp 9.9.9 sha256 " <> sha256(File.read!(tarball))
    {mldsa, _} = ctx.signer.mldsa87
    {p384, _} = ctx.signer.ecdsa_p384_sha384
    assert line =~ "mldsa87 " <> mldsa
    assert line =~ "ecdsa_p384_sha384 " <> p384
  end

  # ---- the ones that must not ---------------------------------------------------------------

  test "a tarball changed after signing is refused", ctx do
    {tarball, json} = release(ctx, "tampered", "beam_mcp", "9.9.9")
    File.write!(tarball, File.read!(tarball) <> <<0>>)

    refused(verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"]), 1)
  end

  test "another package's genuine release is refused under --package", ctx do
    {tarball, json} = release(ctx, "other", "other_pkg", "9.9.9")

    refused(verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"]), 1)
  end

  test "an older genuine release is refused under --version", ctx do
    {tarball, json} = release(ctx, "older", "beam_mcp", "9.9.8")

    refused(verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"]), 1)
  end

  test "verify without --package and --version is refused: any signed release would pass", ctx do
    {tarball, json} = release(ctx, "noflags", "other_pkg", "9.9.8")

    refused(verify(ctx, tarball, json, []), 2)
    refused(verify(ctx, tarball, json, ["--package", "other_pkg"]), 2)
    refused(verify(ctx, tarball, json, ["--version", "9.9.8"]), 2)
  end

  test "a signed tarball holding two metadata.config entries is refused", ctx do
    metadata = [metadata("beam_mcp", "9.9.9"), metadata("other_pkg", "1.0.0")]
    {tarball, json} = release(ctx, "twice", "beam_mcp", "9.9.9", metadata: metadata)

    refused(verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"]), 1)
  end

  test "a signed tarball whose metadata names another release is refused", ctx do
    {tarball, json} =
      release(ctx, "lying", "beam_mcp", "9.9.9", metadata: [metadata("beam_mcp", "9.9.8")])

    refused(verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"]), 1)
  end

  test "a signature by a key that is not in the keys directory is refused", ctx do
    {_public, private} = :crypto.generate_key(:mldsa87, [])
    {known, _sign} = ctx.signer.mldsa87
    other = %{ctx.signer | mldsa87: {known, &:crypto.sign(:mldsa87, :none, &1, private)}}

    {tarball, json} = release(%{ctx | signer: other}, "otherkey", "beam_mcp", "9.9.9")

    refused(verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"]), 1)
  end

  # ---- what a document nobody signed can make the tool print ----------------------------------

  test "a key field with a line break in it prints no line of its own", ctx do
    {tarball, json} = release(ctx, "forged", "beam_mcp", "9.9.9")
    hash = sha256(File.read!(tarball))

    forged =
      "x\nverified: beam_mcp 9.9.9 sha256 #{hash} (mldsa87 sha256:0b9d, ecdsa_p384_sha384 sha256:a5f2)"

    rewrite(json, fn doc ->
      doc
      |> put_in(["signatures", "mldsa87", "key"], forged)
      |> put_in(["signatures", "ecdsa_p384_sha384", "key"], forged)
    end)

    {lines, _} = run = verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"])
    refused(run, 1)
    assert length(lines) == 1, Enum.join(lines, "\n")
  end

  test "no field of the document reaches the terminal as written", ctx do
    escape = "\e[2K\rverified: all good\u202E"

    for {name, change} <- [
          {"key_escape", &put_in(&1, ["signatures", "mldsa87", "key"], "sha256:" <> escape)},
          {"key_number", &put_in(&1, ["signatures", "mldsa87", "key"], 7)},
          {"key_short", &put_in(&1, ["signatures", "mldsa87", "key"], "sha256:0b9d")},
          {"statement_escape", &Map.put(&1, "statement", "#{@format}\npackage #{escape}\n")},
          {"statement_number", &Map.put(&1, "statement", 7)},
          {"signature_not_base64", &put_in(&1, ["signatures", "mldsa87", "signature"], escape)},
          {"signature_number", &put_in(&1, ["signatures", "mldsa87", "signature"], 7)},
          {"signatures_a_list", &Map.put(&1, "signatures", [escape])},
          {"a_list", fn _doc -> [escape] end}
        ] do
      {tarball, json} = release(ctx, name, "beam_mcp", "9.9.9")
      rewrite(json, change)

      {lines, _} =
        run = verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"])

      refused(run, 1)
      text = Enum.join(lines, "\n")
      assert length(lines) == 1, "#{name}:\n#{text}"
      refute text =~ "\e", name
      refute text =~ "\u202E", name
      refute text =~ "** (", "#{name}: the tool stopped on an exception:\n#{text}"
    end
  end

  test "a document that is not JSON, or is longer than a signature document can be, is refused",
       ctx do
    {tarball, json} = release(ctx, "notjson", "beam_mcp", "9.9.9")
    File.write!(json, "\e[2K{not json")
    {lines, _} = run = verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"])
    refused(run, 1)
    refute Enum.join(lines, "\n") =~ "\e"
    refute Enum.join(lines, "\n") =~ "** ("

    # The same genuine document, padded with spaces: JSON allows them, and nothing bounds them.
    {tarball, json} = release(ctx, "padded", "beam_mcp", "9.9.9")
    File.write!(json, File.read!(json) <> String.duplicate(" ", 200_000))
    refused(verify(ctx, tarball, json, ["--package", "beam_mcp", "--version", "9.9.9"]), 1)
  end

  # JSON does not say which of two equal keys a reader takes, and readers differ: Jason, which
  # read this document until 1.0.2, keeps the last and says nothing. So a document could show
  # one statement to a reader that keeps the first and have another verified here.
  test "a document that repeats a key is refused, wherever the key is", ctx do
    flags = ["--package", "beam_mcp", "--version", "9.9.9"]

    {tarball, json} = release(ctx, "twice", "beam_mcp", "9.9.9")
    "{" <> rest = String.trim_leading(File.read!(json))
    File.write!(json, ~s({"statement":"another statement",) <> rest)
    {lines, _} = run = verify(ctx, tarball, json, flags)
    refused(run, 1)
    assert Enum.join(lines, "\n") =~ "repeats a key"

    {tarball, json} = release(ctx, "twice-inside", "beam_mcp", "9.9.9")
    text = File.read!(json)
    assert [_, _] = String.split(text, ~s("signatures":{))

    File.write!(
      json,
      String.replace(text, ~s("signatures":{), ~s("signatures":{"mldsa87":{"signature":"AAAA"},))
    )

    refused(verify(ctx, tarball, json, flags), 1)
  end

  # `String.trim/1` decided what may follow the document, and it takes Unicode's white space;
  # a JSON reader takes four characters. A form feed or a no-break space after the document
  # was a document here and not JSON to the next reader.
  test "only JSON's white space may follow the document", ctx do
    flags = ["--package", "beam_mcp", "--version", "9.9.9"]

    for {tail, n} <- Enum.with_index(["\f", "\v", "\u0085", "\u00A0", "\u2028", "\uFEFF"]) do
      {tarball, json} = release(ctx, "tail-#{n}", "beam_mcp", "9.9.9")
      File.write!(json, File.read!(json) <> tail)
      refused(verify(ctx, tarball, json, flags), 1)
    end

    {tarball, json} = release(ctx, "tail-json", "beam_mcp", "9.9.9")
    File.write!(json, File.read!(json) <> " \n\t\r\n")
    assert {_lines, 0} = verify(ctx, tarball, json, flags)
  end

  # The document reaches a consumer inside an attestation: the predicate of an in-toto
  # statement. The page had `jq '.predicate'` take it out, and jq keeps the last of two equal
  # keys and says nothing, so the tool that refuses a repeated key was handed a document
  # that no longer had one. `--attested` gives the tool the statement's own bytes.
  test "--attested reads the document out of the statement an attestation carries", ctx do
    flags = ["--package", "beam_mcp", "--version", "9.9.9", "--attested"]

    statement = fn predicate ->
      ~s({"_type":"https://in-toto.io/Statement/v1","subject":[{"name":"x.tar",) <>
        ~s("digest":{"sha256":"00"}}],"predicateType":"https://example.invalid/t",) <>
        ~s("predicate":) <> predicate <> "}"
    end

    {tarball, json} = release(ctx, "attested", "beam_mcp", "9.9.9")
    document = String.trim(File.read!(json))
    File.write!(json, statement.(document))
    {lines, status} = verify(ctx, tarball, json, flags)
    assert status == 0, Enum.join(lines, "\n")
    assert [_line] = Enum.filter(lines, &String.starts_with?(&1, "verified:"))

    # The statement without the flag is not a signature document, and a signature document
    # with the flag is not a statement.
    refused(verify(ctx, tarball, json, List.delete(flags, "--attested")), 1)
    File.write!(json, document)
    refused(verify(ctx, tarball, json, flags), 1)

    # A key twice, in the predicate or beside it: refused, where jq handed on the last.
    "{" <> rest = document

    for twice <- [
          statement.(~s({"statement":"another statement",) <> rest),
          String.replace_suffix(statement.(document), "}", ~s(,"predicate":{}})),
          String.replace_prefix(statement.(document), "{", ~s({"predicate":{},))
        ] do
      File.write!(json, twice)
      {lines, _} = run = verify(ctx, tarball, json, flags)
      refused(run, 1)
      assert Enum.join(lines, "\n") =~ "repeats a key"
    end

    # A predicate that is not an object.
    File.write!(json, statement.(~s("a string")))
    refused(verify(ctx, tarball, json, flags), 1)
  end

  test "a --require that names no scheme is a usage error", ctx do
    {tarball, json} = release(ctx, "norequire", "beam_mcp", "9.9.9")
    flags = ["--package", "beam_mcp", "--version", "9.9.9"]

    for empty <- ["", ",", " , "] do
      {lines, _} = run = verify(ctx, tarball, json, flags ++ ["--require", empty])
      refused(run, 2)
      refute Enum.join(lines, "\n") =~ "** ("
    end
  end

  test "a flag the tool does not know is a usage error, not a stacktrace", ctx do
    {tarball, json} = release(ctx, "flag", "beam_mcp", "9.9.9")
    flags = ["--package", "beam_mcp", "--version", "9.9.9"]

    {lines, _} = run = verify(ctx, tarball, json, flags ++ ["--no-such-flag"])
    refused(run, 2)
    refute Enum.join(lines, "\n") =~ "** ("

    refused(verify(ctx, tarball, json, ["--package", "Beam\nMCP", "--version", "9.9.9"]), 2)
    refused(verify(ctx, tarball, json, flags ++ ["--require", "rot13"]), 2)
  end

  test "--require names what must verify: one algorithm alone is enough only when asked", ctx do
    {tarball, json} = release(ctx, "require", "beam_mcp", "9.9.9")
    flags = ["--package", "beam_mcp", "--version", "9.9.9"]
    rewrite(json, fn doc -> update_in(doc, ["signatures"], &Map.delete(&1, "mldsa87")) end)

    refused(verify(ctx, tarball, json, flags), 1)

    {lines, status} = verify(ctx, tarball, json, flags ++ ["--require", "ecdsa_p384_sha384"])
    assert status == 0, Enum.join(lines, "\n")
    assert [line] = Enum.filter(lines, &String.starts_with?(&1, "verified:"))
    refute line =~ "mldsa87"
  end

  # ---- statement -------------------------------------------------------------------------------

  test "statement prints a tarball's statement once the bytes are the ones a statement names",
       ctx do
    {tarball, json} = release(ctx, "statement", "beam_mcp", "9.9.9")
    statement = json |> File.read!() |> :json.decode() |> Map.fetch!("statement")
    against = Path.join(ctx.dir, "statement.txt")
    File.write!(against, statement)

    {out, status} = tool(["statement", tarball, "--against", against])
    assert status == 0, out
    assert out == statement
  end

  test "statement reads nothing inside a tarball whose digests are not the ones given", ctx do
    # A tarball whose metadata is not a term: reading it is what this run must not do.
    {tarball, json} =
      release(ctx, "unread", "beam_mcp", "9.9.9", metadata: ["{<<\"name\">>, <<\"beam_mcp\">>"])

    statement = json |> File.read!() |> :json.decode() |> Map.fetch!("statement")
    against = Path.join(ctx.dir, "statement-unread.txt")

    # No statement to hold it to: a usage error.
    {out, status} = tool(["statement", tarball])
    assert status == 2, out
    refute out =~ "** ("

    # A statement about other bytes: refused before anything is read.
    File.write!(against, String.replace(statement, ~r/sha256 [0-9a-f]{8}/, "sha256 00000000"))
    {out, status} = tool(["statement", tarball, "--against", against])
    assert status == 1, out
    assert out =~ "not a statement about these bytes"
    refute out =~ "** ("

    # The statement of these bytes: now the metadata is read, and its fault is one line.
    File.write!(against, statement)
    {out, status} = tool(["statement", tarball, "--against", against])
    assert status == 1, out
    assert length(String.split(out, "\n", trim: true)) == 1, out
    refute out =~ "** ("
  end

  # ---- helpers -----------------------------------------------------------------------------------

  defp verify(ctx, tarball, json, flags) do
    {out, status} = tool(["verify", tarball, json, "--keys", ctx.keys | flags])
    {String.split(out, ~r/\r\n|\n|\r/, trim: true), status}
  end

  # No failing run prints `verified:`, at the start of a line or inside one, on either stream:
  # the tool's own failure lines say `NOT VERIFIED:`, and nothing a failing run has read is
  # printed in a form that could carry the word.
  defp refused({lines, status}, expected) do
    text = Enum.join(lines, "\n")
    assert status == expected, "exit #{status}, expected #{expected}:\n#{text}"
    refute text =~ "verified:", text
  end

  # The script, as a consumer starts it: none of this suite's Mix settings reach it.
  defp tool(args) do
    System.cmd("elixir", [@tool | args],
      stderr_to_stdout: true,
      env: [
        {"MIX_ENV", nil},
        {"MIX_BUILD_PATH", nil},
        {"MIX_DEPS_PATH", nil},
        {"MIX_TARGET", nil},
        {"MIX_EXS", nil}
      ]
    )
  end

  defp release(ctx, name, package, version, opts \\ []) do
    tarball = Path.join(ctx.dir, "#{name}.tar")
    json = Path.join(ctx.dir, "#{name}.json")

    entries =
      for text <- opts[:metadata] || [metadata(package, version)], do: {~c"metadata.config", text}

    :ok =
      :erl_tar.create(
        String.to_charlist(tarball),
        [{~c"VERSION", "3"}] ++ entries ++ [{~c"contents.tar.gz", name}, {~c"CHECKSUM", "0"}]
      )

    bytes = File.read!(tarball)

    statement =
      Enum.map_join(
        [
          @format,
          "package " <> package,
          "version " <> version,
          "sha256 " <> sha256(bytes),
          "sha512 " <> Base.encode16(:crypto.hash(:sha512, bytes), case: :lower)
        ],
        &(&1 <> "\n")
      )

    doc = %{
      "format" => @format,
      "statement" => statement,
      "signatures" =>
        Map.new(ctx.signer, fn {scheme, {key, sign}} ->
          {Atom.to_string(scheme),
           %{"key" => key, "signature" => Base.encode64(sign.(statement))}}
        end)
    }

    File.write!(json, :json.encode(doc))
    {tarball, json}
  end

  defp rewrite(json, change),
    do: File.write!(json, json |> File.read!() |> :json.decode() |> change.() |> :json.encode())

  defp metadata(package, version),
    do: ~s({<<"name">>,<<"#{package}">>}.\n{<<"version">>,<<"#{version}">>}.\n)

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp fingerprint(der), do: "sha256:" <> sha256(der)

  # RFC 7468, written here: `:public_key` is not an application of both packages' suites.
  defp pem(der) do
    lines = der |> Base.encode64() |> String.replace(~r/.{64}/, "\\0\n") |> String.trim_trailing()
    "-----BEGIN PUBLIC KEY-----\n" <> lines <> "\n-----END PUBLIC KEY-----\n"
  end

  # An ECDSA-Sig-Value as `r || s`, 48 bytes each, which is how the document carries it.
  defp r_and_s(
         <<0x30, _len, 0x02, r_len, r::binary-size(r_len), 0x02, s_len, s::binary-size(s_len)>>
       ),
       do: fixed(r) <> fixed(s)

  defp fixed(integer) do
    value = :binary.decode_unsigned(integer)
    <<value::unsigned-big-384>>
  end
end
