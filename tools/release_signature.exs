# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The release signature: an ML-DSA-87 (FIPS 204) and an ECDSA P-384 (FIPS 186-5) signature over
# a short statement that names a release tarball by its SHA-256 and SHA-512, made with the
# project's release keys and checked under a policy that names every algorithm that must verify.
#
#     elixir tools/release_signature.exs verify PACKAGE-VERSION.tar SIGNATURE.json
#                                               --package NAME --version VERSION [--require SCHEMES]
#                                               [--attested] [--revocations FILE | --offline]
#     elixir tools/release_signature.exs statement PACKAGE-VERSION.tar --against STATEMENT.txt
#     elixir tools/release_signature.exs sign PACKAGE-VERSION.tar PACKAGE VERSION OUT.json [--keys DIR]
#     elixir tools/release_signature.exs revocations-sign SEQUENCE OUT.json [--revoke KEY]... [--keys DIR]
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
# REVOKED KEYS. A release key believed compromised is named in the revocation list, which
# `verify` fetches from REVOCATIONS_URL below each time it runs, checks, and holds the release's
# keys against: a release that verified under a revoked key is NOT VERIFIED. A key deleted from
# release-keys/ reaches a reader only with the next release (the tool and keys of the release a
# page names are the ones it runs); the list reaches every run of this tool from 1.1.0 on.
#
#   The list is a signature document like a release's, over three kinds of line, each ending
#   in one LF: "beam_mcp release-key revocations v1", then "sequence N" (N from 1, no leading
#   zero), then one "revoked sha256:<64 hex>" for each revoked key, in ascending order. Both
#   keys of one set sign it: the release keys (release-keys/*.pem) or the standby pair
#   (release-keys/standby/*.pem, which signs no release: the standby keys are not read by any
#   other command). A set does not sign a list that revokes one of its own keys: a list that
#   does is refused, so a key cannot clear itself by revoking its partner.
#
#   A list older than one this machine has seen is refused: the highest sequence checked is
#   kept in $XDG_CACHE_HOME/beam_mcp/revocations-sequence (~/.cache when that is unset), so a
#   list served from before a revocation is not taken for the current one. With no home
#   directory there is nothing to keep it in, and only the list's own signatures hold.
#
#   If the list cannot be fetched, or does not verify, the release is NOT VERIFIED. A reader
#   who fetched the list some other way passes it with --revocations FILE (the same checks).
#   --offline checks no list, and the verdict line says so: the signatures verify, and nothing
#   says their keys are still trusted. --revocations-url names another place to fetch from;
#   the list is signed, so the place is not trusted, but a place that serves an old list can
#   hide a revocation from a machine that has not seen a newer one.
#
#   `revocations-sign` makes a list, with credentials for one set's KMS keys in the
#   environment (RELEASE_KEY_MLDSA87 and RELEASE_KEY_P384 naming them, as for `sign`). It
#   refuses unless KMS's two public keys are one set in release-keys/, and unless that set is
#   not among the keys the list revokes.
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
# THE TOOL is beam_mcp_signer 1.0.2 from hex.pm, installed through tools/release_signature.lock
# (each package's checksum, checked by Hex on download). In both repositories a release is
# signed by a published, attested version of the signer, never by the tree being released.
# ML-DSA-87 needs an OTP whose :crypto links OpenSSL 3.5 or later (OTP 28.1 and later).

Mix.install([{:beam_mcp_signer, "== 1.0.2"}],
  lockfile: Path.join(__DIR__, "release_signature.lock")
)

