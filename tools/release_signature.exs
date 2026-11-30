# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The release signature: an ML-DSA-87 (FIPS 204) and an ECDSA P-384 (FIPS 186-5) signature over
# a short statement that names a release tarball by its SHA-256 and SHA-512, made with the
# project's release keys and checked under a policy that names every algorithm that must verify.
#
#     elixir tools/release_signature.exs verify PACKAGE-VERSION.tar SIGNATURE.json [--require SCHEMES]
#                                               [--package NAME --version VERSION]
#     elixir tools/release_signature.exs statement PACKAGE-VERSION.tar
#     elixir tools/release_signature.exs sign PACKAGE-VERSION.tar PACKAGE VERSION OUT.json [--keys DIR]
#
# `verify` is the consumer's command. It holds the document's statement to the tarball's own two
# digests and checks the signatures under the public keys in release-keys/ beside this script
# (or --keys DIR) before it reads anything inside the tarball; then the tarball's metadata must
# name the release the signature names. --package and --version make it refuse any other
# release, so an older genuine release served in a newer one's place does not pass. --require takes a comma-separated
# list of mldsa87 and ecdsa_p384_sha384. The default is both, and there is no any-of: a reader
# who relies on one algorithm names that one, and only what is named counts
# (BeamMCP.Signer.Verify.signatures/3).
#
# `sign` is CI's (.github/workflows/provenance.yml), with credentials for the signing role in the
# environment, and RELEASE_KEY_MLDSA87 and RELEASE_KEY_P384 naming the two AWS KMS keys. It asks
# KMS for each key's public key first and refuses to sign unless both are the keys in
# release-keys/. Then it signs the statement (ML-DSA-87 as MessageType RAW, the P-384 key over
# the statement's SHA-384 as DIGEST), and writes the JSON only after both signatures verify
# under the published keys.
#
# THE STATEMENT is five lines of ASCII, each ending in one LF:
#
#     beam_mcp release statement v1
#     package <name from the tarball's metadata.config>
#     version <version from the tarball's metadata.config>
#     sha256 <the tarball's SHA-256, lowercase hex: hex.pm's package checksum>
#     sha512 <the tarball's SHA-512, lowercase hex>
#
# The first line keeps these signatures from being taken for any other statement under these
# keys. SHA-512 gives the 256 bits of collision strength FIPS 204 §5.4 asks of a digest signed
# under ML-DSA-87; SHA-256 is the checksum hex.pm shows and mix.lock records. The name and
# version are read from the tarball, never from the command line, and `sign` refuses a tarball
# whose metadata does not name the release CI built.
#
# THE TOOL is beam_mcp_signer 0.5.0 from hex.pm, installed through tools/release_signature.lock
# (each package's checksum, checked by Hex on download). In both repositories a release is
# signed by a published, attested version of the signer, never by the tree being released.
# ML-DSA-87 needs an OTP whose :crypto links OpenSSL 3.5 or later (OTP 28.1 and later).

Mix.install([{:beam_mcp_signer, "== 0.5.0"}],
  lockfile: Path.join(__DIR__, "release_signature.lock")
)

