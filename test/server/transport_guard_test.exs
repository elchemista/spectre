defmodule Spectre.Server.TransportGuardTest do
  use ExUnit.Case, async: true
  alias Spectre.Server.{Stream, TransportGuard}
  alias Spectre.Inference.ProviderEvent

  defmodule Transport do
    def capabilities(_, _), do: MapSet.new([:stream, :pull_transport])

    def open(_, opts) do
      send(opts[:observer], {:opened, self()})
      {:ok, %{observer: opts[:observer], phase: 0}, %{}}
    end

    def request_transport_item(%{phase: 0} = state) do
      send(self(), {:chunk, ProviderEvent.delta("provisional")})
      {:ok, %{state | phase: 1}}
    end

    def request_transport_item(state), do: {:ok, state}
    def handle_transport({:chunk, event}, state), do: {:ok, [event], state}
    def handle_transport(_, state), do: {:ignore, state}

    def cancel(state, _) do
      send(state.observer, {:cancelled, state.phase})
      :ok
    end
  end

  defmodule Compact do
    defdelegate capabilities(profile, opts), to: Transport
    defdelegate open(descriptor, opts), to: Transport
    defdelegate request_transport_item(state), to: Transport

    def handle_transport({:chunk, event}, state) do
      {:ok, [event], Map.merge(state, %{phase: 2, buffer: ["provisional"]})}
    end

    def cleanup_state(state), do: {state.observer, state.phase}

    def cancel({observer, phase}, :stream_interrupted) do
      send(observer, {:cancelled, phase})
      :ok
    end

    def close({observer, phase}, :completed) do
      send(observer, {:closed, phase})
      :ok
    end
  end

  test "a killed worker cancels with the latest compact handle and never closes as successful" do
    worker = start_stream(30_000, Compact)
    Process.exit(worker, :kill)
    assert_receive {:cancelled, 2}, 2_000
    refute_received {:closed, _}
  end

  test "a valid completion closes just once with the latest handle" do
    guard = TransportGuard.start(Compact, %{observer: self(), phase: 1}, %{}, "id")
    guard = TransportGuard.update(guard, %{observer: self(), phase: 3, buffer: ["text"]})
    TransportGuard.finish(guard, {:ok, :done})
    TransportGuard.finish(guard, {:error, :stream_interrupted})
    assert_receive {:closed, 3}, 2_000
    refute_receive {:cancelled, _}
    refute_received {:closed, _}
  end

  test "a projection error preserves the last usable cancellation handle" do
    guard = TransportGuard.start(Compact, %{observer: self(), phase: 1}, %{}, "id")
    guard = TransportGuard.update(guard, %{observer: self(), phase: 2})
    guard = TransportGuard.update(guard, %{buffer: ["missing handle"]})
    TransportGuard.finish(guard, {:error, :provider_stream_overflow})
    assert_receive {:cancelled, 2}, 2_000
  end

  defp start_stream(timeout, adapter \\ Transport) do
    observer = self()

    {:ok, worker} =
      Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
        Stream.run(
          %{
            selection: %{level: :test, model: Transport},
            descriptor: %{id: "generation"},
            provider_opts: []
          },
          %{planning: false, preview: :auto},
          %{consumer: observer, runtime: observer, interaction: "input"},
          stream_adapter: {adapter, observer: observer},
          stream_stall_timeout: timeout
        )
      end)

    assert_receive {:opened, ^worker}, 2_000

    assert_receive {Spectre.Server, ^observer, {:preview, "input", "generation", "provisional"}},
                   2_000

    worker
  end

  test "killing a stream worker cancels its latest transport and invalidates provisional output" do
    worker = start_stream(30_000)
    Process.exit(worker, :kill)
    owner = self()

    assert_receive {Spectre.Server, ^owner,
                    {:preview_end, "input", "generation", {:error, :stream_interrupted}}},
                   2_000

    assert_receive {:cancelled, 1}, 2_000
    refute_receive {:cancelled, _}
  end

  test "a provider stall closes transport and reports the provisional generation as failed" do
    start_stream(50)
    owner = self()

    assert_receive {Spectre.Server, ^owner,
                    {:preview_end, "input", "generation", {:error, :provider_stall_timeout}}},
                   2_000

    assert_receive {:cancelled, 1}, 2_000
    refute_receive {:cancelled, _}
  end
end
