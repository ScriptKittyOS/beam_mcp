# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Refusal do
  @moduledoc false
  # The one site that emits `[:beam_mcp, :request, :refused]`: a request this package refused
  # before it reached the host's dispatch function. The contract is docs/telemetry.md's.
  #
  # ONE EVENT, THE CLASS IN ITS METADATA, AND NOT AN EVENT NAME A CLASS. The classes are an
  # open set: a release may add one at a minor. A handler attached to a list of event names
  # would not see a class added after it was written; a handler attached to this one event
  # sees every class, those to come among them.
  #
  # WHAT IS NOT IN IT: any byte the client sent. The metadata is the class (an atom written
  # here), the transport, the server's name, the JSON-RPC code and, over HTTP, the status; the
  # measurements are times and, when the body was read, its size in bytes. A refusal message
  # can name what the client sent (a repeated key); the event never does. A fault in the
  # host's code (its -32603, over HTTP a 500) is a fault, logged as one, and not a refusal: no
  # event. A stdio read that fails is answered -32603 too, and is a refusal (`:read_failed`).

  @event [:beam_mcp, :request, :refused]

  @doc false
  def event, do: @event

  # The class of a reason the decoder or the stdio reader gave. A reason this does not name
  # is bytes that are not JSON (the decoder's own reasons carry the client's bytes, and are
  # not read here beyond their tag).
  @doc false
  def class({:nesting, _depth, _max}), do: :depth
  def class({:duplicate_key, _key}), do: :duplicate_key
  def class({:number_too_long, _max}), do: :number_length
  def class({:value_count, _values, _max, _id}), do: :value_count
  def class({:budget, _fault, _id}), do: :host_fault
  def class({:host_fault, _id}), do: :host_fault
  def class(reason) when reason in [:frame_too_large, :declared_frame_too_large], do: :body_size
  def class(:read_failed), do: :read_failed

  def class(reason)
      when reason in [
             :repeated_content_length,
             :truncated_frame,
             :truncated_line,
             :carriage_return,
             :invalid_content_length,
             :invalid_frame_header
           ],
      do: :framing

  def class(_not_json), do: :not_json

  # The name a refusal carries: the server's, as `BeamMCP.Server.new/1` takes it from the
  # same options, with the same default. Written here and not asked of the core: no module
  # but the core calls it (a census holds that), and a test holds the two defaults equal.
  @doc false
  def server_name(server_opts), do: Keyword.get(server_opts, :server_name, "beam_mcp")

  @doc false
  def emit(class, metadata, measurements \\ %{}) when is_atom(class) do
    :telemetry.execute(
      @event,
      Map.merge(
        %{system_time: System.system_time(), monotonic_time: System.monotonic_time()},
        measurements
      ),
      Map.put(metadata, :class, class)
    )
  end
end
