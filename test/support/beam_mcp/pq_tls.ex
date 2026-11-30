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

  @curve [key: {:namedCurve, :secp384r1}, digest: :sha384]

  def certs do
    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: @curve, peer: @curve},
        client_chain: %{root: @curve, peer: @curve}
      })

    %{
      server: Keyword.take(server, [:cert, :key, :cacerts]),
      cacerts: Keyword.fetch!(client, :cacerts)
    }
  end

  def client_opts(cacerts, groups) do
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
  def handshake?(groups) do
    %{server: server, cacerts: cacerts} = certs()
    {:ok, listen} = :ssl.listen(0, [versions: [:"tlsv1.3"], supported_groups: groups] ++ server)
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
        :ssl.connect(~c"127.0.0.1", port, client_opts(cacerts, groups), 5_000)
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
