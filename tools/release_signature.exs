# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The release signature: an ML-DSA-87 (FIPS 204) and an ECDSA P-384 (FIPS 186-5) signature over
# a short statement that names a release tarball by its SHA-256 and SHA-512, made with the
# project's release keys and checked under a policy that names every algorithm that must verify.
#
#     elixir tools/release_signature.exs verify PACKAGE-VERSION.tar SIGNATURE.json
#                                               --package NAME --version VERSION [--require SCHEMES]
#                                               [--attested]
#     elixir tools/release_signature.exs statement PACKAGE-VERSION.tar --against STATEMENT.txt
#     elixir tools/release_signature.exs sign PACKAGE-VERSION.tar PACKAGE VERSION OUT.json [--keys DIR]
#
# `verify` is the consumer's command. It holds the document's statement to the tarball's own two
# digests and checks the signatures under the public keys in release-keys/ beside this script
# (or --keys DIR) before it reads anything inside the tarball; then the tarball's metadata must
# name the release the signature names, and that release must be the one asked for. --package
# and --version are required: these keys have signed other releases, and without the two flags
# an older genuine release, or the other package's, served in this one's place would verify
# (until 1.0.2 they were optional, and it did). --require takes a comma-separated list of
# mldsa87 and ecdsa_p384_sha384. The default is both, and there is no any-of: a reader who
# relies on one algorithm names that one, and only what is named counts
# (BeamMCP.Signer.Verify.signatures/3).
#
# THE ANSWER IS THE EXIT STATUS: 0 and one line beginning `verified:` on standard output, or 1
# and one line beginning `NOT VERIFIED:` on standard error (2 for a command line it cannot
# read). Nothing a run reads before the signatures verify is printed as it came: the document
# is a file anyone can write, so nothing from it is printed but a `key` that is `sha256:` and
# 64 hex digits, and a value from the command line or from a tarball is printed quoted, with
# every character outside printable ASCII as an escape. Until 1.0.2 a `key` holding a line
# break put a second line on the terminal, and that line could read `verified:`.
# The document is at most 65,536 bytes (a real one is under 8,000).
#
# --attested says SIGNATURE.json is the statement an attestation carries (the DSSE payload,
# Base64-decoded: an in-toto statement), and the signature document is its `predicate`. A
# consumer gets the document that way, and a tool that takes the predicate out first (`jq
# '.predicate'`, as the page on verifying a release said until 1.0.2) keeps the last of two
# equal keys and says nothing: this tool, which refuses a document that repeats a key, was
# handed one that no longer did. Given the statement's own bytes it refuses a repeat anywhere
# in them.
#
# `statement` is for a reader who checked the signatures with another implementation (OpenSSL,
# as the page on verifying a release shows) and holds the statement those signatures are over. It holds that
# statement to the tarball's two digests before it reads inside the tarball, as `verify` does,
# then prints the tarball's own statement, which is the same bytes, or exits 1.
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
  # A signature document is under 8,000 bytes (an ML-DSA-87 signature is 4,627, in Base64).
  @max_document 65_536

  def main(["verify", tarball, json | rest]) do
    opts =
      options(rest,
        require: :string,
        keys: :string,
        package: :string,
        version: :string,
        attested: :boolean
      )

    wanted =
      case {opts[:package], opts[:version]} do
        {package, version} when is_binary(package) and is_binary(version) ->
          if name?(package) and version?(version),
            do: {package, version},
            else:
              usage(
                "--package and --version do not name a release: #{show(package)} #{show(version)}"
              )

        _ ->
          usage(
            "verify needs --package NAME and --version VERSION: without them any release " <>
              "these keys have signed would verify"
          )
      end

    require = parse_require(Keyword.get(opts, :require, "mldsa87,ecdsa_p384_sha384"))
    keys = Keyword.get(opts, :keys, default_keys())
    bytes = read(tarball)
    {sha256, sha512} = digests(bytes)
    doc = document(json, Keyword.get(opts, :attested, false))

    # Authenticate first, parse after. The statement in the document must name these bytes by
    # both digests and be signed; only then is anything read from inside the tarball. Its
    # metadata.config is Erlang terms, and scanning terms from bytes nobody has vouched for
    # can make atoms and allocate what the text declares (a review lane).
    {package, version} = claimed(doc["statement"], sha256, sha512, json)
    signatures = signatures(doc)

    named =
      for scheme <- require, Map.has_key?(signatures, scheme), into: %{} do
        {scheme, key_for(keys, scheme, doc)}
      end

    public = Map.new(named, fn {scheme, {_fingerprint, key}} -> {scheme, key} end)

    case Verify.signatures(doc["statement"], signatures, require: require, keys: public) do
      {:ok, %{verified: verified}} ->
        # Now the tarball's own metadata, which must name the release the signature names.
        _ = same_release(metadata(bytes), {package, version}, tarball)

        unless {package, version} == wanted do
          {wanted_package, wanted_version} = wanted

          fail(
            "NOT VERIFIED: the signed release is #{package} #{version}, " <>
              "not #{wanted_package} #{wanted_version}"
          )
        end

        used = Enum.map_join(verified, ", ", &"#{&1} #{elem(Map.fetch!(named, &1), 0)}")

        IO.puts("verified: #{package} #{version} sha256 #{sha256} (#{used})")

      {:error, :crypto_refused} ->
        # Most often a runtime without ML-DSA-87, which is not a fact about the release.
        [{_name, _number, openssl} | _] = :crypto.info_lib()

        fail(
          "NOT VERIFIED: :crypto_refused; this runtime's :crypto could not run a check " <>
            "(ML-DSA-87 needs OTP 28.1 or later on OpenSSL 3.5 or later; this is OTP " <>
            "#{:erlang.system_info(:otp_release)} on #{show(openssl)})"
        )

      {:error, reason} ->
        fail("NOT VERIFIED: #{show(reason)}")
    end
  end

  def main(["statement", tarball | rest]) do
    against =
      options(rest, against: :string)[:against] ||
        usage(
          "statement needs --against STATEMENT.txt, the statement whose signatures you " <>
            "checked: a tarball is read only once its two digests are the ones it names"
        )

    bytes = read(tarball)
    {sha256, sha512} = digests(bytes)
    claimed = claimed(read(against, @max_document), sha256, sha512, against)
    _ = same_release(metadata(bytes), claimed, tarball)
    bytes |> statement_of() |> elem(0) |> IO.write()
  end

  def main(["sign", tarball, package, version, out | rest]) do
    opts = options(rest, keys: :string)
    {statement, meta} = tarball |> read() |> statement_of()

    unless {meta.name, meta.version} == {package, version},
      do:
        fail(
          "#{show(tarball)} is #{meta.name} #{meta.version}, not #{show(package)} #{show(version)}"
        )

    keys = Keyword.get(opts, :keys, default_keys())

    published =
      for scheme <- [:mldsa87, :ecdsa_p384_sha384], into: %{} do
        {der, key} = only_key(keys, scheme)

        from_kms = KMS.public_key(aws(["get-public-key", "--key-id", key_id(scheme)]))

        unless from_kms == {:ok, {@kinds[scheme], key}},
          do: fail("#{@env[scheme]}'s public key is not the one in #{show(keys)}; nothing signed")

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
         do: fail("the signatures do not verify under the published keys: #{show(reason)}")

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
    IO.puts("signed: #{meta.name} #{meta.version} sha256 #{meta.sha256} -> #{show(out)}")
  end

  def main(_args), do: usage("no such command")

  # Whatever stops a run that nothing above foresaw, the run ends in one line and a status
  # that is not 0: the exception's type, and none of its message, which can quote what was read.
  def run(args) do
    main(args)
  rescue
    exception ->
      fail(
        "NOT VERIFIED: the tool stopped on #{show(exception.__struct__)}; nothing was verified or signed"
      )
  catch
    kind, _reason ->
      fail("NOT VERIFIED: the tool stopped on a #{kind}; nothing was verified or signed")
  end

  defp usage(message) do
    IO.puts(
      :stderr,
      "#{message}\nusage: see the comment at the top of tools/release_signature.exs"
    )

    System.halt(2)
  end

  defp options(args, strict) do
    case OptionParser.parse(args, strict: strict) do
      {opts, [], []} ->
        opts

      {_opts, extra, unknown} ->
        usage("not understood: #{show(extra ++ Enum.map(unknown, &elem(&1, 0)))}")
    end
  end

  # A value this tool did not make, for a message: quoted and cut by `inspect/2`, and then
  # every character outside printable ASCII as an escape. `inspect/2` escapes the controls and,
  # in the Elixir this was written on, the line separators and bidirectional controls; which
  # characters it leaves as they are is its choice and has changed between versions.
  defp show(term) do
    term
    |> inspect(limit: 16, printable_limit: 256, width: :infinity)
    |> String.to_charlist()
    |> Enum.map_join(fn
      c when c in 0x20..0x7E -> <<c>>
      c -> "\\u{" <> Integer.to_string(c, 16) <> "}"
    end)
  end

  # A file read whole. A signature document or a statement is read up to a bound and refused
  # past it; a tarball is as long as it is.
  defp read(path, max \\ :infinity) do
    with {:ok, file} <- File.open(path, [:read, :binary]),
         bytes when is_binary(bytes) <-
           IO.binread(file, if(max == :infinity, do: :eof, else: max + 1)),
         true <- max == :infinity or byte_size(bytes) <= max do
      bytes
    else
      false -> fail("NOT VERIFIED: #{show(path)} is longer than #{max} bytes")
      :eof -> ""
      _ -> fail("NOT VERIFIED: #{show(path)} could not be read")
    end
  end

  defp document(json, attested?) do
    case json |> read(@max_document) |> decode_once() do
      {:ok, %{"predicate" => %{} = doc}} when attested? ->
        doc

      {:ok, _not_a_statement} when attested? ->
        fail(
          "NOT VERIFIED: #{show(json)} is not the statement of an attestation that carries " <>
            "a signature document"
        )

      {:ok, %{} = doc} ->
        doc

      :repeated ->
        fail(
          "NOT VERIFIED: #{show(json)} repeats a key; a signature document says each thing once"
        )

      _ ->
        fail("NOT VERIFIED: #{show(json)} is not a signature document")
    end
  end

  # JSON does not say which of two equal keys a reader takes, and readers differ. Until 1.0.2
  # this was Jason, which keeps one and says nothing, so a document could show one statement
  # or signature to another reader and have a different one checked here. OTP's `:json` hands
  # over an object's pairs before they are a map: a repeat is seen there, at any depth, and
  # the document is refused.
  defp decode_once(text) do
    finish = fn pairs, outer ->
      map = Map.new(pairs)
      if map_size(map) == length(pairs), do: {map, outer}, else: throw(:repeated_key)
    end

    # After the document, JSON's own white space and nothing else: space, tab, line feed,
    # carriage return. `String.trim/1` decided this until 1.0.2 and takes Unicode's, so a
    # form feed or a no-break space after the document was a document here and not JSON to
    # the next reader.
    case :json.decode(text, :ok, %{object_finish: finish, null: nil}) do
      {doc, :ok, rest} -> if rest =~ ~r/\A[ \t\n\r]*\z/, do: {:ok, doc}, else: :error
    end
  catch
    :throw, :repeated_key -> :repeated
    _kind, _reason -> :error
  end

  defp name?(text), do: text =~ ~r/\A[a-z][a-z0-9_]{0,63}\z/

  # A version as Hex writes one. `Version.parse/1` decides; the first test keeps anything it
  # might let through that is not plain text out of a message.
  defp version?(text),
    do: text =~ ~r/\A[0-9A-Za-z.+-]{1,64}\z/ and match?({:ok, _}, Version.parse(text))

  defp signed({:ok, signature}, _scheme), do: signature
  defp signed({:error, reason}, scheme), do: fail("#{scheme}: not signed: #{show(reason)}")

  # The statement, from the tarball's own bytes and its own metadata.config.
  defp statement_of(bytes) do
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
         true <- name?(package),
         true <- version?(version) do
      {package, version}
    else
      _ ->
        fail(
          "NOT VERIFIED: #{show(json)} is not a statement about these bytes (sha256 #{sha256})"
        )
    end
  end

  defp claimed(_statement, sha256, _sha512, json),
    do: fail("NOT VERIFIED: #{show(json)} carries no statement (sha256 #{sha256})")

  defp same_release(found, claimed, _tarball) when found == claimed, do: found

  defp same_release({name, version}, {package, claimed}, tarball),
    do:
      fail(
        "NOT VERIFIED: #{show(tarball)} is #{name} #{version}; the statement names " <>
          "#{package} #{claimed}"
      )

  # Read only from bytes something has vouched for: a statement that is signed (`verify`), a
  # statement the reader holds (`statement`), or the tarball CI built (`sign`).
  defp metadata(bytes) do
    files =
      case :erl_tar.extract({:binary, bytes}, [:memory]) do
        {:ok, files} -> files
        _ -> fail("NOT VERIFIED: the tarball could not be read as a tar archive")
      end

    config =
      case for({~c"metadata.config", c} <- files, do: c) do
        [one] ->
          one

        found ->
          fail(
            "NOT VERIFIED: the tarball holds #{length(found)} metadata.config entries, not one"
          )
      end

    terms =
      with text when is_list(text) <- :unicode.characters_to_list(config),
           {:ok, tokens, _} <- :erl_scan.string(text) do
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
          case :erl_parse.parse_term(form) do
            {:ok, term} -> term
            _ -> fail("NOT VERIFIED: metadata.config holds a term that cannot be read")
          end
        end)
      else
        _ -> fail("NOT VERIFIED: metadata.config cannot be read")
      end

    name = proplist(terms, "name")
    version = proplist(terms, "version")

    unless name?(name) and version?(version),
      do: fail("NOT VERIFIED: metadata.config names #{show(name)} #{show(version)}")

    {name, version}
  end

  defp proplist(terms, key) do
    case for({^key, value} when is_binary(value) <- terms, do: value) do
      [value] -> value
      _ -> fail("NOT VERIFIED: metadata.config has no single #{key}")
    end
  end

  # A list that names nothing is no policy: an unset shell variable gives one. The signer
  # refuses it too (`{:require, :invalid}`); here it is said as what it is, a usage error.
  defp parse_require(text) do
    names =
      text |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    if names == [], do: usage("--require names no scheme: mldsa87, ecdsa_p384_sha384 or both")

    Enum.map(names, fn name ->
      @schemes[name] || usage("--require: unknown scheme #{show(name)}")
    end)
  end

  defp signatures(%{"signatures" => sigs}) when is_map(sigs) do
    for {name, entry} <- sigs, Map.has_key?(@schemes, name), into: %{} do
      with %{"signature" => b64} when is_binary(b64) <- entry,
           {:ok, signature} <- Base.decode64(b64) do
        {@schemes[name], signature}
      else
        _ -> fail("NOT VERIFIED: the signature for #{name} is not Base64 text")
      end
    end
  end

  defp signatures(_doc), do: fail("NOT VERIFIED: the document carries no signatures")

  # The key a signature names, by the SHA-256 of its DER SubjectPublicKeyInfo, from release-keys/
  # (every key there is a release key; a rotated-out key stays, for the releases it signed).
  # The name is the document's, which nobody has signed: it is held to the one shape a
  # fingerprint has before it is compared or printed, and one that is not is not printed at all
  # (quoted, it would still put its words on the line).
  defp key_for(dir, scheme, doc) do
    named = doc["signatures"][Atom.to_string(scheme)]["key"]

    unless is_binary(named) and named =~ ~r/\Asha256:[0-9a-f]{64}\z/,
      do: fail("NOT VERIFIED: the document's key for #{scheme} is not sha256: and 64 hex digits")

    key =
      Enum.find_value(pems(dir, scheme), fn {der, key} -> fingerprint(der) == named && key end) ||
        fail("NOT VERIFIED: no #{scheme} key in #{show(dir)} has the fingerprint #{named}")

    {named, key}
  end

  defp only_key(dir, scheme) do
    case pems(dir, scheme) do
      [one] -> one
      found -> fail("#{show(dir)} holds #{length(found)} #{scheme} keys; sign needs exactly one")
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
      {out, 0} ->
        Jason.decode!(out)

      {out, code} ->
        fail("aws kms #{hd(args)} exited #{code}: #{show(String.slice(out, 0, 500))}")
    end
  end

  defp fail(message) do
    IO.puts(:stderr, message)
    System.halt(1)
  end
end

ReleaseSignature.run(System.argv())
