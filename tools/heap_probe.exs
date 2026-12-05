# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The heap a body at the size cap needs, on this runtime. For every shape the threat model bounds
# (test/support/beam_mcp/heap.ex), repeated to the 1 MiB cap, finds the least whole MiB of
# max_heap_size at which it decodes, RUNS times, and prints how often each figure came up. The
# suite asserts 64 MiB; this says what is under that bound on the machine it runs on, and
# whether the figure moves from run to run. Exits 1 if any run needed more than 64 MiB.
#
#     MIX_ENV=test mix run --no-start tools/heap_probe.exs [RUNS]
alias BeamMCP.Test.Heap

runs =
  case System.argv() do
    [] ->
      10

    [n] ->
      case Integer.parse(n) do
        {runs, ""} when runs > 0 -> runs
        _ -> raise ArgumentError, "RUNS must be a positive integer, got #{inspect(n)}"
      end
  end

IO.puts("heap probe: #{Heap.runtime()}; #{runs} runs per shape")

worst =
  for shape <- Heap.shapes() do
    body = Heap.full_of(shape)
    least = for _ <- 1..runs, do: Heap.least_mib(body)
    seen = least |> Enum.frequencies() |> Enum.sort_by(fn {mib, _} -> mib || 1_000 end)

    IO.puts(
      "  #{String.pad_trailing(shape, 16)} least MiB: " <>
        Enum.map_join(seen, ", ", fn {mib, n} -> "#{inspect(mib)} x#{n}" end)
    )

    Enum.max_by(least, &(&1 || 1_000))
  end
  |> Enum.max_by(&(&1 || 1_000))

if worst && worst <= 64 do
  IO.puts(
    "heap probe: every run of every shape decoded within #{worst} MiB (the suite asserts 64)"
  )
else
  IO.puts("heap probe: FAIL: a run needed #{inspect(worst)} MiB, past the 64 the suite asserts")
  System.halt(1)
end
