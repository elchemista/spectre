defmodule Soak.Metrics do
  @moduledoc false

  def count(totals, :activity_stream) do
    totals |> increment(:activity_stream) |> increment(:ping_during_stream) |> count(:ping)
  end

  def count(totals, name) when name in [:root_stream, :ping],
    do: totals |> increment(name) |> increment(:root_turns)

  def count(totals, name), do: increment(totals, name)
  defp increment(totals, name), do: Map.update(totals, name, 1, &(&1 + 1))

  # A round can span several ticks or cross the deadline. Record it once.
  def next_action(now, next, deadline, interval) do
    cond do
      now >= deadline -> :finish
      now < next -> :continue
      true -> {:sample, next + (div(now - next, interval) + 1) * interval}
    end
  end

  def clean?(teardown) do
    teardown.leftover_processes == [] and teardown.leftover_ports == 0 and
      teardown.leftover_ets_tables == 0 and teardown.httpc_sessions == 0 and
      teardown.httpc_handlers == 0 and teardown.model_api.opened == teardown.model_api.closed
  end
end

defmodule Soak.Mailboxes do
  @moduledoc false
  use GenServer

  def start_link(baseline, interval) do
    GenServer.start_link(__MODULE__, {MapSet.delete(baseline, self()), interval})
  end

  def take(pid), do: GenServer.call(pid, :take)

  @impl true
  def init({baseline, interval}) do
    send(self(), :sample)
    {:ok, {MapSet.put(baseline, self()), interval, 0}}
  end

  @impl true
  def handle_info(:sample, {baseline, interval, peak}) do
    peak =
      for pid <- Process.list(),
          not MapSet.member?(baseline, pid),
          {:message_queue_len, depth} <- [Process.info(pid, :message_queue_len)],
          reduce: peak do
        current -> max(current, depth)
      end

    Process.send_after(self(), :sample, interval)
    {:noreply, {baseline, interval, peak}}
  end

  @impl true
  def handle_call(:take, _from, {baseline, interval, peak}),
    do: {:reply, peak, {baseline, interval, 0}}
end
