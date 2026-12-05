# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.MixProject do
  use Mix.Project

  @version "1.0.2"
  @source_url "https://github.com/ScriptKittyOS/beam_mcp"

  # The oldest OTP this project supports. Mix has an `elixir:` key but none for OTP, so the
  # floor is enforced here, at compile time: a below-floor build fails rather than shipping and
  # failing in a way that looks like a defect in this package. The reason travels with the
  # number (see `check_otp!/1` and the README), because a floor without a reason gets raised by
  # the next person who finds it inconvenient.
  @otp_floor 28

  @doc "The oldest OTP release this project supports."
  def otp_floor, do: @otp_floor

  @doc """
  Raises unless `release` -- the string `:erlang.system_info(:otp_release)` returns, or that
  form -- is at or above `otp_floor/0`. The message names the floor, the version found, and
  why the floor is where it is. Pure and public so a test can exercise the raise on any OTP.
  """
  def check_otp!(release) do
    found = release |> to_string() |> String.trim() |> Integer.parse()

    case found do
      {major, _rest} when major >= @otp_floor ->
        :ok

      {major, _rest} ->
        Mix.raise("""
        beam_mcp requires Erlang/OTP #{@otp_floor} or newer; found OTP #{major}.

        From 1.1.0 the floor is OTP 28, because two things this package promises do not hold
        on OTP 27: standard input read in line mode is not byte-exact, so the stdio transport
        cannot refuse a line that is not UTF-8, and its regular-expression library (PCRE 8)
        can stop counting a match's work, so a schema's pattern check cannot be stopped. OTP
        28 (PCRE2) has neither fault. (The connectome tracer's trace sessions, added in OTP
        27.0, are the older and lower requirement.) OTP 28 is the
        oldest release this project supports: the lowest leg the CI matrix runs the suite
        on, so that support is a measurement and not a hope. The suite runs on OTP 28 and 29 in CI and on 28 on the
        maintainers' machines. Releases older than #{@otp_floor} are neither tested nor
        supported.

        Install OTP #{@otp_floor} or newer (the maintainers' pins are in the repository's
        .tool-versions), or pin beam_mcp `~> 1.0.2` (OTP 27).
        """)

      :error ->
        Mix.raise("beam_mcp could not read the OTP release from #{inspect(release)}")
    end
  end

  def project do
    _ = check_otp!(:erlang.system_info(:otp_release))

    [
      app: :beam_mcp,
      version: @version,
      # Fixtures under test/support compile only for the test environment: they are real
      # modules the connectome builder reads, never a mock, and they never ship.
      elixirc_paths: elixirc_paths(Mix.env()),
      # OTP 28 (the floor above) needs Elixir 1.18.4 or newer -- 1.17 supports OTP 25-27 only,
      # and 1.18.4 is the first 1.18 with a build for OTP 28 -- so the two stated minimums are
      # coherent: the oldest supported pair is Elixir 1.18.4 on OTP 28. The README states the
      # same pair, pinned equal by the census test.
      elixir: "~> 1.18 and >= 1.18.4",
      elixirc_options: [warnings_as_errors: true],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      name: "BeamMCP",
      source_url: @source_url,
      docs: [
        main: "readme",
        extras: [
          "README.md",
          "CHANGELOG.md",
          "docs/connectome.md",
          "docs/connectome-canonical.md",
          "docs/connectome-observed.md",
          "docs/connectome-diff.md",
          "docs/connectome-reach.md",
          "docs/telemetry.md",
          "docs/will-not-implement.md",
          "docs/threat-model.md",
          "docs/crypto-posture.md",
          "docs/fips.md",
          "docs/provenance.md",
          "docs/api-stability.md",
          "docs/architecture.md",
          "docs/assurance-case.md",
          "docs/roadmap.md",
          "docs/security-review.md",
          "UPGRADING.md",
          "docs/governance.md",
          "docs/succession.md",
          "SECURITY.md"
        ],
        # Grouped by namespace, not by a list of names: a module added under either prefix
        # lands in its group without an edit here. The core modules are the ungrouped rest.
        groups_for_modules: [
          Transports: ~r/^BeamMCP\.Transport\./,
          Connectome: ~r/^BeamMCP\.Connectome\./
        ],
        groups_for_extras: [
          Connectome: ~r{^docs/connectome},
          Policy:
            ~r{^(docs/(will-not-implement|threat-model|crypto-posture|fips|provenance|api-stability|architecture|assurance-case|roadmap|security-review|governance|succession|telemetry)|SECURITY|UPGRADING)}
        ]
      ]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    # OTP's `tools` application carries `:xref`, which the declared-connectome builder reads
    # call edges with. Optional, in the one spelling Mix honours -- `tools: :optional` inside
    # extra_applications. A separate `optional_applications:` key is accepted by Mix and
    # ignored, and the first version of this line shipped tools as REQUIRED in the .app;
    # a test reads the .app the build writes. `crypto` is the digest's application, required:
    # through 0.5.0 it was absent here and an HTTP host had it only through plug and bandit,
    # both optional -- a stdio-only release would have had no :crypto.hash/2 at all.
    [extra_applications: [:logger, :crypto, tools: :optional]]
  end

  defp deps do
    [
      {:jason, "~> 1.4 and >= 1.4.1"},
      # The dispatch path emits `[:beam_mcp, :dispatch, :start | :stop | :exception]` through
      # this, the ecosystem's emission point. Required, not optional: an optional emission would
      # branch the hot path on whether a module is loaded, and that second path is one nobody
      # exercises. Apache-2.0; no dependencies of its own.
      {:telemetry, "~> 1.0"},
      # Plug is the transport contract; Bandit is the server the host runs it on. Both are
      # optional: a host using only the stdio transport must not be made to pull an HTTP
      # server in, and `optional: true` keeps them out of that host's dependency tree.
      {:plug, "~> 1.16", optional: true},
      # 1.15 is a security floor, not a feature one. Below 1.13 Bandit carries
      # EEF-CVE-2026-105659 and -105660; below 1.14.0, twelve more advisories published
      # 2026-10-26 (HTTP/2 flow control, stream count, HPACK and SETTINGS work, 1-byte chunked
      # and WebSocket frames, chunk extensions that smuggle, bignum Content-Length, the body read
      # timeout reset by control frames); below 1.14.1, GHSA-pxjf-g536-7r93 (1-byte HTTP/2 DATA
      # frames); below 1.15.0, GHSA-j9wq-h5xx-5qx5 (logging HTTP/2 trailers). This transport
      # serves HTTP/2 by default, so each reaches a host that serves it. A host that pulls Bandit
      # in beside this transport resolves to a fixed one; a host that does not is unaffected
      # (optional). Plug's EEF-CVE-2026-120287 is in Plug.Parsers.MULTIPART, which this package
      # never calls, so Plug's floor stays and only the lock moves.
      {:bandit, "~> 1.15", optional: true},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.31", only: :dev, runtime: false},
      # Property tests. Test-time only; it does not enter the published package.
      {:stream_data, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp description do
    "Model Context Protocol server core for the BEAM: protocol handling, stdio and stateless " <>
      "Streamable HTTP transports, and JSON Schema validation, with the tool catalog and " <>
      "dispatch injected by the host."
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      # Globs, not directories: Hex walks a directory in readdir order (`File.ls!`, unsorted --
      # ext4's per-filesystem hash order, tmpfs's another), so a directory here gave one tarball on
      # this machine and a different one on tmpfs with the same 39 files (a review lane measured
      # it); `Path.wildcard` sorts, so a glob gives one entry order everywhere. The set is the same.
      files:
        ~w(lib/**/*.ex docs/*.md docs/public-api.txt docs/cbom.cdx.json mix.exs README.md CHANGELOG.md UPGRADING.md SECURITY.md LICENSE NOTICE LICENSES/*)
    ]
  end
end
