# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Test.PQTLS do
  @moduledoc false
  # Shared by test_helper.exs (which groups to test) and the post-quantum TLS tests: test
  # certificates, and whether a TLS 1.3 handshake on the loopback completes with only `groups`.
  #
  # P-384 certificates signed with SHA-384: TLS 1.3 ties each ECDSA curve to its hash, so a P-384
  # chain signed with SHA-256 (pkix_test_data's default) is no certificate a server can offer
  # ("unable_to_supply_acceptable_cert", measured).

  #
  # ML-DSA-87 certificates (`certs(:mldsa87)`): pkix_test_data takes each ML-DSA key as
  # `{both, Pub, Priv}`, `public_key:generate_key(mldsa87)`'s pair, and signs the chain with it
  # (id-ml-dsa-87, 2.16.840.1.101.3.4.3.19); the server's key comes back as PKCS#8.

  @curve [key: {:namedCurve, :secp384r1}, digest: :sha384]

  def certs(kind \\ :p384) do
    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: chain(kind),
        client_chain: chain(kind)
      })

    %{
      server: Keyword.take(server, [:cert, :key, :cacerts]),
      cacerts: Keyword.fetch!(client, :cacerts)
    }
  end

  # No intermediate for ML-DSA: pkix_test_data would generate it with its default key type.
  defp chain(:p384), do: %{root: @curve, peer: @curve}
  defp chain(:mldsa87), do: %{root: key(:mldsa87), intermediates: [], peer: key(:mldsa87)}

  defp key(:mldsa87) do
    {public, private} = :public_key.generate_key(:mldsa87)
    [key: {:both, public, private}]
  end

  # The TLS 1.3 signature algorithms a side allows: ML-DSA-87 alone for the ML-DSA chain, OTP's
  # defaults otherwise.
  def signature_opts(:mldsa87), do: [signature_algs: [:mldsa87]]
  def signature_opts(:p384), do: []

  def client_opts(cacerts, groups, kind \\ :p384) do
    signature_opts(kind) ++
      [
        versions: [:"tlsv1.3"],
        supported_groups: groups,
        verify: :verify_peer,
        cacerts: cacerts,
        server_name_indication: :disable,
        active: false,
        mode: :binary
      ]
  end

  # Asked by trying: `:ssl.groups/0` in FIPS mode under a provider without ML-KEM still lists the
  # ML-KEM groups, and the handshake then exits rather than alerting (measured 2026-11-30, OTP
  # 28.5.0.9, provider 3.1.2). Anything but a completed handshake on both ends is false.
  def handshake?(groups, kind \\ :p384) do
    %{server: server, cacerts: cacerts} = certs(kind)

    {:ok, listen} =
      :ssl.listen(
        0,
        [versions: [:"tlsv1.3"], supported_groups: groups] ++ signature_opts(kind) ++ server
      )

    {:ok, {_, port}} = :ssl.sockname(listen)
    parent = self()

    acceptor =
      spawn(fn ->
        result =
          try do
            {:ok, transport} = :ssl.transport_accept(listen, 5_000)
            :ssl.handshake(transport, 5_000)
          catch
            kind, reason -> {kind, reason}
          end

        send(parent, {:pq_server, result})
      end)

    client =
      try do
        :ssl.connect(~c"127.0.0.1", port, client_opts(cacerts, groups, kind), 5_000)
      catch
        kind, reason -> {kind, reason}
      end

    server_result =
      receive do
        {:pq_server, r} -> r
      after
        6_000 -> :timeout
      end

    Process.exit(acceptor, :kill)
    :ssl.close(listen)
    match?({:ok, _}, client) and match?({:ok, _}, server_result)
  catch
    _kind, _reason -> false
  end
end
