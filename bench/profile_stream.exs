# ERL_FLAGS='+S 2:2' mix run bench/profile_stream.exs 4096 5
# PROFILE_STREAM_STATE=growing uses a growing adapter with a compact handle.
# PROFILE_STREAM_STATE=legacy runs the same adapter with full-state cleanup.
# The consumer waits until the worker has finished or has been cancelled.
defmodule StreamProfile do
  @behaviour Spectre.Inference.StreamAdapter
  alias Spectre.Inference.ProviderEvent
  alias Spectre.Server
  @chunk "0123456789abcdef"

  defmodule Legacy do
    @behaviour Spectre.Inference.StreamAdapter
    defdelegate capabilities(level, opts), to: StreamProfile
    defdelegate open(descriptor, opts), to: StreamProfile
    defdelegate request_transport_item(state), to: StreamProfile
    defdelegate handle_transport(message, state), to: StreamProfile

    def cancel(state, reason),
      do: StreamProfile.cancel(StreamProfile.cleanup_state(state), reason)
  end

  def capabilities(_, _), do: MapSet.new([:stream, :pull_transport])

  def open(_, opts) do
    acc = if opts[:growing], do: []
    {:ok, {opts[:consumer], opts[:count], opts[:count], opts[:mode], acc}, %{}}
  end

  def request_transport_item({observer, count, 0, :cancel, _} = state) do
    send(observer, {:stalled, self(), count})
    {:ok, state}
  end

  def request_transport_item(state) do
    send(self(), :next)
    {:ok, state}
  end

  def handle_transport(:next, {_, count, 0, :complete, acc} = state) do
    text = if acc, do: IO.iodata_to_binary(acc), else: :binary.copy(@chunk, count)
    {:ok, [ProviderEvent.completed(text)], state}
  end

  def handle_transport(:next, {observer, count, n, mode, acc}) do
    next = if acc, do: [acc | @chunk]
    {:ok, [ProviderEvent.delta(@chunk)], {observer, count, n - 1, mode, next}}
  end

  def cleanup_state({observer, _, n, mode, _}), do: {observer, n, mode}

  def cancel({observer, 0, :cancel}, :stream_interrupted) do
    send(observer, :transport_cancelled)
    :ok
  end

  def run(count, batches) when count in 1..62_500 and batches > 0 do
    profile = System.get_env("PROFILE_STREAM_STATE", "constant")
    true = profile in ["constant", "growing", "legacy"]

    print(%{
      profile: profile,
      spectre: Spectre.version(),
      elixir: System.version(),
      otp: System.otp_release(),
      schedulers: System.schedulers_online(),
      chunks: count,
      chunk_bytes: byte_size(@chunk)
    })

    for mode <- [:complete, :cancel], do: sample(mode, min(count, 512), profile)

    for batch <- 1..batches, mode <- [:complete, :cancel] do
      print(Map.merge(sample(mode, count, profile), %{batch: batch, mode: mode}))
    end
  end

  defp sample(mode, count, profile) do
    adapter = if profile == "legacy", do: Legacy, else: __MODULE__
    observer = self()
    id = Spectre.Identity.uuid7()
    expected = :binary.copy(@chunk, count)
    {:message_queue_len, initial} = Process.info(observer, :message_queue_len)
    start = now()

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          Server.Stream.run(
            %{
              selection: %{level: :test, model: __MODULE__},
              descriptor: %{id: id},
              provider_opts: []
            },
            %{planning: false, preview: :auto},
            %{consumer: observer, interaction: id},
            stream_adapter:
              {adapter,
               count: count, consumer: observer, mode: mode, growing: profile != "constant"}
          )

        send(observer, {:result, self(), result})
      end)

    {reason, status, cancelled_at} =
      case mode do
        :complete ->
          receive do
            {:result, ^pid, {:ok, %{text: ^expected}}} -> {:normal, :completed, nil}
            {:result, ^pid, other} -> raise "invalid final result: #{inspect(other, limit: 3)}"
            {:DOWN, ^ref, _, _, reason} -> raise "stream worker died: #{inspect(reason)}"
          after
            30_000 -> raise "stream completion timed out"
          end

        :cancel ->
          receive do
            {:stalled, ^pid, ^count} ->
              cancelled_at = now()
              Process.exit(pid, :kill)
              {:killed, {:error, :stream_interrupted}, cancelled_at}
          after
            30_000 -> raise "transport did not stall"
          end
      end

    receive do
      {:DOWN, ^ref, :process, ^pid, ^reason} -> :ok
    after
      5_000 -> raise "stream worker still active"
    end

    receive do
      {Server, _, {:preview_end, ^id, ^id, ^status}} -> :ok
    after
      5_000 -> raise "missing preview_end"
    end

    if mode == :cancel do
      receive do
        :transport_cancelled -> :ok
      after
        5_000 -> raise "transport not cancelled at last credit"
      end
    end

    finished = now()
    {:message_queue_len, queued} = Process.info(observer, :message_queue_len)
    {messages, text} = drain(id, 0, [])
    true = messages == queued - initial
    true = binary_part(expected, 0, byte_size(text)) == text
    if mode == :complete, do: true = text == expected

    %{
      elapsed_us: finished - start,
      cancel_us: if(cancelled_at, do: finished - cancelled_at),
      previews_queued: messages,
      preview_bytes: byte_size(text),
      vm_binary_bytes: :erlang.memory(:binary)
    }
  end

  defp drain(id, count, chunks) do
    receive do
      {Server, _, {:preview, ^id, ^id, text}} -> drain(id, count + 1, [text | chunks])
    after
      0 -> {count, IO.iodata_to_binary(Enum.reverse(chunks))}
    end
  end

  defp now, do: System.monotonic_time(:microsecond)
  defp print(value), do: IO.puts(JSON.encode!(value))
end

[count, batches] = System.argv()
StreamProfile.run(String.to_integer(count), String.to_integer(batches))
