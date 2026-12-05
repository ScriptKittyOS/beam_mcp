# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Test.Heap do
  @moduledoc """
  What decoding a body at the size cap costs in heap, measured one way for the suite and for
  `tools/heap_probe.exs`. A body is decoded in a process whose heap is capped
  (`max_heap_size`, killed past it); the body is one binary held outside the heap and the value
  is not sent back, so the heap measured is the reader's own.
  """

  @cap 1_048_576

  @doc "The shapes the threat model bounds: each, repeated to the cap, decodes within 64 MiB."
  def shapes do
    [
      ~s({}),
      ~s([]),
      ~s(0),
      ~s(0.5),
      ~s(""),
      ~s("a"),
      ~S("\n"),
      ~S("A"),
      ~s({"k":0}),
      ~s({"k":"v"}),
      ~S({"k":"\n"}),
      ~s({"a":0,"b":0}),
      ~s([0]),
      ~s([[]]),
      ~s([""]),
      ~s({"":{}}),
      ~s(null),
      ~s(-1),
      ~s(1e1)
    ]
  end

  @doc "The shape, repeated in one array until one more would pass the cap."
  def full_of(item) do
    count = div(@cap - 2, byte_size(item) + 1)
    body = "[" <> (item |> List.duplicate(count) |> Enum.join(",")) <> "]"
    true = byte_size(body) <= @cap and byte_size(body) > @cap - 16
    body
  end

  @doc "Whether the body decodes in a process whose heap may not pass `mib` MiB."
  def decoded_within?(body, mib), do: within?(body, mib, &match?({:ok, _}, &1))

  @doc "The same for a body the reader refuses: it answered, and was not killed for its heap."
  def answered_within?(body, mib), do: within?(body, mib, &match?({:error, _}, &1))

  @doc """
  The least whole MiB, from 1 to `hi`, at which the body decodes, found by bisection (a heap
  that suffices once suffices when larger); `nil` if it does not decode within `hi`.
  """
  def least_mib(body, hi \\ 256) do
    if decoded_within?(body, hi), do: bisect(body, 1, hi)
  end

  defp bisect(_body, lo, lo), do: lo

  defp bisect(body, lo, hi) do
    mid = div(lo + hi, 2)
    if decoded_within?(body, mid), do: bisect(body, lo, mid), else: bisect(body, mid + 1, hi)
  end

  @doc "The runtime the measurement was made on, as one line."
  def runtime do
    "OTP #{:erlang.system_info(:otp_release)}, erts #{:erlang.system_info(:version)}, " <>
      "#{:erlang.system_info(:system_architecture)}, emu #{:erlang.system_info(:emu_flavor)}, " <>
      "schedulers #{:erlang.system_info(:schedulers_online)}, " <>
      "dirty CPU #{:erlang.system_info(:dirty_cpu_schedulers_online)}"
  end

  defp within?(body, mib, expected?) do
    parent = self()
    words = div(mib * 1_048_576, :erlang.system_info(:wordsize))

    {pid, ref} =
      :erlang.spawn_opt(
        fn -> send(parent, {:decoded, self(), expected?.(BeamMCP.JSON.decode(body))}) end,
        [:monitor, max_heap_size: %{size: words, kill: true, error_logger: false}]
      )

    receive do
      {:DOWN, ^ref, :process, ^pid, :killed} ->
        false

      {:decoded, ^pid, decoded?} ->
        Process.demonitor(ref, [:flush])
        decoded?
    after
      60_000 -> raise "no answer in 60 s"
    end
  end
end