defmodule ReleaseSignature do
  alias BeamMCP.Signer.{ECDSAP384, KMS, MLDSA87, Verify}

  @format "beam_mcp release statement v1"
  @revocations_format "beam_mcp release-key revocations v1"
  @revocations_url "https://raw.githubusercontent.com/ScriptKittyOS/beam_mcp/release-key-revocations/revocations.json"
  # A list is a signature document and the fingerprints it revokes: 65,536 bytes holds hundreds.
  @max_list 65_536
  @both [:mldsa87, :ecdsa_p384_sha384]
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
        attested: :boolean,
        revocations: :string,
        revocations_url: :string,
        offline: :boolean
      )

    if opts[:offline] && (opts[:revocations] || opts[:revocations_url]),
      do: usage("--offline checks no revocation list; it takes no --revocations or URL")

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

        # Last, whether the keys that verified it are still trusted. The release has been
        # authenticated and named; the list is fetched only for a release that would verify.
        listed =
          case revocation_list(opts, keys) do
            :offline ->
              "; revocations not checked (--offline)"

            {sequence, revoked} ->
              for scheme <- verified,
                  {fingerprint, _key} = Map.fetch!(named, scheme),
                  fingerprint in revoked,
                  do: fail("NOT VERIFIED: #{scheme} #{fingerprint} is revoked (list #{sequence})")

              "; revocation list #{sequence}"
          end

        IO.puts("verified: #{package} #{version} sha256 #{sha256} (#{used}#{listed})")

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

  def main(["revocations-sign", sequence, out | rest]) do
    opts = options(rest, keys: :string, revoke: :keep)
    keys = Keyword.get(opts, :keys, default_keys())

    unless sequence =~ ~r/\A[1-9][0-9]{0,17}\z/,
      do: usage("the sequence is a whole number from 1, with no leading zero")

    revoked = opts |> Keyword.get_values(:revoke) |> Enum.sort() |> Enum.dedup()

    for fingerprint <- revoked,
        not (fingerprint =~ ~r/\Asha256:[0-9a-f]{64}\z/),
        do: usage("--revoke takes sha256: and 64 lowercase hex digits; one --revoke was not that")

    statement =
      Enum.map_join(
        [@revocations_format, "sequence " <> sequence] ++ Enum.map(revoked, &("revoked " <> &1)),
        &(&1 <> "\n")
      )

    # The release ML-DSA-87 key signs RAW only, and KMS takes at most 4,096 bytes RAW: 50
    # revoked keys fit. Refused here, before KMS is asked anything.
    if byte_size(statement) > 4096,
      do: usage("the list would be #{byte_size(statement)} bytes; KMS signs at most 4096")

    from_kms =
      for scheme <- @both, into: %{} do
        kind = @kinds[scheme]

        case KMS.public_key(aws(["get-public-key", "--key-id", key_id(scheme)])) do
          {:ok, {^kind, key}} -> {scheme, key}
          _ -> fail("#{@env[scheme]} is not a #{scheme} key; nothing signed")
        end
      end

    {set, published} =
      Enum.find_value(key_sets(keys), fn {set, pairs} ->
        same? = fn scheme ->
          case pairs[scheme] do
            {_der, key} -> key == from_kms[scheme]
            nil -> false
          end
        end

        if Enum.all?(@both, same?), do: {set, pairs}
      end) ||
        fail("KMS's two public keys are not one set in #{show(keys)}; nothing signed")

    own = for scheme <- @both, do: fingerprint(elem(published[scheme], 0))

    if Enum.any?(own, &(&1 in revoked)),
      do: fail("the #{set} set would revoke its own key; another set signs this list")

    signatures = %{
      mldsa87:
        MLDSA87.sign(statement,
          remote: &kms_sign(:mldsa87, &1),
          public_key: fn -> from_kms.mldsa87 end,
          mu: :never
        )
        |> signed(:mldsa87),
      ecdsa_p384_sha384:
        ECDSAP384.sign(statement,
          remote: &kms_sign(:ecdsa_p384_sha384, &1),
          public_key: fn -> from_kms.ecdsa_p384_sha384 end
        )
        |> signed(:ecdsa_p384_sha384)
    }

    with {:error, reason} <-
           Verify.signatures(statement, signatures, require: @both, keys: from_kms),
         do: fail("the signatures do not verify under the published keys: #{show(reason)}")

    doc = %{
      "format" => @revocations_format,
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

    IO.puts(
      "signed: revocation list #{sequence}, #{length(revoked)} revoked, by the #{set} set -> #{show(out)}"
    )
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

  # The two sets that may sign a revocation list: the release keys, at the top of the keys
  # directory, and the standby pair in its standby/. Each is a map of scheme to {der, key}, a
  # scheme absent where the set has no key for it, and a set with two keys of one scheme has
  # none (which of them signed would be the document's word).
  defp key_sets(dir) do
    for {set, path} <- [release: dir, standby: Path.join(dir, "standby")] do
      pairs = for scheme <- @both, [one] <- [pems(path, scheme)], into: %{}, do: {scheme, one}
      {set, pairs}
    end
  end

  # ---- the revocation list --------------------------------------------------------------------

  defp revocation_list(opts, keys) do
    cond do
      opts[:offline] ->
        :offline

      path = opts[:revocations] ->
        checked_list(read(path, @max_list), keys, show(path))

      true ->
        url = Keyword.get(opts, :revocations_url, @revocations_url)
        checked_list(fetch(url), keys, show(url))
    end
  end

  # The list's signatures, under both keys of one set; then that set is not one the list
  # revokes; then the sequence, against the highest this machine has checked.
  defp checked_list(bytes, keys, from) do
    doc =
      case decode_once(bytes) do
        {:ok, %{"format" => @revocations_format} = doc} -> doc
        _ -> fail("NOT VERIFIED: the revocation list from #{from} is not one")
      end

    {sequence, revoked} = parse_list(doc["statement"], from)
    signatures = signatures(doc)

    named =
      for scheme <- @both, into: %{} do
        fingerprint = doc["signatures"][Atom.to_string(scheme)]["key"]

        unless Map.has_key?(signatures, scheme) and is_binary(fingerprint) and
                 fingerprint =~ ~r/\Asha256:[0-9a-f]{64}\z/,
               do:
                 fail("NOT VERIFIED: the revocation list from #{from} is not signed by both keys")

        {scheme, fingerprint}
      end

    set =
      Enum.find_value(key_sets(keys), fn {set, pairs} ->
        found =
          for scheme <- @both,
              {der, key} <- [pairs[scheme]],
              fingerprint(der) == named[scheme],
              into: %{},
              do: {scheme, key}

        if map_size(found) == 2, do: {set, found}
      end) ||
        fail(
          "NOT VERIFIED: the revocation list from #{from} is not signed by one set of keys in #{show(keys)}"
        )

    {set_name, public} = set

    case Verify.signatures(doc["statement"], signatures, require: @both, keys: public) do
      {:ok, _} -> :ok
      {:error, reason} -> fail("NOT VERIFIED: the revocation list from #{from}: #{show(reason)}")
    end

    if Enum.any?(Map.values(named), &(&1 in revoked)),
      do:
        fail(
          "NOT VERIFIED: the revocation list from #{from} revokes a key of the #{set_name} set that signed it"
        )

    seen_sequence(sequence, from)
    {sequence, revoked}
  end

  defp parse_list(statement, from)
       when is_binary(statement) and byte_size(statement) <= @max_list do
    with [@revocations_format, "sequence " <> sequence | rest] <- String.split(statement, "\n"),
         true <- sequence =~ ~r/\A[1-9][0-9]{0,17}\z/,
         [""] <- Enum.take(rest, -1),
         lines = Enum.drop(rest, -1),
         revoked = for("revoked " <> fingerprint <- lines, do: fingerprint),
         true <- length(revoked) == length(lines),
         true <- Enum.all?(revoked, &(&1 =~ ~r/\Asha256:[0-9a-f]{64}\z/)),
         true <- revoked == revoked |> Enum.sort() |> Enum.dedup() do
      {String.to_integer(sequence), revoked}
    else
      _ -> fail("NOT VERIFIED: the revocation list from #{from} is not one")
    end
  end

  defp parse_list(_statement, from),
    do: fail("NOT VERIFIED: the revocation list from #{from} is not one")

  defp seen_sequence(sequence, from) do
    base =
      System.get_env("XDG_CACHE_HOME") ||
        (System.user_home() && Path.join(System.user_home(), ".cache"))

    if base do
      path = Path.join([base, "beam_mcp", "revocations-sequence"])

      seen =
        case File.read(path) do
          {:ok, text} ->
            case Integer.parse(String.trim(text)) do
              {n, ""} when n >= 1 -> n
              _ -> fail("NOT VERIFIED: #{show(path)} does not hold a sequence number")
            end

          {:error, :enoent} ->
            0

          {:error, reason} ->
            fail("NOT VERIFIED: #{show(path)} could not be read: #{show(reason)}")
        end

      cond do
        sequence < seen ->
          fail(
            "NOT VERIFIED: the revocation list from #{from} is #{sequence}, older than " <>
              "#{seen}, which this machine has checked (#{show(path)})"
          )

        sequence > seen ->
          with :ok <- File.mkdir_p(Path.dirname(path)),
               :ok <- File.write(path, Integer.to_string(sequence) <> "\n") do
            :ok
          else
            {:error, reason} ->
              fail("NOT VERIFIED: #{show(path)} could not be written: #{show(reason)}")
          end

        true ->
          :ok
      end
    end
  end

  # HTTPS, the peer's certificate checked against the operating system's store and the host's
  # name, no redirect, at most @max_list bytes read (the body arrives in pieces and the request
  # is cancelled past the bound), within 10 seconds each way. Any other outcome stops the run.
  defp fetch(url) do
    unless String.starts_with?(url, "https://"),
      do: usage("--revocations-url must be https: #{show(url)}")

    with {:ok, _} <- Application.ensure_all_started(:inets),
         {:ok, _} <- Application.ensure_all_started(:ssl) do
      :ok
    else
      _ -> fail("NOT VERIFIED: this runtime cannot fetch the revocation list (no :inets or :ssl)")
    end

    cacerts =
      try do
        :public_key.cacerts_get()
      rescue
        _ ->
          fail(
            "NOT VERIFIED: this machine has no certificate store to fetch the revocation list with"
          )
      end

    ssl = [
      verify: :verify_peer,
      cacerts: cacerts,
      # The ssl application logs a refused handshake in lines of its own, quoting the server's
      # certificate; the refusal reaches the reader as this tool's one NOT VERIFIED line.
      log_level: :none,
      depth: 10,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    request = {String.to_charlist(url), [{~c"user-agent", ~c"beam_mcp-release-signature"}]}

    case :httpc.request(
           :get,
           request,
           [ssl: ssl, timeout: 10_000, connect_timeout: 10_000, autoredirect: false],
           sync: false,
           stream: :self,
           body_format: :binary
         ) do
      {:ok, ref} ->
        receive_list(ref, url, [], 0)

      {:error, reason} ->
        fail(
          "NOT VERIFIED: the revocation list could not be fetched from #{show(url)}: #{show(reason)}"
        )
    end
  end

  defp receive_list(ref, url, parts, size) do
    receive do
      {:http, {^ref, :stream_start, _headers}} ->
        receive_list(ref, url, parts, size)

      {:http, {^ref, :stream, part}} when size + byte_size(part) <= @max_list ->
        receive_list(ref, url, [parts, part], size + byte_size(part))

      {:http, {^ref, :stream, _part}} ->
        :httpc.cancel_request(ref)

        fail(
          "NOT VERIFIED: the revocation list at #{show(url)} is longer than #{@max_list} bytes"
        )

      {:http, {^ref, :stream_end, _headers}} ->
        IO.iodata_to_binary(parts)

      {:http, {^ref, {{_version, status, _reason}, _headers, _body}}} ->
        fail(
          "NOT VERIFIED: the revocation list could not be fetched from #{show(url)}: HTTP #{status}"
        )

      {:http, {^ref, {:error, reason}}} ->
        fail(
          "NOT VERIFIED: the revocation list could not be fetched from #{show(url)}: #{show(reason)}"
        )
    after
      15_000 ->
        :httpc.cancel_request(ref)
        fail("NOT VERIFIED: the revocation list at #{show(url)} did not arrive in 15 seconds")
    end
  end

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