defmodule ReleaseSignature do
  alias BeamMCP.Signer.{ECDSAP384, KMS, MLDSA87, Verify}

  @format "beam_mcp release statement v1"
  @schemes %{"mldsa87" => :mldsa87, "ecdsa_p384_sha384" => :ecdsa_p384_sha384}
  @kinds %{mldsa87: :ml_dsa_87, ecdsa_p384_sha384: :ecdsa_p384}
  @env %{mldsa87: "RELEASE_KEY_MLDSA87", ecdsa_p384_sha384: "RELEASE_KEY_P384"}

  def main(["verify", tarball, json | rest]) do
    {opts, [], []} =
      OptionParser.parse(rest,
        strict: [require: :string, keys: :string, package: :string, version: :string]
      )

    require = parse_require(Keyword.get(opts, :require, "mldsa87,ecdsa_p384_sha384"))
    keys = Keyword.get(opts, :keys, default_keys())
    bytes = File.read!(tarball)
    {sha256, sha512} = digests(bytes)
    doc = json |> File.read!() |> Jason.decode!()

    # Authenticate first, parse after. The statement in the document must name these bytes by
    # both digests and be signed; only then is anything read from inside the tarball. Its
    # metadata.config is Erlang terms, and scanning terms from bytes nobody has vouched for
    # can make atoms and allocate what the text declares (a review lane).
    {package, version} = claimed(doc["statement"], sha256, sha512, json)
    signatures = signatures(doc)

    public =
      for scheme <- require, Map.has_key?(signatures, scheme), into: %{} do
        {scheme, key_for(keys, scheme, doc)}
      end

    case Verify.signatures(doc["statement"], signatures, require: require, keys: public) do
      {:ok, %{verified: verified}} ->
        # Now the tarball's own metadata, which must name the release the signature names.
        _ = same_release(metadata(bytes), {package, version}, tarball)

        expect(opts, :package, package)
        expect(opts, :version, version)

        used =
          Enum.map_join(verified, ", ", &"#{&1} #{doc["signatures"][Atom.to_string(&1)]["key"]}")

        IO.puts("verified: #{package} #{version} sha256 #{sha256} (#{used})")

      {:error, reason} ->
        fail("NOT VERIFIED: #{inspect(reason)}")
    end
  end

  def main(["statement", tarball]), do: tarball |> statement() |> elem(0) |> IO.write()

  def main(["sign", tarball, package, version, out | rest]) do
    {opts, [], []} = OptionParser.parse(rest, strict: [keys: :string])
    {statement, meta} = statement(tarball)

    unless {meta.name, meta.version} == {package, version},
      do: fail("#{tarball} is #{meta.name} #{meta.version}, not #{package} #{version}")

    keys = Keyword.get(opts, :keys, default_keys())

    published =
      for scheme <- [:mldsa87, :ecdsa_p384_sha384], into: %{} do
        {der, key} = only_key(keys, scheme)

        from_kms = KMS.public_key(aws(["get-public-key", "--key-id", key_id(scheme)]))

        unless from_kms == {:ok, {@kinds[scheme], key}},
          do: fail("#{@env[scheme]}'s public key is not the one in #{keys}; nothing signed")

        {scheme, {der, key}}
      end

    mldsa =
      MLDSA87.sign(statement,
        remote: &kms_sign(:mldsa87, &1),
        public_key: fn -> elem(published.mldsa87, 1) end,
        mu: :never
      )
      |> signed(:mldsa87)

    p384 =
      ECDSAP384.sign(statement,
        remote: &kms_sign(:ecdsa_p384_sha384, &1),
        public_key: fn -> elem(published.ecdsa_p384_sha384, 1) end
      )
      |> signed(:ecdsa_p384_sha384)

    signatures = %{mldsa87: mldsa, ecdsa_p384_sha384: p384}
    keys_only = Map.new(published, fn {scheme, {_der, key}} -> {scheme, key} end)
    both = [:mldsa87, :ecdsa_p384_sha384]

    with {:error, reason} <-
           Verify.signatures(statement, signatures, require: both, keys: keys_only),
         do: fail("the signatures do not verify under the published keys: #{inspect(reason)}")

    doc = %{
      "format" => @format,
      "statement" => statement,
      "signatures" =>
        Map.new(signatures, fn {scheme, signature} ->
          {Atom.to_string(scheme),
           %{
             "key" => fingerprint(elem(published[scheme], 0)),
             "signature" => Base.encode64(signature)
           }}
        end)
    }

    File.write!(out, Jason.encode_to_iodata!(doc, pretty: true))
    IO.puts("signed: #{meta.name} #{meta.version} sha256 #{meta.sha256} -> #{out}")
  end

  def main(_args) do
    IO.puts(:stderr, "usage: see the comment at the top of tools/release_signature.exs")
    System.halt(2)
  end

  defp signed({:ok, signature}, _scheme), do: signature
  defp signed({:error, reason}, scheme), do: fail("#{scheme}: not signed: #{inspect(reason)}")

  # The statement, from the tarball's own bytes and its own metadata.config.
  def statement(tarball) do
    bytes = File.read!(tarball)
    {name, version} = metadata(bytes)
    {sha256, sha512} = digests(bytes)

    text =
      Enum.map_join(
        [
          @format,
          "package " <> name,
          "version " <> version,
          "sha256 " <> sha256,
          "sha512 " <> sha512
        ],
        &(&1 <> "\n")
      )

    {text, %{name: name, version: version, sha256: sha256}}
  end

  defp digests(bytes) do
    {:crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower),
     :crypto.hash(:sha512, bytes) |> Base.encode16(case: :lower)}
  end

  # The statement a document carries, held to the format and to these bytes' two digests,
  # without reading the tarball: the package and version it names come back to be checked
  # against the tarball's metadata once the signatures have verified.
  defp claimed(statement, sha256, sha512, json) when is_binary(statement) do
    lines = String.split(statement, "\n")

    with [
           @format,
           "package " <> package,
           "version " <> version,
           "sha256 " <> ^sha256,
           "sha512 " <> ^sha512,
           ""
         ] <- lines,
         true <- package =~ ~r/\A[a-z][a-z0-9_]{0,63}\z/,
         {:ok, _} <- Version.parse(version) do
      {package, version}
    else
      _ ->
        fail("NOT VERIFIED: #{json} is not a statement about these bytes (sha256 #{sha256})")
    end
  end

  defp claimed(_statement, sha256, _sha512, json),
    do: fail("NOT VERIFIED: #{json} carries no statement (sha256 #{sha256})")

  defp same_release(found, claimed, _tarball) when found == claimed, do: found

  defp same_release({name, version}, {package, claimed}, tarball),
    do:
      fail(
        "NOT VERIFIED: #{tarball} is #{name} #{version}; the signature names #{package} #{claimed}"
      )

  defp expect(opts, key, actual) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, ^actual} -> :ok
      {:ok, wanted} -> fail("NOT VERIFIED: the signed release is #{key} #{actual}, not #{wanted}")
    end
  end

  defp metadata(bytes) do
    {:ok, files} = :erl_tar.extract({:binary, bytes}, [:memory])

    config =
      case for({~c"metadata.config", c} <- files, do: c) do
        [one] -> one
        found -> fail("the tarball holds #{length(found)} metadata.config entries, not one")
      end

    {:ok, tokens, _} = config |> :unicode.characters_to_list() |> :erl_scan.string()

    terms =
      tokens
      |> Enum.chunk_while(
        [],
        fn
          {:dot, _} = dot, acc -> {:cont, Enum.reverse([dot | acc]), []}
          token, acc -> {:cont, [token | acc]}
        end,
        fn acc -> {:cont, acc} end
      )
      |> Enum.reject(&(&1 == []))
      |> Enum.map(fn form ->
        {:ok, term} = :erl_parse.parse_term(form)
        term
      end)

    name = proplist(terms, "name")
    version = proplist(terms, "version")

    unless name =~ ~r/\A[a-z][a-z0-9_]{0,63}\z/ and match?({:ok, _}, Version.parse(version)),
      do: fail("metadata.config names #{inspect(name)} #{inspect(version)}")

    {name, version}
  end

  defp proplist(terms, key) do
    case for({^key, value} when is_binary(value) <- terms, do: value) do
      [value] -> value
      _ -> fail("metadata.config has no single #{key}")
    end
  end

  defp parse_require(text) do
    text
    |> String.split(",", trim: true)
    |> Enum.map(fn name -> @schemes[String.trim(name)] || fail("unknown scheme #{name}") end)
  end

  defp signatures(%{"signatures" => sigs}) when is_map(sigs) do
    for {name, %{"signature" => b64}} <- sigs, Map.has_key?(@schemes, name), into: %{} do
      {@schemes[name], Base.decode64!(b64)}
    end
  end

  defp signatures(_doc), do: fail("no signatures in the JSON")

  # The key a signature names, by the SHA-256 of its DER SubjectPublicKeyInfo, from release-keys/
  # (every key there is a release key; a rotated-out key stays, for the releases it signed).
  defp key_for(dir, scheme, doc) do
    named =
      get_in(doc, ["signatures", Atom.to_string(scheme), "key"]) || fail("no key for #{scheme}")

    Enum.find_value(pems(dir, scheme), fn {der, key} -> fingerprint(der) == named && key end) ||
      fail("no #{scheme} key in #{dir} has the fingerprint #{named}")
  end

  defp only_key(dir, scheme) do
    case pems(dir, scheme) do
      [one] -> one
      found -> fail("#{dir} holds #{length(found)} #{scheme} keys; sign needs exactly one")
    end
  end

  defp pems(dir, scheme) do
    for path <- Path.wildcard(Path.join(dir, "#{scheme}-*.pem")),
        [{_, der, :not_encrypted}] = :public_key.pem_decode(File.read!(path)),
        {:ok, {kind, key}} = KMS.public_key(der),
        kind == @kinds[scheme],
        do: {der, key}
  end

  defp fingerprint(der), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, der), case: :lower)

  defp default_keys, do: Path.expand("../release-keys", __DIR__)

  defp key_id(scheme), do: System.get_env(@env[scheme]) || fail("#{@env[scheme]} is not set")

  # The host's side of BeamMCP.Signer's `remote:`: the AWS CLI, given the Sign input this package
  # builds (KMS.sign_input/2, the message base64 as the CLI's default binary format takes it).
  defp kms_sign(scheme, request) do
    input = KMS.sign_input(key_id(scheme), request)
    KMS.signature(aws(["sign", "--cli-input-json", Jason.encode!(input)]))
  end

  defp aws(args) do
    case System.cmd("aws", ["kms" | args] ++ ["--output", "json"], stderr_to_stdout: true) do
      {out, 0} -> Jason.decode!(out)
      {out, code} -> fail("aws kms #{hd(args)} exited #{code}: #{String.slice(out, 0, 500)}")
    end
  end

  defp fail(message) do
    IO.puts(:stderr, message)
    System.halt(1)
  end
end

ReleaseSignature.main(System.argv())
