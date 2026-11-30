# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.PQTLSTest do
  @moduledoc """
  The transport over TLS 1.3 with a post-quantum key exchange, on a real listener: Bandit
  serving `BeamMCP.Transport.HTTP` over HTTPS, and a real handshake to it.

  This package does no TLS itself; the host's listener does, through OTP's `ssl`. These tests
  measure what that gives, for each key-exchange group the runtime really completes a handshake
  with (test_helper.exs asks by trying one):

    * `:pq_tls`: X25519MLKEM768, the hybrid most clients offer (OTP 28 linked to OpenSSL 3.5 or
      later, outside FIPS mode);
    * `:pq_tls_cnsa`: SecP384r1MLKEM1024 and ML-KEM-1024, the ML-KEM parameter set CNSA 2.0
      names, which also work in FIPS mode under OpenSSL FIPS provider 3.5.9.

  For each group:

    * a TLS 1.3 handshake in which client and server each allow ONLY that group completes, and
      an MCP request is answered over it. OTP's `ssl` does not report the negotiated TLS 1.3
      group, so the proof is by construction: the key share is drawn from the groups both sides
      allow, and that set is the one group;
    * the negative control: the same client against a server that allows only a classical group
      (X25519, or P-384 for the CNSA groups) is refused, so the first test cannot pass by a
      handshake that ignores the groups;
    * an independent client, OpenSSL's `s_client` (an OpenSSL 3.5 or later command; tagged
      `:openssl_cli`), reports "Negotiated TLS1.3 group: <the group>" against a server that
      allows that group.
  """
  use ExUnit.Case, async: false

  alias BeamMCP.Test.PQTLS
  alias BeamMCP.Transport.HTTP

  @modern "2026-07-28"

  defmodule Catalog do
    @behaviour BeamMCP.Catalog
    @impl true
    def capabilities do
      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :echo,
            command_class: :observe,
            mode: :read_only,
            description: "Echo.",
            input_schema: %{
              "type" => "object",
              "properties" => %{},
              "additionalProperties" => true
            }
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:ssl)
    PQTLS.certs()
  end

  # A Bandit HTTPS listener on the loopback, TLS 1.3 only, allowing `groups`.
  defp listen(server_tls, groups) do
    transport = [versions: [:"tlsv1.3"], supported_groups: groups] ++ server_tls

    plug_opts = [
      catalog: Catalog,
      dispatch: fn _n, a, _o -> {:ok, a} end,
      authorize: fn _conn -> :ok end,
      allowed_origins: :any
    ]

    spec =
      Supervisor.child_spec(
        {Bandit,
         plug: {HTTP, plug_opts},
         scheme: :https,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [transport_options: transport]},
        id: {Bandit, make_ref()}
      )

    pid = start_supervised!(spec)
    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp connect(port, cacerts, groups),
    do: :ssl.connect(~c"127.0.0.1", port, PQTLS.client_opts(cacerts, groups), 5_000)

  # One MCP request over the TLS socket, HTTP/1.1, and the response read to its close.
  defp tools_list(socket) do
    body =
      ~s({"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":) <>
        ~s({"io.modelcontextprotocol/protocolVersion":"#{@modern}",) <>
        ~s("io.modelcontextprotocol/clientCapabilities":{}}}})

    request =
      "POST / HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-type: application/json\r\n" <>
        "accept: application/json, text/event-stream\r\nmcp-protocol-version: #{@modern}\r\n" <>
        "mcp-method: tools/list\r\nconnection: close\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <>
        body

    :ok = :ssl.send(socket, request)
    read_all(socket, "")
  end

  defp read_all(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, data} -> read_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  # {tag, the group, OpenSSL's name for it, a classical group for the negative control}
  for {tag, group, openssl_name, classical} <- [
        {:pq_tls, :x25519mlkem768, "X25519MLKEM768", :x25519},
        {:pq_tls_cnsa, :secp384r1mlkem1024, "SecP384r1MLKEM1024", :secp384r1},
        {:pq_tls_cnsa, :mlkem1024, "MLKEM1024", :secp384r1}
      ] do
    describe "#{openssl_name}" do
      @describetag tag

      test "both sides allow only #{openssl_name}: TLS 1.3 completes, and MCP is served over it",
           %{server: server, cacerts: cacerts} do
        port = listen(server, [unquote(group)])
        assert {:ok, socket} = connect(port, cacerts, [unquote(group)])
        assert {:ok, [protocol: :"tlsv1.3"]} = :ssl.connection_information(socket, [:protocol])

        response = tools_list(socket)
        assert response =~ ~r{\AHTTP/1\.1 200 }, response
        assert response =~ ~s("name":"echo")
      end

      test "the negative control: a server that allows only #{classical} refuses a client offering only #{openssl_name}",
           %{server: server, cacerts: cacerts} do
        port = listen(server, [unquote(classical)])
        assert {:error, _alert} = connect(port, cacerts, [unquote(group)])
      end

      @tag :openssl_cli
      test "an independent client, OpenSSL's s_client, negotiates #{openssl_name}",
           %{server: server} do
        port = listen(server, [unquote(group)])
        openssl = System.get_env("OPENSSL_CLI") || System.find_executable("openssl")

        # stdin from /dev/null, so s_client completes the handshake, prints it, and exits.
        {out, _status} =
          System.cmd(
            "sh",
            [
              "-c",
              ~s("$0" s_client -connect 127.0.0.1:#{port} -tls1_3 -groups #{unquote(openssl_name)} -brief </dev/null),
              openssl
            ],
            stderr_to_stdout: true
          )

        assert out =~ "Negotiated TLS1.3 group: #{unquote(openssl_name)}", out
      end
    end
  end
end
